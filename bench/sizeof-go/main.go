package main

import (
	"fmt"
	"unsafe"

	"github.com/sky-valley/pi/ai"
	"github.com/sky-valley/pi/coding"
)

func main() {
	fmt.Println("STRUCT               BYTES   what it is")
	fmt.Println("-------------------- -----   -------------------------------------------")
	p := func(n string, sz uintptr, what string) {
		fmt.Printf("%-20s %5d   %s\n", n, sz, what)
	}
	p("TextContent", unsafe.Sizeof(ai.TextContent{}), "one text block in a message")
	p("ToolCall", unsafe.Sizeof(ai.ToolCall{}), "one tool invocation")
	p("UserMessage", unsafe.Sizeof(ai.UserMessage{}), "one user turn")
	p("AssistantMessage", unsafe.Sizeof(ai.AssistantMessage{}), "one assistant turn")
	p("ToolResultMessage", unsafe.Sizeof(ai.ToolResultMessage{}), "one tool result turn")
	p("Usage", unsafe.Sizeof(ai.Usage{}), "token accounting")
	p("Tool", unsafe.Sizeof(ai.Tool{}), "one tool DEFINITION (schema)")
	p("Context", unsafe.Sizeof(ai.Context{}), "the whole conversation header")
	p("Model", unsafe.Sizeof(ai.Model{}), "model metadata")
	p("SessionOptions", unsafe.Sizeof(coding.SessionOptions{}), "session config")
	fmt.Println()
	fmt.Println("NOTE: Sizeof counts the struct HEADER only. Strings/slices are")
	fmt.Println("pointers (16/24 bytes); their payload is separate heap.")
}
