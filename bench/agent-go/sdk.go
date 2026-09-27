package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"sync"
	"time"
)

// Event is one public lifecycle event. Arguments and Output contain tool data,
// not HTTP credentials or private model reasoning. Callbacks run synchronously.
type Event struct {
	Type       string `json:"type"`
	Seq        uint64 `json:"seq"`
	RequestID  string `json:"request_id,omitempty"`
	Text       string `json:"text"`
	ToolCallID string `json:"tool_call_id,omitempty"`
	Name       string `json:"name,omitempty"`
	Arguments  string `json:"arguments,omitempty"`
	Output     string `json:"output"`
	Status     string `json:"status,omitempty"`
	Error      string `json:"error,omitempty"`
	ID         string `json:"id,omitempty"`
	OK         *bool  `json:"ok,omitempty"`
	State      *State `json:"state,omitempty"`
}

type State struct {
	Busy   bool   `json:"busy"`
	Queued int    `json:"queued"`
	Model  string `json:"model"`
}
type eventEmitter struct {
	mu      sync.Mutex
	seq     uint64
	handler func(Event)
	writer  io.Writer
}

func (e *eventEmitter) emit(event Event) {
	if e == nil {
		return
	}
	e.mu.Lock()
	defer e.mu.Unlock()
	e.seq++
	event.Seq = e.seq
	if e.writer != nil {
		raw, err := json.Marshal(event)
		if err == nil {
			_, _ = fmt.Fprintln(e.writer, string(raw))
		}
	}
	if e.handler != nil {
		e.handler(event)
	}
}
func (cfg config) emit(event Event) { event.RequestID = cfg.requestID; cfg.events.emit(event) }

type eventText struct{ cfg config }

func (w eventText) Write(p []byte) (int, error) {
	w.cfg.emit(Event{Type: "text_delta", Text: string(p)})
	return len(p), nil
}

// Options configures an in-process native agent. Callbacks must not call Submit
// or Close recursively; Cancel and Steer are safe from a callback or other thread.
type Options struct {
	Cwd, Model, Endpoint, APIKey, SessionPath string
	EnableExtensions                          bool
	Resume, NoContextFiles                    bool
	OnEvent                                   func(Event)
}
type Result struct {
	Status   string
	Text     string
	ExitCode int
}

// Client owns a native conversation and permits one active submission at a time.
type Client struct {
	mu                sync.Mutex
	state             *Session
	cfg               config
	cancel            context.CancelFunc
	steering          chan string
	busy, closed      bool
	acceptingSteering bool
	jobs              sync.WaitGroup
	lockFile          *os.File
	serial            uint64
}

func New(options Options) (*Client, error) {
	cwd := options.Cwd
	if cwd == "" {
		cwd = "."
	}
	model := options.Model
	if model == "" {
		model = os.Getenv("MODEL")
	}
	if model == "" {
		model = "stealth/ox-alpha"
	}
	endpoint := options.Endpoint
	if endpoint == "" {
		endpoint = os.Getenv("OPENROUTER_URL")
	}
	if endpoint == "" {
		endpoint = defaultEndpoint
	}
	key := options.APIKey
	if key == "" {
		key = os.Getenv("OPENROUTER_API_KEY")
	}
	if key == "" {
		return nil, fmt.Errorf("API key required")
	}
	var lock *os.File
	path := options.SessionPath
	if options.Resume && path == "" {
		return nil, fmt.Errorf("resume requires a session path")
	}
	if path != "" {
		abs, err := filepath.Abs(path)
		if err != nil {
			return nil, err
		}
		parent, err := filepath.EvalSymlinks(filepath.Dir(abs))
		if err != nil {
			return nil, err
		}
		path = filepath.Join(parent, filepath.Base(abs))
		lock, err = lockSession(path)
		if err != nil {
			return nil, err
		}
	}
	fail := func(err error) (*Client, error) {
		if lock != nil {
			lock.Close()
		}
		return nil, err
	}
	var s *Session
	var err error
	if options.Resume {
		s, err = loadSession(path, cwd)
	} else {
		s, err = newSession(cwd, model, options.NoContextFiles)
	}
	if err != nil {
		return fail(err)
	}
	if options.Model != "" {
		s.Model = options.Model
	}
	if options.Resume && options.NoContextFiles {
		s.Messages[0].Content = systemPrompt
	}
	s.path = path
	if path != "" {
		if err = s.saveTo(path, options.Resume); err != nil {
			return fail(err)
		}
	}
	transport := new(http.Transport)
	if defaults, ok := http.DefaultTransport.(*http.Transport); ok {
		transport = defaults.Clone()
	}
	cfg := config{enableExtensions: options.EnableExtensions, client: &http.Client{Timeout: 180 * time.Second, Transport: transport}, endpoint: endpoint, key: key, model: s.Model, stream: true, maxTurns: 20, retries: 8, sseIdle: sseIdle, events: &eventEmitter{handler: options.OnEvent}}
	return &Client{state: s, cfg: cfg, lockFile: lock}, nil
}
func (c *Client) Submit(ctx context.Context, prompt string) (Result, error) {
	return c.submit(ctx, "", prompt)
}
func (c *Client) submit(ctx context.Context, id, prompt string) (Result, error) {
	run, err := c.prepare(ctx, id, prompt)
	if err != nil {
		return Result{}, err
	}
	return run()
}

