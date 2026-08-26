// minimal: an agent is HTTP + tool calling + JSON. This is that claim, literally.
// stdlib only, no deps. Same task, same model, same scoring as the pi runs.
// v2: adds the edit tool (F6) and deterministic context compaction (F5).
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
	"strings"
	"time"
)

// ---- the entire wire model, mapped to structs ----

type Msg struct {
	Role       string     `json:"role"`
	Content    string     `json:"content,omitempty"`
	ToolCalls  []ToolCall `json:"tool_calls,omitempty"`
	ToolCallID string     `json:"tool_call_id,omitempty"`
}

type ToolCall struct {
	ID   string `json:"id"`
	Type string `json:"type"`
	Fn   struct {
		Name string `json:"name"`
		Args string `json:"arguments"`
	} `json:"function"`
}

type Tool struct {
	Type string `json:"type"`
	Fn   struct {
		Name string `json:"name"`
		Desc string `json:"description"`
		Params any  `json:"parameters"`
	} `json:"function"`
}

type Req struct {
	Model    string `json:"model"`
	Messages []Msg  `json:"messages"`
	Tools    []Tool `json:"tools,omitempty"`
}

type Resp struct {
	Choices []struct {
		Message      Msg    `json:"message"`
		FinishReason string `json:"finish_reason"`
	} `json:"choices"`
	Error *struct {
		Message string `json:"message"`
		Code    int    `json:"code"`
	} `json:"error"`
}

// ---- tools ----

func schema(props map[string]string, req ...string) any {
	p := map[string]any{}
	for k, d := range props {
		p[k] = map[string]any{"type": "string", "description": d}
	}
	return map[string]any{"type": "object", "properties": p, "required": req}
}

func tool(name, desc string, params any) Tool {
	var t Tool
	t.Type = "function"
	t.Fn.Name, t.Fn.Desc, t.Fn.Params = name, desc, params
	return t
}

var tools = []Tool{
	tool("bash", "Run a shell command in the working directory.",
		schema(map[string]string{"cmd": "the command"}, "cmd")),
	tool("read", "Read a file.",
		schema(map[string]string{"path": "relative path"}, "path")),
	tool("write", "Write a file, replacing it entirely.",
		schema(map[string]string{"path": "relative path", "content": "full contents"}, "path", "content")),
	tool("edit", "Replace an exact string in a file. The old string must appear exactly once.",
		schema(map[string]string{"path": "relative path", "old_string": "exact text to replace",
			"new_string": "replacement text"}, "path", "old_string", "new_string")),
}

func dispatch(cwd, name, argsJSON string) string {
	var a map[string]string
	if err := json.Unmarshal([]byte(argsJSON), &a); err != nil {
		return "bad arguments: " + err.Error()
	}
	switch name {
	case "bash":
		c := exec.Command("bash", "-c", a["cmd"])
		c.Dir = cwd
		out, err := c.CombinedOutput()
		if err != nil {
			return fmt.Sprintf("exit error: %v\n%s", err, out)
		}
		return string(out)
	case "read":
		b, err := os.ReadFile(filepath.Join(cwd, a["path"]))
		if err != nil {
			return "error: " + err.Error()
		}
		return string(b)
	case "write":
		if err := os.WriteFile(filepath.Join(cwd, a["path"]), []byte(a["content"]), 0o644); err != nil {
			return "error: " + err.Error()
		}
		return "wrote " + a["path"]
	case "edit":
		p := filepath.Join(cwd, a["path"])
		b, err := os.ReadFile(p)
		if err != nil {
			return "error: " + err.Error()
		}
		s := string(b)
		switch n := strings.Count(s, a["old_string"]); {
		case n == 0:
			return "error: old_string not found"
		case n > 1:
			return fmt.Sprintf("error: old_string is not unique (%d matches)", n)
		}
		if err := os.WriteFile(p, []byte(strings.Replace(s, a["old_string"], a["new_string"], 1)), 0o644); err != nil {
			return "error: " + err.Error()
		}
		return "edited " + a["path"]
	}
	return "unknown tool " + name
}

// ---- context compaction (F5) ----

const budget = 120000
const marker = "[compacted: earlier turns removed]"

func size(ms []Msg) int {
	n := 0
	for _, m := range ms {
		n += len(m.Content)
	}
	return n
}

