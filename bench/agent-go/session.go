package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
)

// Session snapshots retain original messages; requests use a compacted copy.
type Session struct {
	Version        int       `json:"version"`
	Cwd            string    `json:"cwd"`
	Model          string    `json:"model"`
	Messages       []Message `json:"messages"`
	Summary        string    `json:"summary,omitempty"`
	SummaryThrough int       `json:"summary_through,omitempty"`
	path           string
}

func projectPrompt(cwd string, disabled bool) (string, error) {
	if disabled {
		return systemPrompt, nil
	}
	dir, err := filepath.EvalSymlinks(cwd)
	if err != nil {
		return "", err
	}
	dir, err = filepath.Abs(dir)
	if err != nil {
		return "", err
	}
	var dirs []string
	for {
		dirs = append(dirs, dir)
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	var b strings.Builder
	b.WriteString(systemPrompt)
	for i := len(dirs) - 1; i >= 0; i-- {
		path := filepath.Join(dirs[i], "AGENTS.md")
		raw, err := os.ReadFile(path)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return "", err
		}
		if len(raw) > 1024*1024 {
			return "", fmt.Errorf("instruction file too large: %s", path)
		}
		fmt.Fprintf(&b, "\n\nProject instructions from %s:\n%s", path, raw)
	}
	return b.String(), nil
}

func newSession(cwd, model string, disabled bool) (*Session, error) {
	wd, err := filepath.Abs(cwd)
	if err != nil {
		return nil, err
	}
	wd, err = filepath.EvalSymlinks(wd)
	if err != nil {
		return nil, err
	}
	info, err := os.Stat(wd)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() {
		return nil, fmt.Errorf("working directory is not a directory")
	}
	prompt, err := projectPrompt(wd, disabled)
	if err != nil {
		return nil, err
	}
	catalog, err := skillCatalog(wd)
	if err != nil {
		return nil, err
	}
	return &Session{Version: 1, Cwd: wd, Model: model, Messages: []Message{{Role: "system", Content: prompt + catalog}}}, nil
}

func (s *Session) validate() error {
	if s.Version != 1 || s.Cwd == "" || !filepath.IsAbs(s.Cwd) || strings.TrimSpace(s.Model) == "" || len(s.Messages) == 0 || s.Messages[0].Role != "system" {
		return fmt.Errorf("invalid or unsupported session")
	}
	if s.Summary == "" && s.SummaryThrough != 0 || s.Summary != "" && (s.SummaryThrough < 2 || s.SummaryThrough >= len(s.Messages) || s.Messages[s.SummaryThrough].Role != "user") {
		return fmt.Errorf("invalid summary metadata")
	}
	pending := map[string]bool{}
	for i, m := range s.Messages {
		switch m.Role {
		case "system":
			if i != 0 {
				return fmt.Errorf("unexpected system message")
			}
		case "user", "assistant":
			if len(pending) != 0 {
				return fmt.Errorf("session has unfinished tool calls")
			}
		case "tool":
			if !pending[m.ToolCallID] {
				return fmt.Errorf("unmatched tool result")
			}
			delete(pending, m.ToolCallID)
		default:
			return fmt.Errorf("invalid message role")
		}
		if m.Role != "tool" && m.ToolCallID != "" {
			return fmt.Errorf("tool_call_id on a non-tool message")
		}
		if m.Role != "assistant" && len(m.ToolCalls) > 0 {
			return fmt.Errorf("tool calls on a non-assistant message")
		}
		for _, tc := range m.ToolCalls {
			if tc.ID == "" || tc.Type != "function" || tc.Function.Name == "" || pending[tc.ID] {
				return fmt.Errorf("invalid tool call")
			}
			pending[tc.ID] = true
		}
	}
	if len(pending) > 0 {
		return fmt.Errorf("session has unfinished tool calls")
	}
	return nil
}

func loadSession(path, cwd string) (*Session, error) {
	file, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return nil, err
	}
	if !info.Mode().IsRegular() {
		return nil, fmt.Errorf("session must be a regular file, not a symlink")
	}
	raw, err := io.ReadAll(file)
	if err != nil {
		return nil, err
	}
	var fields map[string]json.RawMessage
	if err = json.Unmarshal(raw, &fields); err != nil {
		return nil, err
	}
	summary, hasSummary := fields["summary"]
	through, hasThrough := fields["summary_through"]
	if hasSummary != hasThrough || hasSummary && (string(summary) == "null" || string(through) == "null") {
		return nil, fmt.Errorf("invalid summary metadata pair")
	}
	var s Session
	decoder := json.NewDecoder(strings.NewReader(string(raw)))
	decoder.DisallowUnknownFields()
	if err = decoder.Decode(&s); err != nil {
		return nil, err
	}
	var trailing any
	if err = decoder.Decode(&trailing); err != io.EOF {
		return nil, fmt.Errorf("session contains trailing JSON data")
	}
	if err = s.validate(); err != nil {
		return nil, err
	}
	wd, err := filepath.Abs(cwd)
	if err != nil {
		return nil, err
	}
	wd, err = filepath.EvalSymlinks(wd)
	if err != nil {
		return nil, err
	}
	if s.Cwd != wd {
		return nil, fmt.Errorf("session belongs to %s; use -C with that directory", s.Cwd)
	}
	s.path = path
	return &s, nil
}

