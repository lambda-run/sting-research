package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"time"
	"unicode/utf8"
)

type executableExtension struct {
	Version   int            `json:"version"`
	Name      string         `json:"name"`
	Command   []string       `json:"command"`
	Tools     []FunctionSpec `json:"tools"`
	Events    []string       `json:"events"`
	root      *os.Root
	directory string
	program   string
}
type extensionRun struct {
	extensions  []*executableExtension
	initialized []*executableExtension
	tools       map[string]*executableExtension
	cwd         string
	log         io.Writer
	failure     error
}

func toolNameOK(name string) bool {
	if len(name) == 0 || len(name) > 64 {
		return false
	}
	for _, c := range name {
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c == '_' || c == '-') {
			return false
		}
	}
	return true
}
func decodeExtension(raw, name string) (*executableExtension, error) {
	var extension executableExtension
	dec := json.NewDecoder(strings.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&extension); err != nil {
		return nil, err
	}
	var extra any
	if dec.Decode(&extra) != io.EOF {
		return nil, fmt.Errorf("trailing extension data")
	}
	if extension.Version != 1 || extension.Name != name || !resourceName(name) || len(extension.Command) == 0 || len(extension.Command) > 32 || len(extension.Tools) > 32 {
		return nil, fmt.Errorf("invalid extension identity/command/tool count")
	}
	for _, arg := range extension.Command {
		if arg == "" || strings.ContainsRune(arg, 0) || len(arg) > 4096 {
			return nil, fmt.Errorf("invalid extension command argument")
		}
	}
	clean := filepath.Clean(extension.Command[0])
	if filepath.IsAbs(clean) || clean == ".." || strings.HasPrefix(clean, ".."+string(filepath.Separator)) {
		return nil, fmt.Errorf("extension program must be a relative path")
	}
	seen := map[string]bool{}
	for _, tool := range extension.Tools {
		schema, ok := tool.Parameters.(map[string]any)
		if !toolNameOK(tool.Name) || tool.Description == "" || !ok || schema["type"] != "object" || seen[tool.Name] {
			return nil, fmt.Errorf("invalid or duplicate extension tool")
		}
		if err := validateToolSchema(schema, 0); err != nil {
			return nil, err
		}
		seen[tool.Name] = true
		if properties, found := schema["properties"]; found {
			if _, ok := properties.(map[string]any); !ok {
				return nil, fmt.Errorf("invalid tool properties")
			}
		}
		if required, found := schema["required"]; found {
			items, ok := required.([]any)
			if !ok {
				return nil, fmt.Errorf("invalid required properties")
			}
			for _, item := range items {
				if _, ok := item.(string); !ok {
					return nil, fmt.Errorf("invalid required property")
				}
			}
		}
	}
	seen = map[string]bool{}
	for _, event := range extension.Events {
		if !(event == "turn_start" || event == "tool_start" || event == "tool_end" || event == "turn_end") || seen[event] {
			return nil, fmt.Errorf("invalid or duplicate extension event")
		}
		seen[event] = true
	}
	return &extension, nil
}
func loadExtensions(cwd string, log io.Writer) (result *extensionRun, resultErr error) {
	locations, err := resourceLocations(cwd, "extensions")
	if err != nil {
		return nil, err
	}
	run := &extensionRun{tools: map[string]*executableExtension{}, cwd: cwd, log: log}
	defer func() {
		if resultErr != nil {
			for _, extension := range run.extensions {
				if extension.root != nil {
					extension.root.Close()
				}
			}
		}
	}()
	seenFiles := map[string]bool{}
	seenTools := map[string]bool{}
	for _, tool := range tools {
		seenTools[tool.Function.Name] = true
	}
	for _, location := range locations {
		entries, err := os.ReadDir(location)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return nil, err
		}
		for _, entry := range entries {
			if !strings.HasSuffix(entry.Name(), ".json") {
				continue
			}
			name := strings.TrimSuffix(entry.Name(), ".json")
			if seenFiles[name] {
				return nil, fmt.Errorf("duplicate extension name %s", name)
			}
			if !resourceName(name) {
				return nil, fmt.Errorf("invalid extension manifest name")
			}
			raw, _, err := readResourceAt(location, entry.Name())
			if err != nil {
				return nil, err
			}
			extension, err := decodeExtension(raw, name)
			if err != nil {
				return nil, fmt.Errorf("extension %s: %w", name, err)
			}
			program, err := resourcePath(location, extension.Command[0])
			if err != nil {
				return nil, err
			}
			info, err := os.Stat(program)
			if err != nil || !info.Mode().IsRegular() || info.Mode()&0111 == 0 || info.Size() > 1024*1024 {
				return nil, fmt.Errorf("extension executable must be regular and executable")
			}
			extension.directory = location
			extension.program = program
			for _, tool := range extension.Tools {
				if seenTools[tool.Name] {
					return nil, fmt.Errorf("duplicate/built-in tool name %s", tool.Name)
				}
				seenTools[tool.Name] = true
				run.tools[tool.Name] = extension
			}
			extension.root, err = os.OpenRoot(location)
			if err != nil {
				return nil, err
			}
			seenFiles[name] = true
			run.extensions = append(run.extensions, extension)
			if len(run.extensions) > 32 || len(run.tools) > 32 {
				return nil, fmt.Errorf("extension/tool limit exceeded")
			}
		}
	}
	return run, nil
}

