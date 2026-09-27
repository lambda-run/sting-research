package agent

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// ---- F5: compaction ----

// history builds: system, first user, then n (assistant, tool) turn groups,
// with the given content sizes for assistant and tool messages.
func history(n, asstLen, toolLen int) []Message {
	ms := []Message{
		{Role: "system", Content: "sys"},
		{Role: "user", Content: "task"},
	}
	for i := 0; i < n; i++ {
		ms = append(ms,
			Message{Role: "assistant", Content: strings.Repeat("a", asstLen)},
			Message{Role: "tool", ToolCallID: fmt.Sprintf("c%d", i), Content: strings.Repeat("t", toolLen)},
		)
	}
	return ms
}

func TestCompactSmallHistoryIsIdentity(t *testing.T) {
	ms := history(5, 100, 100) // all tool outputs <= 500B: nothing to do
	out := compact(ms)
	if len(out) != len(ms) {
		t.Fatalf("length changed: %d -> %d", len(ms), len(out))
	}
	for i := range ms {
		if out[i].Role != ms[i].Role || out[i].Content != ms[i].Content {
			t.Fatalf("message %d changed", i)
		}
	}
}

// §7: step 1 is unconditional — old tool outputs are truncated even when the
// total is under budget, so the wire bytes are language-independent.
func TestCompactStep1RunsUnderBudget(t *testing.T) {
	// 10 msgs, ~100KB (under budget); the tool msg at index 3 is older
	// than the last 6.
	ms := history(4, 100, 25000)
	if totalSize(ms) > budget {
		t.Fatal("test setup: history must be under budget")
	}
	out := compact(ms)
	if len(out) != len(ms) {
		t.Fatalf("length changed: %d -> %d", len(ms), len(out))
	}
	for i := 2; i < len(out)-6; i++ {
		if out[i].Role == "tool" && out[i].Content != ms[i].Content[:500]+"...[compacted]" {
			t.Fatalf("old tool msg %d not truncated under budget", i)
		}
	}
	for i := len(out) - 6; i < len(out); i++ {
		if out[i].Content != ms[i].Content {
			t.Fatalf("protected tail msg %d changed", i)
		}
	}
	if len(ms[3].Content) != 25000 {
		t.Fatal("input slice was mutated")
	}
}

func TestCompactStep1TruncatesOldToolOutput(t *testing.T) {
	ms := history(10, 10, 20000) // 22 msgs, ~200KB, truncation alone suffices
	out := compact(ms)
	if got := totalSize(out); got > budget {
		t.Fatalf("size %d over budget %d", got, budget)
	}
	if len(out) != len(ms) {
		t.Fatalf("step 1 must not remove messages: %d -> %d", len(ms), len(out))
	}
	// old tool messages truncated to first 500 bytes + suffix
	for i := 2; i < len(out)-6; i++ {
		if out[i].Role == "tool" {
			want := ms[i].Content[:500] + "...[compacted]"
			if out[i].Content != want {
				t.Fatalf("tool msg %d not truncated correctly", i)
			}
		}
	}
	// protected: last 6 messages, system, first user
	for i := len(out) - 6; i < len(out); i++ {
		if out[i].Content != ms[i].Content {
			t.Fatalf("protected tail msg %d changed", i)
		}
	}
	if out[0].Content != "sys" || out[1].Content != "task" {
		t.Fatal("system/first-user changed")
	}
	// purity: input untouched
	if len(ms[2].Content) != 10 || len(ms[3].Content) != 20000 {
		t.Fatal("input slice was mutated")
	}
}

