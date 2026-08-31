// Command minagent2 is a minimal coding agent: the claim that an agent is
// just HTTP + tool calling + JSON, taken literally. It speaks the OpenRouter
// chat-completions protocol with only the standard library, exposes four
// tools (bash, read, write, edit), and loops until the model answers without
// a tool call or the turn limit is hit.
package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"slices"
	"strings"
	"sync"
	"time"
)

const (
	defaultEndpoint = "https://openrouter.ai/api/v1/chat/completions"

	toolOutputLimit = 30000 // bytes of tool output relayed to the model
	logArgLimit     = 120   // bytes of tool arguments echoed to stderr
	maxBackoff      = 30 * time.Second
)

// Compaction contract (UPGRADE.md §3, §7). All values are load-bearing for
// cross-language byte-identical requests; do not tune casually.
const (
	budget      = 120000 // max total message-content bytes per request
	keepTail    = 6      // trailing messages compaction never touches
	toolKeep    = 500    // bytes kept from a compacted tool output
	marker      = "[compacted: earlier turns removed]"
	truncMark   = "...[compacted]"
	truncSuffix = "...[truncated]"
)

// ---- wire model ----
//
// Field order mirrors the JSON the API emits; encoding/json preserves struct
// order, so reordering fields would change the request bytes.

// Message is one chat message: system, user, assistant, or tool result.
type Message struct {
	Role       string     `json:"role"`
	Content    string     `json:"content,omitempty"`
	ToolCalls  []ToolCall `json:"tool_calls,omitempty"`
	ToolCallID string     `json:"tool_call_id,omitempty"`
}

// FunctionCall names the tool the model invoked and its raw JSON arguments.
type FunctionCall struct {
	Name string `json:"name"`
	Args string `json:"arguments"`
}

// ToolCall is one tool invocation requested by the model.
type ToolCall struct {
	ID       string       `json:"id"`
	Type     string       `json:"type"`
	Function FunctionCall `json:"function"`
}

// FunctionSpec advertises one callable tool to the model.
type FunctionSpec struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	Parameters  any    `json:"parameters"`
}

// Tool wraps a FunctionSpec in the required {"type":"function"} envelope.
type Tool struct {
	Type     string       `json:"type"`
	Function FunctionSpec `json:"function"`
}

// Request is a chat-completions request.
type Request struct {
	Model    string    `json:"model"`
	Messages []Message `json:"messages"`
	// Stream is present (as true) only with --stream; omitted otherwise so
	// the non-streaming request bytes stay the frozen conformance baseline.
	Stream bool   `json:"stream,omitempty"`
	Tools  []Tool `json:"tools,omitempty"`
}

// Choice is one completion alternative; we only ever read the first.
type Choice struct {
	Message      Message `json:"message"`
	FinishReason string  `json:"finish_reason"`
}

// APIError is a body-level error, which can arrive on an HTTP 200.
// Code is a JSON number on OpenRouter but a string on b.ai, so it stays
// raw; compare through is429.
type APIError struct {
	Message string          `json:"message"`
	Code    json.RawMessage `json:"code"`
}

func (e *APIError) is429() bool {
	var n int
	if json.Unmarshal(e.Code, &n) == nil {
		return n == http.StatusTooManyRequests
	}
	var s string
	if json.Unmarshal(e.Code, &s) == nil {
		return s == "429"
	}
	return false
}

// Response is a chat-completions reply.
type Response struct {
	Choices []Choice  `json:"choices"`
	Error   *APIError `json:"error"`
}

// ---- tools ----

// stringParams builds a JSON-schema object whose properties are all strings.
// Properties marshal in sorted key order, so the wire bytes are deterministic.
func stringParams(props map[string]string, required ...string) map[string]any {
	ps := make(map[string]any, len(props))
	for name, desc := range props {
		ps[name] = map[string]any{"type": "string", "description": desc}
	}
	return map[string]any{"type": "object", "properties": ps, "required": required}
}