// compact is a pure function keeping total message content under budget.
// Step 1 truncates ALL tool outputs older than the last 6 messages,
// unconditionally (§7: no budget gate, no early exit); step 2, only if over
// budget, drops the oldest (assistant, tool*) turn groups, leaving one marker.
// Never removed: the system message, the first user message, the last 6.
func compact(ms []Msg) []Msg {
	out := append([]Msg(nil), ms...)
	for i := 0; i < len(out)-6; i++ {
		if out[i].Role == "tool" && len(out[i].Content) > 500 {
			out[i].Content = out[i].Content[:500] + "...[compacted]"
		}
	}
	if size(out) <= budget {
		return out
	}
	i := 2 // past system + first user
	already := i < len(out) && out[i].Content == marker
	if already {
		i++
	}
	dropped := false
	for size(out) > budget && i < len(out)-6 && out[i].Role == "assistant" {
		j := i + 1
		for j < len(out) && out[j].Role == "tool" {
			j++
		}
		if j > len(out)-6 { // group reaches into the protected tail
			break
		}
		out = append(out[:i], out[j:]...)
		dropped = true
	}
	if dropped && !already {
		out = append(out[:i], append([]Msg{{Role: "user", Content: marker}}, out[i:]...)...)
	}
	return out
}

// ---- the loop ----

func main() {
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
	url := os.Getenv("OPENROUTER_URL") // §6 conformance hook
	if url == "" {
		url = "https://openrouter.ai/api/v1/chat/completions"
	}
	msgs := []Msg{
		{Role: "system", Content: "You are a coding agent. Use the tools to inspect and edit files in the working directory. When the task is done, reply with a short summary and no tool call."},
		{Role: "user", Content: strings.Join(flag.Args(), " ")},
	}
	client := &http.Client{Timeout: 180 * time.Second}

	for turn := 0; turn < *maxTurns; turn++ {
		msgs = compact(msgs)
		body, _ := json.Marshal(Req{Model: *model, Messages: msgs, Tools: tools})
		r, err := call(client, url, key, body, *retries)
		if err != nil {
			fmt.Fprintln(os.Stderr, "failed:", err)
			os.Exit(1)
		}
		if len(r.Choices) == 0 {
			fmt.Fprintln(os.Stderr, "no choices")
			os.Exit(1)
		}
		m := r.Choices[0].Message
		m.Role = "assistant"
		msgs = append(msgs, m)

		if len(m.ToolCalls) == 0 {
			fmt.Println(m.Content)
			report()
			return
		}
		for _, tc := range m.ToolCalls {
			out := dispatch(*cwd, tc.Fn.Name, tc.Fn.Args)
			fmt.Fprintf(os.Stderr, "· %s(%s) -> %d bytes\n", tc.Fn.Name, truncS(tc.Fn.Args, 120), len(out))
			msgs = append(msgs, Msg{Role: "tool", ToolCallID: tc.ID, Content: truncS(out, 30000)})
		}
	}
	fmt.Fprintln(os.Stderr, "turn limit")
	report()
	os.Exit(1)
}

// call POSTs body and retries on transport errors, HTTP 429/5xx, and body-level
// 429s. r is declared per attempt: Unmarshal leaves fields absent from the new
// JSON untouched, so reusing r across attempts kept a stale r.Error forever.
func call(c *http.Client, url, key string, body []byte, retries int) (Resp, error) {
	var lastErr error
	for attempt := 0; attempt <= retries; attempt++ {
		var r Resp
		req, _ := http.NewRequest("POST", url, bytes.NewReader(body))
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
		if resp.StatusCode == 429 || resp.StatusCode >= 500 {
			lastErr = fmt.Errorf("http %d: %s", resp.StatusCode, truncS(string(raw), 120))
			backoff(attempt)
			continue
		}
		if err := json.Unmarshal(raw, &r); err != nil {
			lastErr = fmt.Errorf("decode: %v", err)
			backoff(attempt)
			continue
		}
		if r.Error != nil {
			lastErr = fmt.Errorf("api %d: %s", r.Error.Code, r.Error.Message)
			if r.Error.Code == 429 {
				backoff(attempt)
				continue
			}
			return Resp{}, lastErr
		}
		return r, nil
	}
	return Resp{}, lastErr
}

func backoff(attempt int) {
	d := time.Duration(1<<uint(attempt)) * time.Second
	if d > 30*time.Second {
		d = 30 * time.Second
	}
	time.Sleep(d)
}

func truncS(s string, n int) string {
	if len(s) > n {
		return s[:n] + "...[truncated]"
	}
	return s
}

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