func TestCompactStep2DropsOldestGroups(t *testing.T) {
	// big assistant messages: step 1 (tool truncation) cannot reach budget
	ms := history(60, 5000, 600) // ~336KB in assistant content alone
	out := compact(ms)
	if got := totalSize(out); got > budget {
		t.Fatalf("size %d over budget %d", got, budget)
	}
	if out[0].Content != "sys" || out[1].Content != "task" {
		t.Fatal("system/first-user changed")
	}
	if out[2].Role != "user" || out[2].Content != marker {
		t.Fatalf("expected single marker at index 2, got %q/%q", out[2].Role, out[2].Content)
	}
	// marker inserted exactly once
	count := 0
	for _, m := range out {
		if m.Content == marker {
			count++
		}
	}
	if count != 1 {
		t.Fatalf("marker appears %d times", count)
	}
	// last 6 of the input survive verbatim
	for k := 1; k <= 6; k++ {
		in, o := ms[len(ms)-k], out[len(out)-k]
		if in.Role != o.Role || in.Content != o.Content || in.ToolCallID != o.ToolCallID {
			t.Fatalf("protected tail msg -%d changed", k)
		}
	}
	// ordering preserved: surviving groups are a contiguous suffix of the input
	tail := out[3:]
	off := len(ms) - len(tail)
	for k, m := range tail {
		in := ms[off+k]
		if in.Role != m.Role || in.ToolCallID != m.ToolCallID {
			t.Fatalf("survivor %d is not input msg %d: order broken", k, off+k)
		}
	}
	// groups removed whole: first survivor after marker is an assistant msg
	if tail[0].Role != "assistant" {
		t.Fatalf("first survivor is %q, group split", tail[0].Role)
	}
}

func TestCompactStableWhenMarkerPresent(t *testing.T) {
	out := compact(history(60, 5000, 600))
	// grow it past budget again, as the live loop would
	out = append(out,
		Message{Role: "assistant", Content: strings.Repeat("a", 5000)},
		Message{Role: "tool", ToolCallID: "cX", Content: strings.Repeat("t", 30000)})
	out2 := compact(out)
	if got := totalSize(out2); got > budget {
		t.Fatalf("size %d over budget %d", got, budget)
	}
	count := 0
	for _, m := range out2 {
		if m.Content == marker {
			count++
		}
	}
	if count != 1 {
		t.Fatalf("marker appears %d times after recompaction", count)
	}
}

// ---- call: retry loop ----

func replay(t *testing.T, bodies []string, codes []int) (*httptest.Server, *int) {
	t.Helper()
	n := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		i := n
		if i >= len(bodies) {
			i = len(bodies) - 1
		}
		n++
		w.WriteHeader(codes[i])
		fmt.Fprint(w, bodies[i])
	}))
	t.Cleanup(srv.Close)
	return srv, &n
}

const okBody = `{"choices":[{"message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}]}`

// clientFor builds a config pointed at srv with the given retry budget.
func clientFor(srv *httptest.Server, retries int, stream bool) config {
	return config{client: srv.Client(), endpoint: srv.URL, key: "k",
		model: "m", stream: stream, maxTurns: 20, retries: retries, sseIdle: sseIdle}
}

// Regression (validator scenario V5/body429): an HTTP-200 body-level 429 must
// not leave a stale r.Error that survives the next attempt's Unmarshal.
func TestCallBody429ThenSuccess(t *testing.T) {
	srv, n := replay(t, []string{`{"error":{"message":"rate limited","code":429}}`, okBody}, []int{200, 200})
	r, err := clientFor(srv, 3, false).call([]byte("{}"))
	if err != nil {
		t.Fatalf("call failed: %v", err)
	}
	if *n != 2 {
		t.Fatalf("expected 2 requests, got %d", *n)
	}
	if len(r.Choices) == 0 || r.Choices[0].Message.Content != "ok" {
		t.Fatalf("bad response: %+v", r)
	}
}

func TestCallHTTP429ThenSuccess(t *testing.T) {
	srv, n := replay(t, []string{`slow down`, okBody}, []int{429, 200})
	r, err := clientFor(srv, 3, false).call([]byte("{}"))
	if err != nil || *n != 2 || len(r.Choices) == 0 {
		t.Fatalf("err=%v requests=%d resp=%+v", err, *n, r)
	}
}

