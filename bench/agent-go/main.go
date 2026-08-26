// Command minagent2 is a minimal coding agent: the claim that an agent is
// just HTTP + tool calling + JSON, taken literally. It speaks the OpenRouter
// chat-completions protocol with only the standard library, exposes four
// tools (bash, read, write, edit), and loops until the model answers without
// a tool call or the turn limit is hit.
package main

import (
	"bytes"
	"encoding/json"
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
	Tools    []Tool    `json:"tools,omitempty"`
}

// Choice is one completion alternative; we only ever read the first.
type Choice struct {
	Message      Message `json:"message"`
	FinishReason string  `json:"finish_reason"`
}

// APIError is a body-level error, which can arrive on an HTTP 200.
type APIError struct {
	Message string `json:"message"`
	Code    int    `json:"code"`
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

// dispatch runs one tool call and returns its result as the string relayed to
// the model. Tool failures are reported in-band, never as Go errors: the model
// is expected to read them and adapt.
func dispatch(cwd, name, argsJSON string) string {
	var args map[string]string
	if err := json.Unmarshal([]byte(argsJSON), &args); err != nil {
		return "bad arguments: " + err.Error()
	}
	switch name {
	case "bash":
		return runBash(cwd, args["cmd"])
	case "read":
		return readFile(cwd, args["path"])
	case "write":
		return writeFile(cwd, args["path"], args["content"])
	case "edit":
		return editFile(cwd, args["path"], args["old_string"], args["new_string"])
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
		j := i + 1
		for j < len(out) && out[j].Role == "tool" {
			j++
		}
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
func call(c *http.Client, endpoint, key string, body []byte, retries int) (Response, error) {
	var lastErr error
	for attempt := 0; attempt <= retries; attempt++ {
		var r Response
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
		raw, _ := io.ReadAll(resp.Body)
		resp.Body.Close()
		if resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode >= 500 {
			lastErr = fmt.Errorf("http %d: %s", resp.StatusCode, truncate(string(raw), logArgLimit))
			backoff(attempt)
			continue
		}
		if err := json.Unmarshal(raw, &r); err != nil {
			lastErr = fmt.Errorf("decode: %w", err)
			backoff(attempt)
			continue
		}
		if r.Error != nil {
			lastErr = fmt.Errorf("api %d: %s", r.Error.Code, r.Error.Message)
			if r.Error.Code == http.StatusTooManyRequests {
				backoff(attempt)
				continue
			}
			return Response{}, lastErr
		}
		return r, nil
	}
	return Response{}, lastErr
}

// backoff sleeps 2^attempt seconds, capped at maxBackoff.
func backoff(attempt int) {
	d := time.Duration(1<<uint(attempt)) * time.Second
	if d > maxBackoff {
		d = maxBackoff
	}
	time.Sleep(d)
}

// truncate caps s at max bytes, appending a marker when it had to cut.
func truncate(s string, max int) string {
	if len(s) > max {
		return s[:max] + truncSuffix
	}
	return s
}

// ---- the agent loop ----

// tuneRuntime applies the §11 footprint defaults for this tiny
// single-goroutine process: one P, and GC driven purely by a small soft
// memory limit instead of the proportional GOGC target (measured: peak RSS
// ~12MB -> ~8MB solo, ~6.4MB -> ~2.7MB per-agent fleet PSS). Explicit
// GOMAXPROCS/GOGC/GOMEMLIMIT environment variables always win; the limit is
// soft, so worst case is extra GC work, never an OOM.
func tuneRuntime() {
	if os.Getenv("GOMAXPROCS") == "" {
		runtime.GOMAXPROCS(1)
	}
	if os.Getenv("GOGC") == "" && os.Getenv("GOMEMLIMIT") == "" {
		debug.SetGCPercent(-1)
		debug.SetMemoryLimit(4 << 20)
	}
}

func main() {
	tuneRuntime()
	cwd := flag.String("C", ".", "working directory")
	model := flag.String("m", "stealth/ox-alpha", "model")
	maxTurns := flag.Int("turns", 20, "max turns")
	retries := flag.Int("retries", 8, "retries on 429/5xx")
	flag.Parse()

	key := os.Getenv("OPENROUTER_API_KEY")
	if key == "" {
		fmt.Fprintln(os.Stderr, "no OPENROUTER_API_KEY")
		os.Exit(1)
	}
	endpoint := os.Getenv("OPENROUTER_URL") // §6 conformance hook
	if endpoint == "" {
		endpoint = defaultEndpoint
	}

	msgs := []Message{
		{Role: "system", Content: "You are a coding agent. Use the tools to inspect and edit files in the working directory. When the task is done, reply with a short summary and no tool call."},
		{Role: "user", Content: strings.Join(flag.Args(), " ")},
	}
	client := &http.Client{Timeout: 180 * time.Second}

	for turn := 0; turn < *maxTurns; turn++ {
		msgs = compact(msgs)
		body, _ := json.Marshal(Request{Model: *model, Messages: msgs, Tools: tools})
		r, err := call(client, endpoint, key, body, *retries)
		if err != nil {
			fmt.Fprintln(os.Stderr, "failed:", err)
			os.Exit(1)
		}
		if len(r.Choices) == 0 {
			fmt.Fprintln(os.Stderr, "no choices")
			os.Exit(1)
		}
		m := r.Choices[0].Message
		m.Role = "assistant" // some providers omit it; the echo back must not
		msgs = append(msgs, m)

		if len(m.ToolCalls) == 0 { // no tool call means the model is done
			fmt.Println(m.Content)
			report()
			return
		}
		for _, tc := range m.ToolCalls {
			out := dispatch(*cwd, tc.Function.Name, tc.Function.Args)
			fmt.Fprintf(os.Stderr, "· %s(%s) -> %d bytes\n",
				tc.Function.Name, truncate(tc.Function.Args, logArgLimit), len(out))
			msgs = append(msgs, Message{Role: "tool", ToolCallID: tc.ID, Content: truncate(out, toolOutputLimit)})
		}
	}
	fmt.Fprintln(os.Stderr, "turn limit")
	report()
	os.Exit(1)
}

// report prints the [mem] line the benchmark harness scrapes.
func report() {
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
	fmt.Fprintf(os.Stderr, "[mem] RSS=%.1fM PSS=%.1fM heap=%.1fM goroutines=%d\n",
		float64(rss)/1024, float64(pss)/1024, float64(ms.HeapAlloc)/1048576, runtime.NumGoroutine())
}
