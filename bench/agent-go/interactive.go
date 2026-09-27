package agent

import (
	"bufio"
	"context"
	"fmt"
	"os"
	"os/signal"
	"strings"
)

type inputEvent struct {
	line string
	err  error
	eof  bool
}

func interactiveSession(cfg config, s *Session) int {
	input := make(chan inputEvent, 16)
	go func() {
		scan := bufio.NewScanner(os.Stdin)
		scan.Buffer(make([]byte, 4096), 1024*1024)
		for scan.Scan() {
			line := scan.Text()
			for strings.HasSuffix(line, "\\") {
				line = strings.TrimSuffix(line, "\\") + "\n"
				if !scan.Scan() {
					break
				}
				line += scan.Text()
			}
			input <- inputEvent{line: line}
		}
		input <- inputEvent{eof: true, err: scan.Err()}
	}()
	interrupts := make(chan os.Signal, 1)
	signal.Notify(interrupts, os.Interrupt)
	defer signal.Stop(interrupts)
	var queue []string
	var done chan int
	var cancel context.CancelFunc
	var steering chan string
	code := 0
	eof := false
	cfg.stream = true
	cfg.liveText = themedWriter{os.Stdout, cfg.theme, "text"}
	fmt.Fprintln(os.Stderr, "Commands: /quit, /model NAME, /export FILE, /history, /branch N FILE, /skills, /skill:NAME, /template NAME, /compact, /steer TEXT, /followup TEXT, /cancel, /theme NAME. End a line with \\ for multiline input.")
	fmt.Fprint(os.Stderr, cfg.theme.paint("accent", "agent-go> "))
	start := func(line string) {
		job := cfg
		job.liveText = themedWriter{os.Stdout, cfg.theme, "text"}
		job.ctx, cancel = context.WithCancel(context.Background())
		steering = make(chan string, 1024)
		job.steering = steering
		result := make(chan int, 1)
		done = result
		go func() {
			if line == "/compact" {
				err := compactConversation(job, s)
				if err != nil {
					fmt.Fprintln(os.Stderr, "compact:", err)
					if job.ctx.Err() != nil {
						result <- 130
					} else {
						result <- 1
					}
				} else {
					fmt.Fprintln(os.Stderr, "Summary saved; original history and two recent turns retained.")
					result <- 0
				}
				return
			}
			result <- runConversation(job, s, line, themedWriter{os.Stdout, job.theme, "text"}, themedWriter{os.Stderr, job.theme, "toolTitle"})
		}()
	}
	for {
		if done == nil && len(queue) > 0 {
			line := strings.TrimSpace(queue[0])
			queue = queue[1:]
			if line == "" {
				continue
			}
			if line == "/quit" || line == "/exit" {
				return code
			}
			if line == "/cancel" {
				fmt.Fprintln(os.Stderr, "No active task.")
				continue
			}
			if strings.HasPrefix(line, "/steer ") {
				line = strings.TrimSpace(strings.TrimPrefix(line, "/steer "))
			}
			if strings.HasPrefix(line, "/followup ") {
				line = strings.TrimSpace(strings.TrimPrefix(line, "/followup "))
			}
			if strings.HasPrefix(line, "/theme ") {
				name := strings.TrimSpace(strings.TrimPrefix(line, "/theme "))
				theme, err := loadTheme(s.Cwd, name)
				if err != nil {
					fmt.Fprintln(os.Stderr, cfg.theme.paint("error", "theme: "+err.Error()))
					code = 1
				} else {
					cfg.theme = theme
					fmt.Fprintln(os.Stderr, cfg.theme.paint("accent", "Theme: "+name))
					fmt.Fprint(os.Stderr, cfg.theme.paint("accent", "agent-go> "))
				}
				continue
			}
			if strings.HasPrefix(line, "/model ") {
				model := strings.TrimSpace(strings.TrimPrefix(line, "/model "))
				if model == "" {
					fmt.Fprintln(os.Stderr, "model name required")
					continue
				}
				s.Model = model
				if err := s.save(); err != nil {
					fmt.Fprintln(os.Stderr, err)
					return 1
				}
				continue
			}
			if strings.HasPrefix(line, "/export ") {
				dst := strings.TrimSpace(strings.TrimPrefix(line, "/export "))
				if err := s.saveTo(dst, false); err != nil {
					fmt.Fprintln(os.Stderr, "export:", err)
					code = 1
				}
				continue
			}
			if line == "/history" {
				for i, m := range s.Messages {
					fmt.Fprintf(os.Stderr, "%d %s %s\n", i, m.Role, truncate(strings.ReplaceAll(m.Content, "\n", " "), 100))
				}
				continue
			}
			if line == "/branch" || strings.HasPrefix(line, "/branch ") {
				if err := branchSession(s, line); err != nil {
					fmt.Fprintln(os.Stderr, "branch:", err)
					code = 1
				} else {
					fmt.Fprintln(os.Stderr, "Branch saved; active session unchanged. Resume it with --resume.")
				}
				continue
			}
			if line == "/skills" {
				skills, err := projectSkills(s.Cwd)
				if err != nil {
					fmt.Fprintln(os.Stderr, err)
					code = 1
				} else {
					for _, skill := range skills {
						fmt.Fprintf(os.Stderr, "%s: %s\n", skill.Name, skill.Description)
					}
				}
				continue
			}
			if strings.HasPrefix(line, "/") && line != "/compact" && line != "/template" && !strings.HasPrefix(line, "/template ") && !strings.HasPrefix(line, "/skill:") {
				fmt.Fprintln(os.Stderr, "unknown command")
				code = 1
				continue
			}
			start(line)
			continue
		}
		if done == nil && eof {
			return code
		}
		select {
		case event := <-input:
			if event.eof {
				eof = true
				input = nil
				if event.err != nil {
					fmt.Fprintln(os.Stderr, event.err)
					code = 1
				}
				continue
			}
			if event.line == "/cancel" && done != nil {
				cancel()
				fmt.Fprintln(os.Stderr, "[cancellation requested]")
				continue
			}
			if strings.HasPrefix(event.line, "/steer ") && done != nil {
				text := strings.TrimSpace(strings.TrimPrefix(event.line, "/steer "))
				if text != "" {
					select {
					case steering <- text:
						fmt.Fprintln(os.Stderr, "[steering queued]")
					default:
						fmt.Fprintln(os.Stderr, "steering queue full")
					}
				}
				continue
			}
			if strings.HasPrefix(event.line, "/followup ") {
				event.line = strings.TrimSpace(strings.TrimPrefix(event.line, "/followup "))
			}
			queue = append(queue, event.line)
		case result := <-done:
			cancel()
			done = nil
			cancel = nil
			var remaining []string
		drain:
			for {
				select {
				case text := <-steering:
					remaining = append(remaining, text)
				default:
					break drain
				}
			}
			queue = append(remaining, queue...)
			steering = nil
			if result == 130 {
				fmt.Fprintln(os.Stderr, "[task cancelled; session retained]")
				code = 0
			} else {
				code = result
			}
			fmt.Fprint(os.Stderr, cfg.theme.paint("accent", "agent-go> "))
		case <-interrupts:
			if done != nil {
				cancel()
				fmt.Fprintln(os.Stderr, "[cancellation requested]")
			} else {
				fmt.Fprint(os.Stderr, "\nagent-go> ")
			}
		}
	}
}

func (cfg config) receiveSteering(s *Session) bool {
	found := false
	for {
		select {
		case text := <-cfg.steering:
			s.Messages = append(s.Messages, Message{Role: "user", Content: "Steering: " + text})
			found = true
		default:
			return found
		}
	}
}
