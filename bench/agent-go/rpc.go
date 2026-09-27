package agent

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"strings"
)

// rpcSession owns the queue; Client owns the one active native turn.
func rpcSession(cfg config, s *Session) int {
	cfg.events = &eventEmitter{writer: os.Stdout}
	client := &Client{state: s, cfg: cfg}
	defer client.Close()
	type request struct {
		ID     string  `json:"id"`
		Method string  `json:"method"`
		Text   *string `json:"text"`
	}
	type input struct {
		line string
		err  error
	}
	lines := make(chan input, 16)
	go func() {
		defer close(lines)
		scan := bufio.NewScanner(os.Stdin)
		scan.Buffer(make([]byte, 4096), 1024*1024)
		for scan.Scan() {
			lines <- input{line: scan.Text()}
		}
		if err := scan.Err(); err != nil {
			lines <- input{err: err}
		}
	}()
	queue := []request{}
	done := make(chan Result, 1)
	active := false
	quitting := false
	respond := func(id string, ok bool, problem string, state *State) {
		cfg.events.emit(Event{Type: "response", ID: id, OK: &ok, Error: problem, State: state})
	}
	for {
		if !active && len(queue) > 0 {
			req := queue[0]
			queue = queue[1:]
			run, err := client.prepare(context.Background(), req.ID, *req.Text)
			if err != nil {
				failed := cfg
				failed.requestID = req.ID
				failed.emit(Event{Type: "turn_start"})
				failed.emit(Event{Type: "turn_end", Status: "error", Error: err.Error()})
				continue
			}
			active = true
			go func() { result, _ := run(); done <- result }()
		}
		if quitting && !active && len(queue) == 0 {
			return 0
		}
		select {
		case <-done:
			active = false
		case line, ok := <-lines:
			if !ok {
				lines = nil
				quitting = true
				continue
			}
			if line.err != nil {
				respond("", false, line.err.Error(), nil)
				quitting = true
				continue
			}
			var req request
			if err := json.Unmarshal([]byte(line.line), &req); err != nil || strings.TrimSpace(req.ID) == "" || req.Method == "" {
				respond(req.ID, false, "request requires string id and method", nil)
				continue
			}
			if quitting {
				respond(req.ID, false, "session is closing", nil)
				continue
			}
			switch req.Method {
			case "prompt", "followup":
				if req.Text == nil || strings.TrimSpace(*req.Text) == "" {
					respond(req.ID, false, "text required", nil)
					continue
				}
				if len(queue) >= 1024 {
					respond(req.ID, false, "queue full", nil)
					continue
				}
				queue = append(queue, req)
				respond(req.ID, true, "", nil)
			case "steer":
				if req.Text == nil || strings.TrimSpace(*req.Text) == "" {
					respond(req.ID, false, "text required", nil)
					continue
				}
				err := client.Steer(*req.Text)
				if err != nil {
					respond(req.ID, false, err.Error(), nil)
				} else {
					respond(req.ID, true, "", nil)
				}
			case "cancel":
				ok := client.Cancel()
				problem := ""
				if !ok {
					problem = "no active task"
				}
				respond(req.ID, ok, problem, nil)
			case "state":
				state := client.State()
				state.Busy = active
				state.Queued = len(queue)
				respond(req.ID, true, "", &state)
			case "quit":
				respond(req.ID, true, "", nil)
				quitting = true
				lines = nil
			default:
				respond(req.ID, false, fmt.Sprintf("unknown method %q", req.Method), nil)
			}
		}
	}
}