func TestCallFatalAPIErrorDoesNotRetry(t *testing.T) {
	srv, n := replay(t, []string{`{"error":{"message":"bad key","code":401}}`}, []int{200})
	_, err := clientFor(srv, 3, false).call([]byte("{}"))
	if err == nil || !strings.Contains(err.Error(), "api 401") {
		t.Fatalf("expected api 401 error, got %v", err)
	}
	if *n != 1 {
		t.Fatalf("non-429 api error must not retry, got %d requests", *n)
	}
}

// R7.4: the retry budget is exhausted without a trailing sleep. With
// retries=1 the old loop slept 1s + 2s; now only the 0.5-1s gap between the
// two attempts remains, so a 2s ceiling separates the behaviors cleanly.
func TestCallNoSleepAfterLastAttempt(t *testing.T) {
	srv, n := replay(t, []string{`down`}, []int{500})
	start := time.Now()
	_, err := clientFor(srv, 1, false).call([]byte("{}"))
	if err == nil || !strings.Contains(err.Error(), "http 500") {
		t.Fatalf("want http 500 error, got %v", err)
	}
	if *n != 2 {
		t.Fatalf("want 2 attempts, got %d", *n)
	}
	if el := time.Since(start); el > 2*time.Second {
		t.Fatalf("slept after the final attempt: %v", el)
	}
}

// R7.3: full jitter — never below base/2, never above base, capped at
// maxBackoff, and not constant across calls.
func TestBackoffJitterBounds(t *testing.T) {
	distinct := map[time.Duration]bool{}
	for attempt, base := range []time.Duration{time.Second, 2 * time.Second, 4 * time.Second} {
		for i := 0; i < 200; i++ {
			d := backoff(attempt)
			if d < base/2 || d > base {
				t.Fatalf("attempt %d: delay %v outside [%v, %v]", attempt, d, base/2, base)
			}
			distinct[d] = true
		}
	}
	if len(distinct) < 10 {
		t.Fatalf("backoff is not jittered: %d distinct values", len(distinct))
	}
	for _, attempt := range []int{5, 8, 64, 1 << 20} {
		if d := backoff(attempt); d < maxBackoff/2 || d > maxBackoff {
			t.Fatalf("attempt %d: delay %v not capped to [%v, %v]", attempt, d, maxBackoff/2, maxBackoff)
		}
	}
}

// ---- F6: edit ----