func (s *Session) saveTo(path string, replace bool) error {
	if err := s.validate(); err != nil {
		return err
	}
	raw, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	f, err := os.CreateTemp(filepath.Dir(path), ".agent-session-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer os.Remove(tmp)
	if _, err = f.Write(raw); err == nil {
		err = f.Sync()
	}
	closeErr := f.Close()
	if err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	if replace {
		err = os.Rename(tmp, path)
	} else {
		// Publishing via link is atomic and fails if the destination exists.
		err = os.Link(tmp, path)
	}
	if err != nil {
		return err
	}
	dir, err := os.Open(filepath.Dir(path))
	if err != nil {
		return fmt.Errorf("snapshot published; directory durability uncertain: %w", err)
	}
	defer dir.Close()
	if err = dir.Sync(); err != nil {
		return fmt.Errorf("snapshot published; directory durability uncertain: %w", err)
	}
	return nil
}
func (s *Session) save() error {
	if s.path == "" {
		return nil
	}
	return s.saveTo(s.path, true)
}

func runConversation(cfg config, s *Session, prompt string, out, log io.Writer) (code int) {
	finalText := ""
	var extensions *extensionRun
	cfg.emit(Event{Type: "turn_start"})
	defer func() {
		if cfg.closeSteering != nil {
			cfg.closeSteering()
		}
		status := "completed"
		problem := ""
		if code == 130 {
			status = "cancelled"
		} else if code != 0 {
			status = "error"
			problem = "agent task failed; see diagnostics"
		}
		event := Event{Type: "turn_end", RequestID: cfg.requestID, Status: status, Text: finalText, Error: problem}
		if err := extensions.event(context.Background(), event); err != nil {
			if code != 130 {
				code = 1
				event.Status = "error"
			}
			event.Error = err.Error()
		}
		if err := extensions.close(); err != nil {
			if code != 130 {
				code = 1
				event.Status = "error"
			}
			event.Error = err.Error()
		}
		cfg.emit(event)
	}()
	if cfg.enableExtensions {
		var err error
		extensions, err = loadExtensions(s.Cwd, log)
		if err != nil {
			fmt.Fprintln(log, "extension:", err)
			return 1
		}
		if err = extensions.init(cfg.ctx); err != nil {
			fmt.Fprintln(log, "extension init:", err)
			if cfg.ctx != nil && cfg.ctx.Err() != nil {
				return 130
			}
			return 1
		}
		if err = extensions.event(cfg.ctx, Event{Type: "turn_start", RequestID: cfg.requestID}); err != nil {
			if cfg.ctx != nil && cfg.ctx.Err() != nil {
				return 130
			}
			return 1
		}
	}
	expanded, err := expandResourceInput(s.Cwd, prompt)
	if err != nil {
		fmt.Fprintln(log, "resource:", err)
		return 1
	}
	prompt = expanded
	s.Messages = append(s.Messages, Message{Role: "user", Content: prompt})
	for turn := 0; turn < cfg.maxTurns; turn++ {
		cfg.receiveSteering(s)
		if cfg.ctx != nil && cfg.ctx.Err() != nil {
			if saveErr := s.save(); saveErr != nil {
				fmt.Fprintln(log, "session save:", saveErr)
				return 1
			}
			return 130
		}
		body, err := json.Marshal(Request{Model: s.Model, Messages: compact(s.requestMessages()), Stream: cfg.stream, Tools: extensions.schemas()})
		if err != nil {
			fmt.Fprintln(log, err)
			return 1
		}
		r, err := cfg.call(body)
		if err != nil {
			fmt.Fprintln(log, "failed:", err)
			if cfg.ctx != nil && cfg.ctx.Err() != nil {
				if saveErr := s.save(); saveErr != nil {
					fmt.Fprintln(log, "session save:", saveErr)
					return 1
				}
				return 130
			}
			return 1
		}
		if len(r.Choices) == 0 {
			fmt.Fprintln(log, "no choices")
			return 1
		}
		m := r.Choices[0].Message
		m.Role = "assistant"
		s.Messages = append(s.Messages, m)
		for _, tc := range m.ToolCalls {
			event := Event{Type: "tool_start", RequestID: cfg.requestID, ToolCallID: tc.ID, Name: tc.Function.Name, Arguments: tc.Function.Args}
			cfg.emit(event)
			hookErr := extensions.event(cfg.ctx, event)
			output := ""
			if cfg.ctx != nil && cfg.ctx.Err() != nil {
				output = "cancelled before tool execution"
			} else if hookErr != nil {
				output = "extension event failed: " + hookErr.Error()
			} else if extensions != nil && extensions.tools[tc.Function.Name] != nil {
				value, err := extensions.tools[tc.Function.Name].invoke(cfg.ctx, s.Cwd, log, tc.Function.Args, "tool", tc.Function.Name)
				output = value
				if err != nil {
					fmt.Fprintln(log, err)
					output = "extension tool error: " + err.Error() + "\n" + output
				}
			} else if cfg.liveText != nil && tc.Function.Name == "bash" {
				var a toolArgs
				if err := json.Unmarshal([]byte(tc.Function.Args), &a); err != nil {
					output = "bad arguments: " + err.Error()
				} else {
					cmd := exec.Command("bash", "-c", a.Cmd)
					if cfg.ctx != nil {
						cmd = exec.CommandContext(cfg.ctx, "bash", "-c", a.Cmd)
						cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
						cmd.Cancel = func() error { return syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) }
					}
					cmd.Dir = s.Cwd
					var capture strings.Builder
					stream := io.MultiWriter(&capture, log)
					cmd.Stdout = stream
					cmd.Stderr = stream
					err := cmd.Run()
					output = capture.String()
					if err != nil {
						output = fmt.Sprintf("exit error: %v\n%s", err, output)
					}
				}
			} else {
				output = dispatch(s.Cwd, tc.Function.Name, tc.Function.Args)
			}
			event = Event{Type: "tool_end", RequestID: cfg.requestID, ToolCallID: tc.ID, Name: tc.Function.Name, Output: output}
			cfg.emit(event)
			hookContext := cfg.ctx
			if hookContext != nil && hookContext.Err() != nil {
				hookContext = context.Background()
			}
			_ = extensions.event(hookContext, event)
			fmt.Fprintf(log, "· %s -> %d bytes\n", tc.Function.Name, len(output))
			s.Messages = append(s.Messages, Message{Role: "tool", ToolCallID: tc.ID, Content: truncate(output, toolOutputLimit)})
		}
		if err = s.save(); err != nil {
			fmt.Fprintln(log, "session save:", err)
			return 1
		}
		if cfg.ctx != nil && cfg.ctx.Err() != nil {
			return 130
		}
		if extensions != nil && extensions.failure != nil {
			return 1
		}
		if len(m.ToolCalls) == 0 {
			finalText = m.Content
			if cfg.liveText != nil {
				fmt.Fprintln(out)
			} else {
				fmt.Fprintln(out, m.Content)
			}
			more := false
			if cfg.finishSteering != nil {
				more = cfg.finishSteering(s)
			} else {
				more = cfg.receiveSteering(s)
			}
			if more {
				continue
			}
			return 0
		}
	}
	fmt.Fprintln(log, "turn limit; conversation retained")
	return 1
}

