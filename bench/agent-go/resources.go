package agent

import (
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"unicode"
	"unicode/utf8"
)

type projectSkill struct {
	Name, Description, Body, Directory string
	Manual                             bool
}

func resourceName(name string) bool {
	if len(name) == 0 || len(name) > 64 || name[0] == '-' || name[len(name)-1] == '-' {
		return false
	}
	for _, c := range name {
		if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
			return false
		}
	}
	return true
}

func resourcePath(cwd, relative string) (string, error) {
	path, err := filepath.EvalSymlinks(filepath.Join(cwd, relative))
	if err != nil {
		return "", err
	}
	rel, err := filepath.Rel(cwd, path)
	if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return "", fmt.Errorf("resource escapes project: %s", relative)
	}
	return path, nil
}
func readResourceAt(cwd, relative string) (string, string, error) {
	root, err := os.OpenRoot(cwd)
	if err != nil {
		return "", "", err
	}
	defer root.Close()
	file, err := root.OpenFile(relative, os.O_RDONLY|syscall.O_NONBLOCK, 0)
	if err != nil {
		return "", "", err
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil {
		return "", "", err
	}
	if !info.Mode().IsRegular() || info.Size() > 1024*1024 {
		return "", "", fmt.Errorf("resource must be a regular file of at most 1 MiB")
	}
	raw, err := io.ReadAll(io.LimitReader(file, 1024*1024+1))
	if err != nil {
		return "", "", err
	}
	if len(raw) > 1024*1024 || !utf8.Valid(raw) {
		return "", "", fmt.Errorf("resource must be UTF-8 and at most 1 MiB")
	}
	path, err := resourcePath(cwd, relative)
	if err != nil {
		return "", "", err
	}
	return string(raw), path, nil
}

// A deliberately small scalar-frontmatter parser, not a general YAML engine.
func frontmatter(raw string, required bool) (map[string]string, string, error) {
	lines := strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n")
	fields := map[string]string{}
	if len(lines) == 0 || strings.TrimSpace(lines[0]) != "---" {
		if required {
			return nil, "", fmt.Errorf("SKILL.md requires frontmatter")
		}
		return fields, raw, nil
	}
	for i := 1; i < len(lines); i++ {
		if strings.TrimSpace(lines[i]) == "---" {
			return fields, strings.Join(lines[i+1:], "\n"), nil
		}
		line := strings.TrimSpace(lines[i])
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, ":")
		if !ok {
			return nil, "", fmt.Errorf("invalid resource frontmatter")
		}
		v = strings.TrimSpace(v)
		if len(v) >= 2 && (v[0] == '\'' && v[len(v)-1] == '\'' || v[0] == '"' && v[len(v)-1] == '"') {
			v = v[1 : len(v)-1]
		}
		fields[strings.TrimSpace(k)] = v
	}
	return nil, "", fmt.Errorf("unterminated resource frontmatter")
}
func loadSkill(cwd, name string) (projectSkill, error) {
	if !resourceName(name) {
		return projectSkill{}, fmt.Errorf("invalid skill name")
	}
	raw, path, err := readResource(cwd, filepath.Join(".pi", "skills", name, "SKILL.md"))
	if err != nil {
		return projectSkill{}, fmt.Errorf("skill %s: %w", name, err)
	}
	fields, body, err := frontmatter(raw, true)
	if err != nil {
		return projectSkill{}, err
	}
	if fields["name"] != name || strings.TrimSpace(fields["description"]) == "" || len(fields["description"]) > 1024 {
		return projectSkill{}, fmt.Errorf("skill name must match directory and description is required (max 1024 bytes)")
	}
	return projectSkill{Name: name, Description: fields["description"], Body: body, Directory: filepath.Dir(path), Manual: fields["disable-model-invocation"] == "true"}, nil
}
func projectSkills(cwd string) ([]projectSkill, error) {
	locations, err := resourceLocations(cwd, "skills")
	if err != nil {
		return nil, err
	}
	var result []projectSkill
	seen := map[string]bool{}
	for _, location := range locations {
		entries, err := os.ReadDir(location)
		if os.IsNotExist(err) {
			continue
		}
		if err != nil {
			return nil, err
		}
		for _, entry := range entries {
			if !resourceName(entry.Name()) || seen[entry.Name()] {
				continue
			}
			if !entry.IsDir() && entry.Type()&os.ModeSymlink == 0 {
				continue
			}
			skill, err := loadSkill(cwd, entry.Name())
			if err != nil {
				return nil, err
			}
			result = append(result, skill)
			seen[entry.Name()] = true
		}
	}
	return result, nil
}
func readResource(cwd, relative string) (string, string, error) {
	raw, path, err := readResourceAt(cwd, relative)
	if !os.IsNotExist(err) || !strings.HasPrefix(relative, ".pi/") {
		return raw, path, err
	}
	roots, rootErr := packageRoots(cwd)
	if rootErr != nil {
		return "", "", rootErr
	}
	for _, root := range roots {
		raw, path, foundErr := readResourceAt(root, strings.TrimPrefix(relative, ".pi/"))
		if !os.IsNotExist(foundErr) {
			return raw, path, foundErr
		}
	}
	return "", "", err
}
func skillCatalog(cwd string) (string, error) {
	skills, err := projectSkills(cwd)
	if err != nil {
		return "", err
	}
	var b strings.Builder
	for _, skill := range skills {
		if !skill.Manual {
			fmt.Fprintf(&b, "\n- %s: %s (load with /skill:%s) ", skill.Name, skill.Description, skill.Name)
		}
	}
	if b.Len() == 0 {
		return "", nil
	}
	return "\n\nAvailable project skills (.pi/skills; metadata only):" + b.String(), nil
}