// tools is advertised on every request; order and wording are frozen by the
// cross-language conformance diff.
var tools = []Tool{
	{Type: "function", Function: FunctionSpec{
		Name:        "bash",
		Description: "Run a shell command in the working directory.",
		Parameters:  stringParams(map[string]string{"cmd": "the command"}, "cmd"),
	}},
	{Type: "function", Function: FunctionSpec{
		Name:        "read",
		Description: "Read a file.",
		Parameters:  stringParams(map[string]string{"path": "relative path"}, "path"),
	}},
	{Type: "function", Function: FunctionSpec{
		Name:        "write",
		Description: "Write a file, replacing it entirely.",
		Parameters: stringParams(map[string]string{
			"path": "relative path", "content": "full contents"}, "path", "content"),
	}},
	{Type: "function", Function: FunctionSpec{
		Name:        "edit",
		Description: "Replace an exact string in a file. The old string must appear exactly once.",
		Parameters: stringParams(map[string]string{
			"path": "relative path", "old_string": "exact text to replace",
			"new_string": "replacement text"}, "path", "old_string", "new_string"),
	}},
}

// toolArgs is the decoded argument set across all four tools; each tool reads
// only its own fields, and a field a tool did not receive is simply "".
type toolArgs struct {
	Cmd       string `json:"cmd"`
	Path      string `json:"path"`
	Content   string `json:"content"`
	OldString string `json:"old_string"`
	NewString string `json:"new_string"`
}

// dispatch runs one tool call and returns its result as the string relayed to
// the model. Tool failures are reported in-band, never as Go errors: the model
// is expected to read them and adapt.
func dispatch(cwd, name, argsJSON string) string {
	var a toolArgs
	if err := json.Unmarshal([]byte(argsJSON), &a); err != nil {
		return "bad arguments: " + err.Error()
	}
	switch name {
	case "bash":
		return runBash(cwd, a.Cmd)
	case "read":
		return readFile(cwd, a.Path)
	case "write":
		return writeFile(cwd, a.Path, a.Content)
	case "edit":
		return editFile(cwd, a.Path, a.OldString, a.NewString)
	default:
		return "unknown tool " + name
	}
}

func runBash(cwd, cmd string) string {
	c := exec.Command("bash", "-c", cmd)
	c.Dir = cwd
	out, err := c.CombinedOutput()
	if err != nil {
		return fmt.Sprintf("exit error: %v\n%s", err, out)
	}
	return string(out)
}

// safeJoin honors the advertised "relative path" contract for the file tools
// (R7.1): it rejects absolute paths and any ".." component BEFORE joining, so
// the model cannot reach outside the working directory. The error text is the
// in-band tool result the model sees. bash stays unconfined by design.
func safeJoin(cwd, path string) (string, error) {
	if filepath.IsAbs(path) || slices.Contains(strings.Split(path, "/"), "..") {
		return "", fmt.Errorf("error: path escapes working directory: %s", path)
	}
	return filepath.Join(cwd, path), nil
}

func readFile(cwd, path string) string {
	p, err := safeJoin(cwd, path)
	if err != nil {
		return err.Error()
	}
	b, err := os.ReadFile(p)
	if err != nil {
		return "error: " + err.Error()
	}
	return string(b)
}

func writeFile(cwd, path, content string) string {
	p, err := safeJoin(cwd, path)
	if err != nil {
		return err.Error()
	}
	if err := os.WriteFile(p, []byte(content), 0o644); err != nil {
		return "error: " + err.Error()
	}
	return "wrote " + path
}

// editFile replaces old with new in the file at path, requiring old to occur
// exactly once so a fuzzy or ambiguous patch can never be applied silently.
func editFile(cwd, path, old, new string) string {
	p, err := safeJoin(cwd, path)
	if err != nil {
		return err.Error()
	}
	b, err := os.ReadFile(p)
	if err != nil {
		return "error: " + err.Error()
	}
	s := string(b)
	switch n := strings.Count(s, old); {
	case n == 0:
		return "error: old_string not found"
	case n > 1:
		return fmt.Sprintf("error: old_string is not unique (%d matches)", n)
	}
	if err := os.WriteFile(p, []byte(strings.Replace(s, old, new, 1)), 0o644); err != nil {
		return "error: " + err.Error()
	}
	return "edited " + path
}

// ---- context compaction (F5) ----

