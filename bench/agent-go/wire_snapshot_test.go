package main

import (
	"encoding/json"
	"os"
	"testing"
)

// TestWireSnapshot dumps the exact request bytes for a fixed conversation so
// the idiomatic pass can be diffed for wire identity. Temporary scaffolding.
func TestWireSnapshot(t *testing.T) {
	out := os.Getenv("WIRE_SNAPSHOT")
	if out == "" {
		t.Skip("set WIRE_SNAPSHOT=<path>")
	}
	tc := ToolCall{ID: "call_1", Type: "function"}
	tc.Function = FunctionCall{Name: "bash", Args: `{"cmd":"ls"}`}
	msgs := []Message{
		{Role: "system", Content: "You are a coding agent. Use the tools to inspect and edit files in the working directory. When the task is done, reply with a short summary and no tool call."},
		{Role: "user", Content: "conformance ping"},
		{Role: "assistant", Content: "looking", ToolCalls: []ToolCall{tc}},
		{Role: "tool", ToolCallID: "call_1", Content: "file.txt\n"},
	}
	b, err := json.Marshal(Request{Model: "stealth/ox-alpha", Messages: compact(msgs), Tools: tools})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(out, b, 0o644); err != nil {
		t.Fatal(err)
	}
}
