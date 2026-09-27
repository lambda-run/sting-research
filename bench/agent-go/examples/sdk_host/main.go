package main

import (
	agent "agent-go"
	"context"
	"encoding/json"
	"fmt"
	"os"
)

func main() {
	if len(os.Args) != 4 {
		fmt.Fprintln(os.Stderr, "usage: sdk-host CWD MODEL PROMPT")
		os.Exit(2)
	}
	encoder := json.NewEncoder(os.Stdout)
	client, err := agent.New(agent.Options{EnableExtensions: os.Getenv("AGENT_EXTENSIONS") == "1", Cwd: os.Args[1], Model: os.Args[2], OnEvent: func(event agent.Event) {
		if err := encoder.Encode(event); err != nil {
			fmt.Fprintln(os.Stderr, err)
		}
	}})
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	_, err = client.Submit(context.Background(), os.Args[3])
	closeErr := client.Close()
	if err != nil || closeErr != nil {
		fmt.Fprintln(os.Stderr, err, closeErr)
		os.Exit(1)
	}
}