// msgSize is the compaction budget measure for one message (R7.2): content
// bytes plus, for each tool call, the bytes of its function name and raw
// arguments. Arguments must count — a big write/edit payload lives in the
// assistant message's tool_calls, not its content, and would otherwise evade
// compaction unboundedly.
func msgSize(m Message) int {
	n := len(m.Content)
	for _, tc := range m.ToolCalls {
		n += len(tc.Function.Name) + len(tc.Function.Args)
	}
	return n
}

// totalSize sums msgSize over the conversation.
func totalSize(ms []Message) int {
	n := 0
	for _, m := range ms {
		n += msgSize(m)
	}
	return n
}

// truncateArgs returns tcs with every oversized arguments string cut to
// toolKeep bytes plus the marker; it clones before modifying so the caller's
// input is never mutated, and returns tcs unchanged when nothing is oversized.
func truncateArgs(tcs []ToolCall) []ToolCall {
	for i := range tcs {
		if len(tcs[i].Function.Args) > toolKeep {
			out := slices.Clone(tcs)
			for j := range out {
				if len(out[j].Function.Args) > toolKeep {
					out[j].Function.Args = out[j].Function.Args[:toolKeep] + truncMark
				}
			}
			return out
		}
	}
	return tcs
}

// groupEnd returns the index just past the (assistant, tool*) turn group
// that starts at i: the assistant message plus its run of tool results.
func groupEnd(ms []Message, i int) int {
	j := i + 1
	for j < len(ms) && ms[j].Role == "tool" {
		j++
	}
	return j
}

// compact is a pure function bounding the conversation's budget size.
// Step 1 truncates ALL tool outputs and tool-call arguments older than the
// last keepTail messages, unconditionally (§7: no budget gate, no early
// exit; R7.2: arguments too). Step 2, only if still over budget, removes the
// oldest (assistant, tool*) turn groups and leaves a single marker message
// in their place. Never removed: the system message, the first user message,
// the last keepTail messages.
func compact(ms []Message) []Message {
	out := slices.Clone(ms)
	for i := 0; i < len(out)-keepTail; i++ {
		if out[i].Role == "tool" && len(out[i].Content) > toolKeep {
			out[i].Content = out[i].Content[:toolKeep] + truncMark
		}
		out[i].ToolCalls = truncateArgs(out[i].ToolCalls)
	}
	if totalSize(out) <= budget {
		return out
	}

	i := 2 // past the system message and the first user message
	hasMarker := i < len(out) && out[i].Content == marker
	if hasMarker {
		i++
	}
	dropped := false
	for totalSize(out) > budget && i < len(out)-keepTail && out[i].Role == "assistant" {
		j := groupEnd(out, i)
		if j > len(out)-keepTail { // group reaches into the protected tail
			break
		}
		out = slices.Delete(out, i, j)
		dropped = true
	}
	if dropped && !hasMarker {
		out = slices.Insert(out, i, Message{Role: "user", Content: marker})
	}
	return out
}

// ---- API client ----

// call POSTs body to the endpoint, retrying with exponential backoff on
// transport errors, HTTP 429/5xx, undecodable bodies, and body-level 429s.
// Any other body-level API error is permanent and fails immediately.
//
// The Response is declared per attempt on purpose: Unmarshal leaves fields
// absent from the incoming JSON untouched, so reusing one value across
// attempts once kept a stale Error alive forever (validator scenario V5).
func call(c *http.Client, endpoint, key string, body []byte, retries int, stream bool) (Response, error) {
	var lastErr error
	for attempt := 0; attempt <= retries; attempt++ {
		req, err := http.NewRequest(http.MethodPost, endpoint, bytes.NewReader(body))
		if err != nil {
			return Response{}, fmt.Errorf("build request: %w", err)
		}
		req.Header.Set("Authorization", "Bearer "+key)
		req.Header.Set("Content-Type", "application/json")
		resp, err := c.Do(req)
		if err != nil {
			lastErr = err
			backoff(attempt)
			continue
		}
		if resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= 500 {
			raw, _ := io.ReadAll(resp.Body)
			resp.Body.Close()
			lastErr = fmt.Errorf("http %d: %s", resp.StatusCode, truncate(string(raw), logArgLimit))
			backoff(attempt)
			continue
		}
		var r Response
		if stream {
			r, err = assembleSSE(resp.Body)
			resp.Body.Close()
			if err != nil { // truncated/stalled streams are decode-class: retry
				lastErr = err
				backoff(attempt)
				continue
			}
		} else {
			raw, _ := io.ReadAll(resp.Body)
			resp.Body.Close()
			if err := json.Unmarshal(raw, &r); err != nil {
				lastErr = fmt.Errorf("decode: %w", err)
				backoff(attempt)
				continue
			}
		}
		if r.Error != nil {
			lastErr = fmt.Errorf("api %s: %s", string(r.Error.Code), r.Error.Message)
			if r.Error.is429() {
				backoff(attempt)
				continue
			}
			return Response{}, lastErr
		}
		return r, nil
	}
	return Response{}, lastErr
}