func args(t *testing.T, m map[string]string) string {
	t.Helper()
	b, err := json.Marshal(m)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func TestEditReplacesUniqueMatch(t *testing.T) {
	d := t.TempDir()
	os.WriteFile(filepath.Join(d, "f.go"), []byte("func a() {}\nfunc b() {}\n"), 0o644)
	got := dispatch(d, "edit", args(t, map[string]string{
		"path": "f.go", "old_string": "func b() {}", "new_string": "func b() { return }"}))
	if got != "edited f.go" {
		t.Fatalf("got %q", got)
	}
	b, _ := os.ReadFile(filepath.Join(d, "f.go"))
	if string(b) != "func a() {}\nfunc b() { return }\n" {
		t.Fatalf("file content wrong: %q", b)
	}
}

func TestEditNotFound(t *testing.T) {
	d := t.TempDir()
	os.WriteFile(filepath.Join(d, "f.txt"), []byte("hello"), 0o644)
	got := dispatch(d, "edit", args(t, map[string]string{
		"path": "f.txt", "old_string": "absent", "new_string": "x"}))
	if got != "error: old_string not found" {
		t.Fatalf("got %q", got)
	}
}

func TestEditNotUnique(t *testing.T) {
	d := t.TempDir()
	os.WriteFile(filepath.Join(d, "f.txt"), []byte("aa bb aa"), 0o644)
	got := dispatch(d, "edit", args(t, map[string]string{
		"path": "f.txt", "old_string": "aa", "new_string": "x"}))
	if got != "error: old_string is not unique (2 matches)" {
		t.Fatalf("got %q", got)
	}
	b, _ := os.ReadFile(filepath.Join(d, "f.txt"))
	if string(b) != "aa bb aa" {
		t.Fatal("file must be untouched on error")
	}
}

func TestEditMissingFile(t *testing.T) {
	got := dispatch(t.TempDir(), "edit", args(t, map[string]string{
		"path": "nope.txt", "old_string": "a", "new_string": "b"}))
	if !strings.HasPrefix(got, "error: ") {
		t.Fatalf("got %q", got)
	}
}

// ---- R7.2: tool-call arguments count toward the budget ----

func TestMsgSizeCountsToolCallArgs(t *testing.T) {
	m := Message{Role: "assistant", Content: "ab",
		ToolCalls: []ToolCall{{ID: "c1", Type: "function",
			Function: FunctionCall{Name: "write", Args: "xyz"}}}}
	if got := msgSize(m); got != 2+5+3 {
		t.Fatalf("msgSize = %d, want 10", got)
	}
}

// argHistory builds: system, first user, then n (assistant-with-tool-call,
// tool-result) turn groups where the payload lives in the ARGUMENTS.
func argHistory(n, argLen int) []Message {
	ms := []Message{
		{Role: "system", Content: "sys"},
		{Role: "user", Content: "task"},
	}
	for i := 0; i < n; i++ {
		ms = append(ms,
			Message{Role: "assistant", ToolCalls: []ToolCall{{
				ID: fmt.Sprintf("c%d", i), Type: "function",
				Function: FunctionCall{Name: "write", Args: strings.Repeat("x", argLen)}}}},
			Message{Role: "tool", ToolCallID: fmt.Sprintf("c%d", i), Content: "ok"},
		)
	}
	return ms
}

func TestCompactTruncatesOldToolCallArgs(t *testing.T) {
	ms := argHistory(6, 20000) // 14 msgs; indices 2,4,6 are old assistants
	out := compact(ms)
	if len(out) != len(ms) {
		t.Fatalf("length changed: %d -> %d", len(ms), len(out))
	}
	for i := 0; i < len(out)-6; i++ {
		if out[i].Role != "assistant" {
			continue
		}
		tc := out[i].ToolCalls[0]
		want := ms[i].ToolCalls[0].Function.Args[:500] + "...[compacted]"
		if tc.Function.Args != want {
			t.Fatalf("old assistant %d args not truncated", i)
		}
		if tc.ID != ms[i].ToolCalls[0].ID || tc.Function.Name != "write" || tc.Type != "function" {
			t.Fatalf("old assistant %d tool-call metadata changed", i)
		}
	}
	for i := len(out) - 6; i < len(out); i++ {
		if out[i].Role == "assistant" && len(out[i].ToolCalls[0].Function.Args) != 20000 {
			t.Fatalf("protected tail assistant %d was truncated", i)
		}
	}
	// purity: the input's tool calls must be untouched (clone-before-modify)
	for i := range ms {
		if ms[i].Role == "assistant" && len(ms[i].ToolCalls[0].Function.Args) != 20000 {
			t.Fatalf("input msg %d tool-call args were mutated", i)
		}
	}
}

// Regression for the red-team evasion: payloads hidden in arguments used to
// bypass the budget entirely (content-only measure). Now they are bounded.
func TestCompactBoundsArgumentPayloads(t *testing.T) {
	ms := argHistory(12, 30000) // ~360KB of arguments, near-zero content
	out := compact(ms)
	if got := totalSize(out); got > budget {
		t.Fatalf("size %d over budget %d", got, budget)
	}
	for k := 1; k <= 6; k++ {
		in, o := ms[len(ms)-k], out[len(out)-k]
		if in.Role != o.Role || in.Content != o.Content {
			t.Fatalf("protected tail msg -%d changed", k)
		}
	}
}

// R7.2 disambiguation: truncation is per tool_call arguments string,
// individually — never the concatenation, never the name, and calls at or
// under 500B are left alone even when a sibling call in the same message is
// truncated.
func TestCompactTruncatesArgsPerToolCall(t *testing.T) {
	big := strings.Repeat("B", 600)
	small := strings.Repeat("s", 400)
	ms := []Message{
		{Role: "system", Content: "sys"},
		{Role: "user", Content: "task"},
		{Role: "assistant", ToolCalls: []ToolCall{
			{ID: "c1", Type: "function", Function: FunctionCall{Name: "write", Args: big}},
			{ID: "c2", Type: "function", Function: FunctionCall{Name: "bash", Args: small}},
		}},
		{Role: "tool", ToolCallID: "c1", Content: "ok"},
		{Role: "tool", ToolCallID: "c2", Content: "ok"},
		// padding so the assistant at index 2 is older than the last 6
		{Role: "assistant", Content: "a"}, {Role: "tool", ToolCallID: "c3", Content: "b"},
		{Role: "assistant", Content: "c"}, {Role: "tool", ToolCallID: "c4", Content: "d"},
		{Role: "assistant", Content: "e"}, {Role: "tool", ToolCallID: "c5", Content: "f"},
	}
	out := compact(ms)
	got := out[2].ToolCalls
	if got[0].Function.Args != big[:500]+"...[compacted]" {
		t.Fatalf("oversized call not truncated per-call: %d bytes", len(got[0].Function.Args))
	}
	if got[1].Function.Args != small {
		t.Fatal("sibling call under 500B must be left alone")
	}
	if got[0].Function.Name != "write" || got[1].Function.Name != "bash" {
		t.Fatal("tool_call names must never be truncated")
	}
	if got[0].ID != "c1" || got[1].ID != "c2" || got[0].Type != "function" {
		t.Fatal("tool_call metadata changed")
	}
	// per-call measure: name+args each, summed
	want := len("write") + 500 + len("...[compacted]") + len("bash") + 400
	if msgSize(out[2]) != want {
		t.Fatalf("msgSize = %d, want %d", msgSize(out[2]), want)
	}
	// input untouched
	if len(ms[2].ToolCalls[0].Function.Args) != 600 {
		t.Fatal("input mutated")
	}
}

// ---- R7.1: workdir confinement for file tools ----

func TestFileToolsRejectEscapingPaths(t *testing.T) {
	d := t.TempDir()
	outside := filepath.Join(d, "outside.txt")
	os.WriteFile(outside, []byte("secret"), 0o644)
	w := filepath.Join(d, "work")
	os.Mkdir(w, 0o755)

	for _, path := range []string{"../outside.txt", "sub/../../outside.txt", "..", "/etc/hostname", outside} {
		want := "error: path escapes working directory: " + path
		for tool, extra := range map[string]map[string]string{
			"read":  {},
			"write": {"content": "x"},
			"edit":  {"old_string": "a", "new_string": "b"},
		} {
			m := map[string]string{"path": path}
			for k, v := range extra {
				m[k] = v
			}
			if got := dispatch(w, tool, args(t, m)); got != want {
				t.Fatalf("%s(%q) = %q, want %q", tool, path, got, want)
			}
		}
	}
	// nothing escaped: the outside file is untouched
	if b, _ := os.ReadFile(outside); string(b) != "secret" {
		t.Fatal("write escaped the working directory")
	}
}

func TestFileToolsAllowLegitimatePaths(t *testing.T) {
	w := t.TempDir()
	os.Mkdir(filepath.Join(w, "sub"), 0o755)
	// dots in a NAME are not a ".." component
	for _, path := range []string{"a.txt", "a..b.txt", "sub/c.txt", "./d.txt"} {
		if got := dispatch(w, "write", args(t, map[string]string{"path": path, "content": "ok"})); got != "wrote "+path {
			t.Fatalf("write(%q) = %q", path, got)
		}
		if got := dispatch(w, "read", args(t, map[string]string{"path": path})); got != "ok" {
			t.Fatalf("read(%q) = %q", path, got)
		}
	}
	if got := dispatch(w, "edit", args(t, map[string]string{
		"path": "sub/c.txt", "old_string": "ok", "new_string": "edited"})); got != "edited sub/c.txt" {
		t.Fatalf("edit = %q", got)
	}
}

// ---- R9.STREAM: SSE assembly ----

func TestAssembleSSE(t *testing.T) {
	src := "retry: 100\r\n" +
		": keepalive comment\n" +
		"\n" +
		"data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\r\n" +
		"data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}\n" +
		"data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"ba\",\"arguments\":\"{\\\"cm\"}}]}}]}\n" +
		"data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"sh\",\"arguments\":\"d\\\":\\\"ls\\\"}\"}}]}}]}\n" +
		"data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"c2\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}\n" +
		"data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n" +
		"data: [DONE]\n"
	r, err := assembleSSE(strings.NewReader(src))
	if err != nil {
		t.Fatal(err)
	}
	if len(r.Choices) != 1 || r.Choices[0].FinishReason != "tool_calls" {
		t.Fatalf("bad choices: %+v", r)
	}
	m := r.Choices[0].Message
	if m.Role != "assistant" || m.Content != "Hello" {
		t.Fatalf("bad message: %+v", m)
	}
	if len(m.ToolCalls) != 2 {
		t.Fatalf("want 2 tool calls, got %d", len(m.ToolCalls))
	}
	c0, c1 := m.ToolCalls[0], m.ToolCalls[1]
	if c0.ID != "c1" || c0.Type != "function" || c0.Function.Name != "bash" || c0.Function.Args != `{"cmd":"ls"}` {
		t.Fatalf("call 0 misassembled: %+v", c0)
	}
	if c1.ID != "c2" || c1.Function.Name != "read" || c1.Function.Args != "{}" {
		t.Fatalf("call 1 misassembled: %+v", c1)
	}
}