// prepare publishes control state synchronously before a caller launches the
// worker. The returned closure must run exactly once to settle its reservation.
func (c *Client) prepare(ctx context.Context, id, prompt string) (func() (Result, error), error) {
	c.mu.Lock()
	if c.closed || c.busy {
		c.mu.Unlock()
		return nil, fmt.Errorf("session closed or busy")
	}
	if ctx == nil {
		ctx = context.Background()
	}
	job := c.cfg
	job.ctx, c.cancel = context.WithCancel(ctx)
	c.steering = make(chan string, 1024)
	job.steering = c.steering
	c.serial++
	if id == "" {
		id = fmt.Sprintf("sdk-%d", c.serial)
	}
	job.requestID = id
	job.finishSteering = func(s *Session) bool {
		c.mu.Lock()
		defer c.mu.Unlock()
		more := job.receiveSteering(s)
		if !more {
			c.acceptingSteering = false
		}
		return more
	}
	job.closeSteering = func() {
		c.mu.Lock()
		c.acceptingSteering = false
		c.mu.Unlock()
	}
	job.stream = true
	job.liveText = eventText{cfg: job}
	c.busy = true
	c.acceptingSteering = true
	c.jobs.Add(1)
	c.mu.Unlock()
	return func() (Result, error) {
		defer func() {
			c.mu.Lock()
			c.cancel()
			c.cancel = nil
			c.steering = nil
			c.busy = false
			c.mu.Unlock()
			c.jobs.Done()
		}()
		code := runConversation(job, c.state, prompt, io.Discard, os.Stderr)
		result := Result{Status: "completed", ExitCode: code}
		if code == 130 {
			result.Status = "cancelled"
		} else if code != 0 {
			result.Status = "error"
		}
		if code == 0 && len(c.state.Messages) > 0 {
			result.Text = c.state.Messages[len(c.state.Messages)-1].Content
		}
		if code != 0 {
			return result, fmt.Errorf("agent task %s", result.Status)
		}
		return result, nil
	}, nil
}
func (c *Client) Cancel() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.cancel == nil {
		return false
	}
	c.cancel()
	return true
}
func (c *Client) Steer(text string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	if !c.busy || !c.acceptingSteering {
		return fmt.Errorf("no active task accepting steering")
	}
	select {
	case c.steering <- text:
		return nil
	default:
		return fmt.Errorf("steering queue full")
	}
}
func (c *Client) State() State {
	c.mu.Lock()
	defer c.mu.Unlock()
	return State{Busy: c.busy, Model: c.state.Model}
}
func (c *Client) Close() error {
	c.mu.Lock()
	c.closed = true
	if c.cancel != nil {
		c.cancel()
	}
	c.mu.Unlock()
	c.jobs.Wait()
	if c.cfg.client != nil {
		c.cfg.client.CloseIdleConnections()
	}
	if c.lockFile != nil {
		_ = c.lockFile.Close()
	}
	return nil
}