// ---- SSE streaming (R9.STREAM) ----

// sseChunk is one "data:" payload of a text/event-stream response: a delta
// per choice instead of a full message, plus the usual body-level error.
type sseChunk struct {
	Choices []struct {
		Delta struct {
			Content   string `json:"content"`
			ToolCalls []struct {
				Index    int          `json:"index"`
				ID       string       `json:"id"`
				Type     string       `json:"type"`
				Function FunctionCall `json:"function"`
			} `json:"tool_calls"`
		} `json:"delta"`
		FinishReason string `json:"finish_reason"`
	} `json:"choices"`
	Error *APIError `json:"error"`
}

// assembleSSE accumulates a streaming reply into the exact Response shape a
// non-streaming reply has, so everything downstream — history, compaction,
// dispatch, subsequent request bytes — is unchanged (UPGRADE.md §12
// R9.STREAM).
//
// Non-data lines (SSE comments, event/retry fields, blanks) are skipped and
// CRLF is tolerated; "data: [DONE]" ends the stream. Deltas merge: content
// appends; tool calls are keyed by index with name/arguments concatenated
// across chunks. A mid-stream error object is returned as an error-body
// Response so the caller classifies it exactly like a non-streaming one. A
// stream that ends without a finish_reason — including a mid-JSON cut and a
// bare [DONE] — is a decode-class error, which the caller retries with the
// same backoff.
func assembleSSE(stream io.Reader) (Response, error) {
	var (
		content string
		calls   = map[int]*ToolCall{}
		finish  string
	)
	sc := bufio.NewScanner(stream)
	sc.Buffer(make([]byte, 0, 64<<10), 1<<20)
	for sc.Scan() {
		line := strings.TrimSuffix(sc.Text(), "\r")
		payload, ok := strings.CutPrefix(line, "data:")
		if !ok {
			continue
		}
		payload = strings.TrimSpace(payload)
		if payload == "[DONE]" {
			break
		}
		var chunk sseChunk
		if err := json.Unmarshal([]byte(payload), &chunk); err != nil {
			return Response{}, fmt.Errorf("decode: %w", err)
		}
		if chunk.Error != nil {
			return Response{Error: chunk.Error}, nil
		}
		if len(chunk.Choices) == 0 {
			continue
		}
		c := chunk.Choices[0]
		if c.FinishReason != "" {
			finish = c.FinishReason
		}
		content += c.Delta.Content
		for _, d := range c.Delta.ToolCalls {
			tc := calls[d.Index]
			if tc == nil {
				tc = &ToolCall{Type: "function"}
				calls[d.Index] = tc
			}
			if d.ID != "" {
				tc.ID = d.ID
			}
			if d.Type != "" {
				tc.Type = d.Type
			}
			tc.Function.Name += d.Function.Name
			tc.Function.Args += d.Function.Args
		}
	}
	if err := sc.Err(); err != nil {
		return Response{}, fmt.Errorf("decode: %w", err)
	}
	if finish == "" {
		return Response{}, errors.New("decode: stream ended without finish_reason")
	}
	msg := Message{Role: "assistant", Content: content}
	idxs := make([]int, 0, len(calls))
	for i := range calls {
		idxs = append(idxs, i)
	}
	slices.Sort(idxs)
	for _, i := range idxs {
		msg.ToolCalls = append(msg.ToolCalls, *calls[i])
	}
	return Response{Choices: []Choice{{Message: msg, FinishReason: finish}}}, nil
}