func TestAssembleSSETruncated(t *testing.T) {
	for name, src := range map[string]string{
		"mid-JSON cut":        "data: {\"choices\":[{\"delta\":{\"content\":\"He",
		"EOF without finish":  "data: {\"choices\":[{\"delta\":{\"content\":\"He\"}}]}\n",
		"DONE without finish": "data: {\"choices\":[{\"delta\":{\"content\":\"He\"}}]}\ndata: [DONE]\n",
	} {
		_, err := assembleSSE(strings.NewReader(src))
		if err == nil || !strings.HasPrefix(err.Error(), "decode: ") {
			t.Fatalf("%s: want decode-class error, got %v", name, err)
		}
	}
}

func TestAssembleSSEErrorEvent(t *testing.T) {
	src := "data: {\"error\":{\"message\":\"rate limited\",\"code\":429}}\n"
	r, err := assembleSSE(strings.NewReader(src))
	if err != nil {
		t.Fatal(err)
	}
	if r.Error == nil || !r.Error.is429() {
		t.Fatalf("want body-level 429, got %+v", r)
	}
}

// b.ai returns the body-level error code as a string, not a number.
func TestAssembleSSEErrorEventStringCode(t *testing.T) {
	src := "data: {\"error\":{\"message\":\"rate limited\",\"code\":\"429\"}}\n"
	r, err := assembleSSE(strings.NewReader(src))
	if err != nil {
		t.Fatal(err)
	}
	if r.Error == nil || !r.Error.is429() {
		t.Fatalf("want body-level 429 from string code, got %+v", r)
	}
}