func splitArguments(input string) ([]string, error) {
	var args []string
	var b strings.Builder
	var quote rune
	escaped, active := false, false
	for _, c := range input {
		if escaped {
			b.WriteRune(c)
			escaped = false
			active = true
			continue
		}
		if c == '\\' && quote != '\'' {
			escaped = true
			active = true
			continue
		}
		if quote != 0 {
			if c == quote {
				quote = 0
			} else {
				b.WriteRune(c)
			}
			active = true
			continue
		}
		if c == '\'' || c == '"' {
			quote = c
			active = true
			continue
		}
		if unicode.IsSpace(c) {
			if active {
				args = append(args, b.String())
				b.Reset()
				active = false
			}
			continue
		}
		b.WriteRune(c)
		active = true
	}
	if escaped || quote != 0 {
		return nil, fmt.Errorf("unfinished argument quote or escape")
	}
	if active {
		args = append(args, b.String())
	}
	return args, nil
}
func expandTemplate(body string, args []string) string {
	var b strings.Builder
	for i := 0; i < len(body); {
		if strings.HasPrefix(body[i:], "$ARGUMENTS") {
			b.WriteString(strings.Join(args, " "))
			i += 10
			continue
		}
		if strings.HasPrefix(body[i:], "$@") {
			b.WriteString(strings.Join(args, " "))
			i += 2
			continue
		}
		if body[i] == '$' && i+1 < len(body) && body[i+1] >= '1' && body[i+1] <= '9' {
			n := int(body[i+1] - '1')
			if n < len(args) {
				b.WriteString(args[n])
			}
			i += 2
			continue
		}
		b.WriteByte(body[i])
		i++
	}
	return b.String()
}
func expandResourceInput(cwd, prompt string) (string, error) {
	if strings.HasPrefix(prompt, "/skill:") {
		name, request, _ := strings.Cut(strings.TrimPrefix(prompt, "/skill:"), " ")
		skill, err := loadSkill(cwd, name)
		if err != nil {
			return "", err
		}
		return fmt.Sprintf("Skill %s (resolve supporting files relative to %s):\n%s\n\nUser request:\n%s", skill.Name, skill.Directory, skill.Body, request), nil
	}
	if prompt == "/template" || strings.HasPrefix(prompt, "/template ") {
		args, err := splitArguments(strings.TrimPrefix(prompt, "/template"))
		if err != nil {
			return "", err
		}
		if len(args) == 0 || !resourceName(args[0]) {
			return "", fmt.Errorf("usage: /template NAME [ARGS]")
		}
		raw, _, err := readResource(cwd, filepath.Join(".pi", "prompts", args[0]+".md"))
		if err != nil {
			return "", fmt.Errorf("template %s: %w", args[0], err)
		}
		_, body, err := frontmatter(raw, false)
		if err != nil {
			return "", err
		}
		return expandTemplate(body, args[1:]), nil
	}
	return prompt, nil
}
func branchSession(s *Session, command string) error {
	args, err := splitArguments(strings.TrimPrefix(command, "/branch"))
	if err != nil {
		return err
	}
	if len(args) != 2 {
		return fmt.Errorf("usage: /branch MESSAGE_INDEX FILE")
	}
	n, err := strconv.Atoi(args[0])
	if err != nil || n < 1 || n >= len(s.Messages) {
		return fmt.Errorf("invalid branch index")
	}
	m := s.Messages[n]
	if m.Role != "assistant" || len(m.ToolCalls) != 0 {
		return fmt.Errorf("branch index must be a settled assistant response")
	}
	path, err := filepath.Abs(args[1])
	if err != nil {
		return err
	}
	parent, err := filepath.EvalSymlinks(filepath.Dir(path))
	if err != nil {
		return err
	}
	path = filepath.Join(parent, filepath.Base(path))
	lock, err := lockSession(path)
	if err != nil {
		return err
	}
	defer lock.Close()
	branch := *s
	branch.Summary = ""
	branch.SummaryThrough = 0
	branch.Messages = append([]Message(nil), s.Messages[:n+1]...)
	branch.path = ""
	return branch.saveTo(path, false)
}
