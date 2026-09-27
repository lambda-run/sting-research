package agent

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"strconv"
	"strings"
)

type terminalTheme struct {
	Name   string            `json:"name"`
	Colors map[string]string `json:"colors"`
}

func decodeTheme(raw, name string) (*terminalTheme, error) {
	var theme terminalTheme
	if err := json.Unmarshal([]byte(raw), &theme); err != nil {
		return nil, err
	}
	if theme.Name != name || !resourceName(theme.Name) {
		return nil, fmt.Errorf("theme name must match resource name")
	}
	for _, slot := range []string{"accent", "text", "toolTitle", "error"} {
		color := theme.Colors[slot]
		if len(color) != 7 || color[0] != '#' {
			return nil, fmt.Errorf("theme %s needs #RRGGBB", slot)
		}
		if _, err := hex.DecodeString(color[1:]); err != nil {
			return nil, fmt.Errorf("invalid theme color %s", slot)
		}
	}
	return &theme, nil
}
func loadTheme(cwd, name string) (*terminalTheme, error) {
	if name == "off" {
		return nil, nil
	}
	if !resourceName(name) {
		return nil, fmt.Errorf("invalid theme name")
	}
	raw, _, err := readResource(cwd, ".pi/themes/"+name+".json")
	if err != nil {
		return nil, err
	}
	return decodeTheme(raw, name)
}
func (theme *terminalTheme) paint(slot, text string) string {
	if theme == nil {
		return text
	}
	color := theme.Colors[slot]
	parts := make([]string, 3)
	for i := 0; i < 3; i++ {
		v, _ := strconv.ParseInt(color[1+i*2:3+i*2], 16, 16)
		parts[i] = strconv.FormatInt(v, 10)
	}
	return "\x1b[38;2;" + strings.Join(parts, ";") + "m" + text + "\x1b[0m"
}

type themedWriter struct {
	writer io.Writer
	theme  *terminalTheme
	slot   string
}

func (w themedWriter) Write(raw []byte) (int, error) {
	_, err := io.WriteString(w.writer, w.theme.paint(w.slot, string(raw)))
	if err != nil {
		return 0, err
	}
	return len(raw), nil
}