type cappedExtensionOutput struct {
	buffer   bytes.Buffer
	cancel   context.CancelFunc
	overflow bool
	total    *atomic.Int64
}

func (w *cappedExtensionOutput) Len() int       { return w.buffer.Len() }
func (w *cappedExtensionOutput) Bytes() []byte  { return w.buffer.Bytes() }
func (w *cappedExtensionOutput) String() string { return w.buffer.String() }
func (w *cappedExtensionOutput) Write(raw []byte) (int, error) {
	if w.total.Add(int64(len(raw))) > 1024*1024 {
		w.overflow = true
		w.cancel()
		return 0, fmt.Errorf("extension output exceeds 1 MiB")
	}
	return w.buffer.Write(raw)
}
func (extension *executableExtension) invoke(parent context.Context, cwd string, log io.Writer, payload string, args ...string) (string, error) {
	if parent == nil {
		parent = context.Background()
	}
	ctx, cancel := context.WithTimeout(parent, 30*time.Second)
	defer cancel()
	argv := append(append([]string{}, extension.Command[1:]...), args...)
	programFile, err := extension.root.OpenFile(extension.Command[0], os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return "", err
	}
	defer programFile.Close()
	info, err := programFile.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Mode()&0111 == 0 || info.Size() > 1024*1024 {
		return "", fmt.Errorf("extension executable is invalid")
	}
	command := exec.CommandContext(ctx, "/proc/self/fd/3", argv...)
	command.ExtraFiles = []*os.File{programFile}
	command.Dir = cwd
	command.Env = append(os.Environ(), "AGENT_EXTENSION_DIR="+extension.directory)
	command.Stdin = strings.NewReader(payload)
	command.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	command.Cancel = func() error { return syscall.Kill(-command.Process.Pid, syscall.SIGKILL) }
	command.WaitDelay = time.Second
	total := new(atomic.Int64)
	stdout := &cappedExtensionOutput{cancel: cancel, total: total}
	stderr := &cappedExtensionOutput{cancel: cancel, total: total}
	command.Stdout = stdout
	command.Stderr = stderr
	err = command.Run()
	if command.Process != nil {
		_ = syscall.Kill(-command.Process.Pid, syscall.SIGKILL)
	}
	if stderr.Len() > 0 {
		fmt.Fprintf(log, "extension %s: %s", extension.Name, stderr.String())
	}
	if !utf8.Valid(stdout.Bytes()) || !utf8.Valid(stderr.Bytes()) {
		return "", fmt.Errorf("extension output must be UTF-8")
	}
	if stdout.overflow || stderr.overflow {
		return stdout.String(), fmt.Errorf("extension %s output exceeded 1 MiB", extension.Name)
	}
	if ctx.Err() != nil {
		return stdout.String(), fmt.Errorf("extension %s: %w", extension.Name, ctx.Err())
	}
	if err != nil {
		return stdout.String(), fmt.Errorf("extension %s %v: %w", extension.Name, args, err)
	}
	return stdout.String(), nil
}
func (run *extensionRun) init(ctx context.Context) error {
	for _, extension := range run.extensions {
		output, err := extension.invoke(ctx, run.cwd, run.log, "{}", "init")
		if output != "" {
			fmt.Fprint(run.log, output)
		}
		if err != nil {
			return err
		}
		run.initialized = append(run.initialized, extension)
	}
	return nil
}
func (run *extensionRun) event(ctx context.Context, event Event) error {
	if run == nil {
		return nil
	}
	raw, _ := json.Marshal(event)
	for _, extension := range run.initialized {
		for _, subscribed := range extension.Events {
			if subscribed != event.Type {
				continue
			}
			output, err := extension.invoke(ctx, run.cwd, run.log, string(raw), "event", event.Type)
			if output != "" {
				fmt.Fprint(run.log, output)
			}
			if err != nil {
				fmt.Fprintln(run.log, err)
				if run.failure == nil && (ctx == nil || ctx.Err() == nil) {
					run.failure = err
				}
			}
		}
	}
	return run.failure
}
func (run *extensionRun) close() error {
	if run == nil {
		return nil
	}
	defer func() {
		for _, extension := range run.extensions {
			if extension.root != nil {
				extension.root.Close()
			}
		}
	}()
	for i := len(run.initialized) - 1; i >= 0; i-- {
		extension := run.initialized[i]
		output, err := extension.invoke(context.Background(), run.cwd, run.log, "{}", "shutdown")
		if output != "" {
			fmt.Fprint(run.log, output)
		}
		if err != nil {
			fmt.Fprintln(run.log, err)
			if run.failure == nil {
				run.failure = err
			}
		}
	}
	return run.failure
}
func (run *extensionRun) schemas() []Tool {
	result := append([]Tool{}, tools...)
	if run != nil {
		for _, extension := range run.extensions {
			for _, tool := range extension.Tools {
				result = append(result, Tool{Type: "function", Function: tool})
			}
		}
	}
	return result
}