// A truncated stream must be retried like any decode failure.
func TestCallRetriesTruncatedStream(t *testing.T) {
	sseOK := "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n" +
		"data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n" +
		"data: [DONE]\n"
	srv, n := replay(t, []string{"data: {\"choices\":[{\"delta\":{\"content\":\"cut", sseOK}, []int{200, 200})
	r, err := clientFor(srv, 3, true).call([]byte("{}"))
	if err != nil || *n != 2 {
		t.Fatalf("err=%v requests=%d", err, *n)
	}
	if r.Choices[0].Message.Content != "ok" {
		t.Fatalf("bad assembled response: %+v", r)
	}
}

// R7.5: a stream that stops making progress is abandoned after sseIdle and
// retried, well before the 180s wall clock.
func TestCallAbandonsStalledStream(t *testing.T) {
	release := make(chan struct{})
	calls := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		calls++
		w.Header().Set("Content-Type", "text/event-stream")
		if calls == 1 { // first attempt: one delta, then silence
			fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"content\":\"He\"}}]}\n")
			w.(http.Flusher).Flush()
			<-release
			return
		}
		fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\ndata: [DONE]\n")
	}))
	t.Cleanup(srv.Close)
	t.Cleanup(func() { close(release) }) // runs before srv.Close: unblocks the handler
	cfg := clientFor(srv, 1, true)
	cfg.sseIdle = 200 * time.Millisecond
	start := time.Now()
	r, err := cfg.call([]byte("{}"))
	if err != nil || r.Choices[0].Message.Content != "ok" {
		t.Fatalf("err=%v resp=%+v", err, r)
	}
	if calls != 2 {
		t.Fatalf("want a retry after the stall, got %d calls", calls)
	}
	if el := time.Since(start); el > 5*time.Second {
		t.Fatalf("stall guard did not fire promptly: %v", el)
	}
}