// backoff sleeps 2^attempt seconds, capped at maxBackoff.
func backoff(attempt int) {
	time.Sleep(min(time.Duration(1<<uint(attempt))*time.Second, maxBackoff))
}

// truncate caps s at limit bytes, appending a marker when it had to cut.
func truncate(s string, limit int) string {
	if len(s) > limit {
		return s[:limit] + truncSuffix
	}
	return s
}

// ---- the agent loop ----

// systemPrompt's bytes are frozen by the cross-language conformance diff.
const systemPrompt = "You are a coding agent. Use the tools to inspect and edit files in the working directory. When the task is done, reply with a short summary and no tool call."

// config is everything shared by all agents in the process: endpoint,
// credentials, model, the pooled HTTP client, and the loop limits.
type config struct {
	client   *http.Client
	endpoint string
	key      string
	model    string
	stream   bool
	maxTurns int
	retries  int
}

// tuneRuntime applies the §11 footprint defaults: one P, and GC driven purely
// by a small soft memory limit instead of the proportional GOGC target
// (measured: peak RSS ~12MB -> ~8MB solo, ~6.4MB -> ~2.7MB per-agent fleet
// PSS). One agent fits in 4MiB; each fleet agent gets 512KiB more (measured
// at N=50: the live floor is ~350K/agent, so this leaves headroom without
// inflating the peak). Explicit GOMAXPROCS/GOGC/GOMEMLIMIT environment
// variables always win; the limit is soft, so worst case is extra GC work,
// never an OOM.
func tuneRuntime(fleetN int) {
	if os.Getenv("GOMAXPROCS") == "" {
		runtime.GOMAXPROCS(1)
	}
	if os.Getenv("GOGC") == "" && os.Getenv("GOMEMLIMIT") == "" {
		debug.SetGCPercent(-1)
		debug.SetMemoryLimit(4<<20 + int64(fleetN)<<19)
	}
}

// runAgent runs one conversation in cwd: the final answer goes to out,
// diagnostics (tool trace, [mem], errors) to log. Returns the exit code:
// 0 done, 1 for API failure or the turn limit.
func runAgent(cfg config, cwd, prompt string, out, log io.Writer) int {
	msgs := []Message{
		{Role: "system", Content: systemPrompt},
		{Role: "user", Content: prompt},
	}
	for turn := 0; turn < cfg.maxTurns; turn++ {
		msgs = compact(msgs)
		body, _ := json.Marshal(Request{Model: cfg.model, Messages: msgs, Stream: cfg.stream, Tools: tools})
		r, err := call(cfg.client, cfg.endpoint, cfg.key, body, cfg.retries, cfg.stream)
		if err != nil {
			fmt.Fprintln(log, "failed:", err)
			return 1
		}
		if len(r.Choices) == 0 {
			fmt.Fprintln(log, "no choices")
			return 1
		}
		m := r.Choices[0].Message
		m.Role = "assistant" // some providers omit it; the echo back must not
		msgs = append(msgs, m)

		if len(m.ToolCalls) == 0 { // no tool call means the model is done
			fmt.Fprintln(out, m.Content)
			report(log)
			return 0
		}
		for _, tc := range m.ToolCalls {
			o := dispatch(cwd, tc.Function.Name, tc.Function.Args)
			fmt.Fprintf(log, "· %s(%s) -> %d bytes\n",
				tc.Function.Name, truncate(tc.Function.Args, logArgLimit), len(o))
			msgs = append(msgs, Message{Role: "tool", ToolCallID: tc.ID, Content: truncate(o, toolOutputLimit)})
		}
	}
	fmt.Fprintln(log, "turn limit")
	report(log)
	return 1
}