func validateToolSchema(schema map[string]any, depth int) error {
	if depth > 16 {
		return fmt.Errorf("tool schema nesting exceeds16")
	}
	if kind, ok := schema["type"]; ok {
		valid := func(value any) bool {
			s, ok := value.(string)
			return ok && (s == "object" || s == "array" || s == "string" || s == "number" || s == "integer" || s == "boolean" || s == "null")
		}
		switch v := kind.(type) {
		case string:
			if !valid(v) {
				return fmt.Errorf("invalid schema type")
			}
		case []any:
			if len(v) == 0 {
				return fmt.Errorf("empty schema types")
			}
			for _, t := range v {
				if !valid(t) {
					return fmt.Errorf("invalid schema type")
				}
			}
		default:
			return fmt.Errorf("schema type must be string or array")
		}
	}
	if value, ok := schema["properties"]; ok {
		properties, ok := value.(map[string]any)
		if !ok {
			return fmt.Errorf("schema properties must be object")
		}
		for _, value := range properties {
			child, ok := value.(map[string]any)
			if !ok {
				return fmt.Errorf("property schema must be object")
			}
			if err := validateToolSchema(child, depth+1); err != nil {
				return err
			}
		}
	}
	if value, ok := schema["required"]; ok {
		values, ok := value.([]any)
		if !ok {
			return fmt.Errorf("required must be array")
		}
		seen := map[string]bool{}
		for _, v := range values {
			name, ok := v.(string)
			if !ok || name == "" || seen[name] {
				return fmt.Errorf("invalid required property")
			}
			seen[name] = true
		}
	}
	for _, key := range []string{"items", "additionalProperties", "not"} {
		if value, ok := schema[key]; ok {
			if _, ok := value.(bool); ok {
				continue
			}
			child, ok := value.(map[string]any)
			if !ok {
				return fmt.Errorf("%s must be schema object or boolean", key)
			}
			if err := validateToolSchema(child, depth+1); err != nil {
				return err
			}
		}
	}
	for _, key := range []string{"anyOf", "oneOf", "allOf"} {
		if value, ok := schema[key]; ok {
			items, ok := value.([]any)
			if !ok || len(items) == 0 {
				return fmt.Errorf("%s must be nonempty array", key)
			}
			for _, value := range items {
				child, ok := value.(map[string]any)
				if !ok {
					return fmt.Errorf("invalid composed schema")
				}
				if err := validateToolSchema(child, depth+1); err != nil {
					return err
				}
			}
		}
	}
	return nil
}