func sessionCLI(cfg config, cwd, prompt, path string, resume, disabled, modelSet bool) int {
	if path != "" {
		abs, err := filepath.Abs(path)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		parent, err := filepath.EvalSymlinks(filepath.Dir(abs))
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		path = filepath.Join(parent, filepath.Base(abs))
		lock, err := os.OpenFile(path+".lock", os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		defer lock.Close()
		info, err := lock.Stat()
		if err != nil || !info.Mode().IsRegular() {
			fmt.Fprintln(os.Stderr, "session lock must be a regular file")
			return 1
		}
		if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
			fmt.Fprintln(os.Stderr, "session is in use")
			return 1
		}
		defer syscall.Flock(int(lock.Fd()), syscall.LOCK_UN)
	}
	var s *Session
	var err error
	if resume {
		s, err = loadSession(path, cwd)
	} else {
		if path != "" {
			if _, e := os.Lstat(path); !os.IsNotExist(e) {
				fmt.Fprintln(os.Stderr, "session already exists; use --resume")
				return 1
			}
		}
		s, err = newSession(cwd, cfg.model, disabled)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "session:", err)
		return 1
	}
	s.path = path
	if modelSet {
		s.Model = cfg.model
	}
	if disabled && resume {
		s.Messages[0].Content = systemPrompt
	}
	if path != "" {
		if err = s.saveTo(path, resume); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
	}
	if cfg.themeName != "" {
		cfg.theme, err = loadTheme(s.Cwd, cfg.themeName)
		if err != nil {
			fmt.Fprintln(os.Stderr, "theme:", err)
			return 1
		}
	}
	if cfg.rpcMode {
		return rpcSession(cfg, s)
	}
	if cfg.jsonMode {
		cfg.events = &eventEmitter{writer: os.Stdout}
		cfg.requestID = "cli"
		cfg.stream = true
		cfg.liveText = eventText{cfg: cfg}
		return runConversation(cfg, s, prompt, io.Discard, os.Stderr)
	}
	if prompt != "" {
		return runConversation(cfg, s, prompt, themedWriter{os.Stdout, cfg.theme, "text"}, themedWriter{os.Stderr, cfg.theme, "toolTitle"})
	}
	return interactiveSession(cfg, s)
}

func lockSession(path string) (*os.File, error) {
	lock, err := os.OpenFile(path+".lock", os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return nil, err
	}
	info, err := lock.Stat()
	if err != nil || !info.Mode().IsRegular() {
		lock.Close()
		return nil, fmt.Errorf("session lock must be regular")
	}
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		lock.Close()
		return nil, fmt.Errorf("session is in use")
	}
	return lock, nil
}