// runFleet (R9.FLEET) runs n agents concurrently in ONE process, one
// goroutine each, workdirs dir/a1..aN. Each agent's exit code lands in
// aI/exit and its combined output in aI/agent.log. Returns 0 iff every agent
// returned 0.
func runFleet(cfg config, n int, dir, prompt string) int {
	codes := make([]int, n)
	var wg sync.WaitGroup
	for i := 1; i <= n; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			codes[i-1] = fleetAgent(cfg, filepath.Join(dir, fmt.Sprintf("a%d", i)), prompt)
		}(i)
	}
	wg.Wait()
	report(os.Stderr)
	for _, c := range codes {
		if c != 0 {
			return 1
		}
	}
	return 0
}

// fleetAgent wraps one fleet slot: create its workdir and agent.log (answer
// and diagnostics both go there), run the agent, and record aI/exit. A panic
// in one agent marks that slot exit-1 instead of taking down the fleet.
func fleetAgent(cfg config, wd, prompt string) (code int) {
	defer func() {
		if p := recover(); p != nil {
			fmt.Fprintf(os.Stderr, "%s: panic: %v\n", wd, p)
			code = 1
		}
		os.WriteFile(filepath.Join(wd, "exit"), []byte(fmt.Sprintf("%d\n", code)), 0o644)
	}()
	if err := os.MkdirAll(wd, 0o755); err != nil {
		fmt.Fprintf(os.Stderr, "%s: %v\n", wd, err)
		return 1
	}
	f, err := os.Create(filepath.Join(wd, "agent.log"))
	if err != nil {
		fmt.Fprintf(os.Stderr, "%s: %v\n", wd, err)
		return 1
	}
	defer f.Close()
	return runAgent(cfg, wd, prompt, f, f)
}

func main() {
	cwd := flag.String("C", ".", "working directory")
	model := flag.String("m", "stealth/ox-alpha", "model")
	maxTurns := flag.Int("turns", 20, "max turns")
	retries := flag.Int("retries", 8, "retries on 429/5xx")
	stream := flag.Bool("stream", false, "request SSE streaming responses")
	fleet := flag.Int("fleet", 0, "run N agents concurrently in one process: --fleet N <fleetdir> <prompt>")
	flag.Parse()
	tuneRuntime(*fleet)

	key := os.Getenv("OPENROUTER_API_KEY")
	if key == "" {
		fmt.Fprintln(os.Stderr, "no OPENROUTER_API_KEY")
		os.Exit(1)
	}
	endpoint := os.Getenv("OPENROUTER_URL") // §6 conformance hook
	if endpoint == "" {
		endpoint = defaultEndpoint
	}

	// One pooled client for the whole process; in fleet mode the pool is
	// sized so every agent can keep a connection alive between its turns.
	transport := http.DefaultTransport.(*http.Transport).Clone()
	if *fleet > 0 {
		transport.MaxIdleConns = *fleet
		transport.MaxIdleConnsPerHost = *fleet
	}
	cfg := config{
		client:   &http.Client{Timeout: 180 * time.Second, Transport: transport},
		endpoint: endpoint,
		key:      key,
		model:    *model,
		stream:   *stream,
		maxTurns: *maxTurns,
		retries:  *retries,
	}

	args := flag.Args()
	if *fleet > 0 {
		if len(args) < 2 {
			fmt.Fprintln(os.Stderr, "--fleet needs <fleetdir> <prompt>")
			os.Exit(1)
		}
		os.Exit(runFleet(cfg, *fleet, args[0], strings.Join(args[1:], " ")))
	}
	os.Exit(runAgent(cfg, *cwd, strings.Join(args, " "), os.Stdout, os.Stderr))
}

// report prints the [mem] line the benchmark harness scrapes.
func report(w io.Writer) {
	b, _ := os.ReadFile("/proc/self/smaps_rollup")
	var rss, pss int
	for _, ln := range strings.Split(string(b), "\n") {
		if strings.HasPrefix(ln, "Rss:") {
			fmt.Sscanf(ln[4:], "%d", &rss)
		} else if strings.HasPrefix(ln, "Pss:") {
			fmt.Sscanf(ln[4:], "%d", &pss)
		}
	}
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	fmt.Fprintf(w, "[mem] RSS=%.1fM PSS=%.1fM heap=%.1fM goroutines=%d\n",
		float64(rss)/1024, float64(pss)/1024, float64(ms.HeapAlloc)/1048576, runtime.NumGoroutine())
}