// The idle guard reports the stall rather than a bare closed-body error.
func TestIdleReaderReportsStall(t *testing.T) {
	pr, pw := io.Pipe()
	t.Cleanup(func() { pw.Close() })
	r := newIdleReader(pr, 50*time.Millisecond)
	_, err := r.Read(make([]byte, 8))
	if err == nil || !strings.Contains(err.Error(), "stream stalled") {
		t.Fatalf("want stall error, got %v", err)
	}
}

// The stream field must appear in the request iff --stream is on.
func TestStreamFieldOnlyWhenEnabled(t *testing.T) {
	off, _ := json.Marshal(Request{Model: "m", Messages: nil, Tools: nil})
	if strings.Contains(string(off), "stream") {
		t.Fatalf("stream leaked into non-streaming request: %s", off)
	}
	on, _ := json.Marshal(Request{Model: "m", Stream: true})
	if !strings.Contains(string(on), `"stream":true`) {
		t.Fatalf("stream missing from streaming request: %s", on)
	}
}

// ---- R9.FLEET ----

func TestFleetRunsAgentsInProcess(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		b, _ := io.ReadAll(req.Body)
		var r Request
		json.Unmarshal(b, &r)
		asst := 0
		for _, m := range r.Messages {
			if m.Role == "assistant" {
				asst++
			}
		}
		if asst == 0 {
			fmt.Fprint(w, `{"choices":[{"message":{"role":"assistant","tool_calls":[{"id":"c1","type":"function","function":{"name":"bash","arguments":"{\"cmd\":\"echo fleet-tick\"}"}}]},"finish_reason":"tool_calls"}]}`)
			return
		}
		fmt.Fprint(w, okBody)
	}))
	t.Cleanup(srv.Close)
	dir := t.TempDir()
	if code := runFleet(clientFor(srv, 0, false), 3, dir, "task"); code != 0 {
		t.Fatalf("fleet exit = %d", code)
	}
	for i := 1; i <= 3; i++ {
		wd := filepath.Join(dir, fmt.Sprintf("a%d", i))
		if b, _ := os.ReadFile(filepath.Join(wd, "exit")); string(b) != "0\n" {
			t.Fatalf("a%d exit = %q", i, b)
		}
		lg, _ := os.ReadFile(filepath.Join(wd, "agent.log"))
		if !strings.Contains(string(lg), "· bash -> 11 bytes\n") || !strings.HasSuffix(string(lg), "ok\n") {
			t.Fatalf("a%d agent.log incomplete: %q", i, lg)
		}
	}
}
