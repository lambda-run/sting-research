package agent

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"unicode/utf8"
)

type packageFile struct {
	Path       string `json:"path"`
	Content    string `json:"content"`
	Executable bool   `json:"executable,omitempty"`
}
type resourcePackage struct {
	SchemaVersion int           `json:"schema_version"`
	Name          string        `json:"name"`
	Version       string        `json:"version"`
	Files         []packageFile `json:"files"`
}

func packagePathOK(path string, executable bool) bool {
	if strings.Contains(path, "\\") {
		return false
	}
	parts := strings.Split(path, "/")
	if len(parts) < 2 {
		return false
	}
	for _, part := range parts {
		if part == "" || part == "." || part == ".." {
			return false
		}
	}
	file := parts[len(parts)-1]
	switch parts[0] {
	case "prompts":
		return !executable && len(parts) == 2 && strings.HasSuffix(file, ".md") && resourceName(strings.TrimSuffix(file, ".md"))
	case "themes", "extensions":
		if parts[0] == "extensions" && len(parts) == 3 && parts[1] == "bin" {
			return resourceName(file)
		}
		return !executable && len(parts) == 2 && strings.HasSuffix(file, ".json") && resourceName(strings.TrimSuffix(file, ".json"))
	case "skills":
		return !executable && len(parts) == 3 && resourceName(parts[1]) && file == "SKILL.md"
	}
	return false
}
func decodePackage(raw []byte) (resourcePackage, error) {
	var pkg resourcePackage
	if len(raw) > 8*1024*1024 || !utf8.Valid(raw) {
		return pkg, fmt.Errorf("package exceeds 8 MiB or is not UTF-8")
	}
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&pkg); err != nil {
		return pkg, err
	}
	var extra any
	if dec.Decode(&extra) != io.EOF {
		return pkg, fmt.Errorf("trailing package data")
	}
	if pkg.SchemaVersion != 1 || !resourceName(pkg.Name) || len(pkg.Version) == 0 || len(pkg.Version) > 64 || len(pkg.Files) == 0 || len(pkg.Files) > 64 {
		return pkg, fmt.Errorf("invalid package version, name or file count")
	}
	for _, r := range pkg.Version {
		if !(r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '.' || r == '-') {
			return pkg, fmt.Errorf("invalid package version")
		}
	}
	seen := map[string]bool{}
	for _, file := range pkg.Files {
		if !packagePathOK(file.Path, file.Executable) || len(file.Content) > 1024*1024 || !utf8.ValidString(file.Content) || seen[file.Path] {
			return pkg, fmt.Errorf("invalid or duplicate package path %q", file.Path)
		}
		seen[file.Path] = true
	}
	return pkg, nil
}
func shaBytes(raw []byte) string { hash := sha256.Sum256(raw); return hex.EncodeToString(hash[:]) }
func privateDir(path string) error {
	if err := os.Mkdir(path, 0700); err != nil && !os.IsExist(err) {
		return err
	}
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("resource directory must not be a symlink: %s", path)
	}
	return nil
}
func packageLock(cwd string) (string, *os.File, error) {
	absolute, err := filepath.Abs(cwd)
	if err != nil {
		return "", nil, err
	}
	absolute, err = filepath.EvalSymlinks(absolute)
	if err != nil {
		return "", nil, err
	}
	if err = privateDir(filepath.Join(absolute, ".pi")); err != nil {
		return "", nil, err
	}
	base := filepath.Join(absolute, ".pi", "packages")
	if err = privateDir(base); err != nil {
		return "", nil, err
	}
	lock, err := os.OpenFile(filepath.Join(base, ".lock"), os.O_CREATE|os.O_RDWR|syscall.O_NOFOLLOW, 0600)
	if err != nil {
		return "", nil, err
	}
	info, err := lock.Stat()
	if err != nil || !info.Mode().IsRegular() {
		lock.Close()
		return "", nil, fmt.Errorf("invalid package lock")
	}
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		lock.Close()
		return "", nil, fmt.Errorf("package operation already active")
	}
	return base, lock, nil
}
func boundedRegular(path string, limit int64) ([]byte, error) {
	f, err := os.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() > limit {
		return nil, fmt.Errorf("expected regular file <=%d bytes: %s", limit, path)
	}
	raw, err := io.ReadAll(io.LimitReader(f, limit+1))
	if int64(len(raw)) > limit {
		return nil, fmt.Errorf("file too large")
	}
	return raw, err
}
func installedPackage(dir string) (resourcePackage, string, error) {
	var pkg resourcePackage
	info, err := os.Lstat(dir)
	if err != nil || !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return pkg, "", fmt.Errorf("invalid installed package directory")
	}
	raw, err := boundedRegular(filepath.Join(dir, ".bundle.json"), 8*1024*1024)
	if err != nil {
		return pkg, "", err
	}
	pin, err := boundedRegular(filepath.Join(dir, ".sha256"), 65)
	if err != nil {
		return pkg, "", err
	}
	hash := shaBytes(raw)
	if strings.TrimSpace(string(pin)) != hash {
		return pkg, "", fmt.Errorf("installed package metadata hash mismatch")
	}
	pkg, err = decodePackage(raw)
	if err != nil {
		return pkg, "", err
	}
	if pkg.Name != filepath.Base(dir) {
		return pkg, "", fmt.Errorf("installed package name mismatch")
	}
	expected := map[string]packageFile{}
	dirs := map[string]bool{".": true}
	for _, file := range pkg.Files {
		expected[file.Path] = file
		for parent := filepath.Dir(file.Path); parent != "."; parent = filepath.Dir(parent) {
			dirs[parent] = true
		}
	}
	err = filepath.WalkDir(dir, func(path string, entry os.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		relative, _ := filepath.Rel(dir, path)
		if entry.Type()&os.ModeSymlink != 0 {
			return fmt.Errorf("package contains symlink: %s", relative)
		}
		if entry.IsDir() {
			if !dirs[relative] {
				return fmt.Errorf("unexpected package directory: %s", relative)
			}
			return nil
		}
		if relative == ".bundle.json" || relative == ".sha256" {
			return nil
		}
		file, ok := expected[relative]
		if !ok {
			return fmt.Errorf("unexpected package file: %s", relative)
		}
		raw, err := boundedRegular(path, 1024*1024)
		if err != nil {
			return err
		}
		if string(raw) != file.Content {
			return fmt.Errorf("modified package file: %s", relative)
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if (info.Mode()&0111 != 0) != file.Executable {
			return fmt.Errorf("modified package executable mode: %s", relative)
		}
		delete(expected, relative)
		return nil
	})
	if err != nil {
		return pkg, "", err
	}
	if len(expected) != 0 {
		return pkg, "", fmt.Errorf("missing package files")
	}
	return pkg, hash, nil
}
func packageRoots(cwd string) ([]string, error) {
	info, err := os.Lstat(filepath.Join(cwd, ".pi"))
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return nil, fmt.Errorf(".pi must be a directory, not symlink")
	}
	base := filepath.Join(cwd, ".pi", "packages")
	info, err = os.Lstat(base)
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	if !info.IsDir() || info.Mode()&os.ModeSymlink != 0 {
		return nil, fmt.Errorf("package root must be a directory, not symlink")
	}
	entries, err := os.ReadDir(base)
	if err != nil {
		return nil, err
	}
	var roots []string
	for _, entry := range entries {
		if !resourceName(entry.Name()) {
			continue
		}
		path := filepath.Join(base, entry.Name())
		if _, _, err := installedPackage(path); err != nil {
			return nil, fmt.Errorf("package %s: %w", entry.Name(), err)
		}
		roots = append(roots, path)
	}
	sort.Strings(roots)
	return roots, nil
}
func installPackage(cwd, bundle, pin string) error {
	if len(pin) != 64 {
		return fmt.Errorf("--sha256 requires 64 hex characters")
	}
	if _, err := hex.DecodeString(pin); err != nil {
		return fmt.Errorf("invalid SHA-256")
	}
	raw, err := boundedRegular(bundle, 8*1024*1024)
	if err != nil {
		return err
	}
	if shaBytes(raw) != strings.ToLower(pin) {
		return fmt.Errorf("package SHA-256 mismatch")
	}
	pkg, err := decodePackage(raw)
	if err != nil {
		return err
	}
	if err := validatePackageResources(pkg); err != nil {
		return err
	}
	base, lock, err := packageLock(cwd)
	if err != nil {
		return err
	}
	defer lock.Close()
	target := filepath.Join(base, pkg.Name)
	if _, err = os.Lstat(target); !os.IsNotExist(err) {
		return fmt.Errorf("package already exists; remove explicitly before installing")
	}
	stage, err := os.MkdirTemp(base, ".install-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(stage)
	for _, file := range pkg.Files {
		path := filepath.Join(stage, file.Path)
		if err = os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			return err
		}
		mode := os.FileMode(0600)
		if file.Executable {
			mode = 0700
		}
		if err = os.WriteFile(path, []byte(file.Content), mode); err != nil {
			return err
		}
	}
	if err = os.WriteFile(filepath.Join(stage, ".bundle.json"), raw, 0600); err != nil {
		return err
	}
	if err = os.WriteFile(filepath.Join(stage, ".sha256"), []byte(strings.ToLower(pin)+"\n"), 0600); err != nil {
		return err
	}
	if err = publishPackage(stage, target); err != nil {
		return err
	}
	return nil
}
func removePackage(cwd, name string) error {
	if !resourceName(name) {
		return fmt.Errorf("invalid package name")
	}
	base, lock, err := packageLock(cwd)
	if err != nil {
		return err
	}
	defer lock.Close()
	target := filepath.Join(base, name)
	if _, _, err = installedPackage(target); err != nil {
		return err
	}
	stage, err := os.MkdirTemp(base, ".remove-")
	if err != nil {
		return err
	}
	if err = os.Remove(stage); err != nil {
		return err
	}
	if err = os.Rename(target, stage); err != nil {
		return err
	}
	return os.RemoveAll(stage)
}
func resourceLocations(cwd, kind string) ([]string, error) {
	roots, err := packageRoots(cwd)
	if err != nil {
		return nil, err
	}
	local := filepath.Join(cwd, ".pi", kind)
	if _, err := os.Lstat(local); err == nil {
		resolved, err := resourcePath(cwd, filepath.Join(".pi", kind))
		if err != nil {
			return nil, err
		}
		local = resolved
	} else if !os.IsNotExist(err) {
		return nil, err
	}
	locations := []string{local}
	for _, root := range roots {
		locations = append(locations, filepath.Join(root, kind))
	}
	return locations, nil
}

func validatePackageResources(pkg resourcePackage) error {
	for _, file := range pkg.Files {
		parts := strings.Split(file.Path, "/")
		switch parts[0] {
		case "themes":
			if _, err := decodeTheme(file.Content, strings.TrimSuffix(parts[1], ".json")); err != nil {
				return fmt.Errorf("package theme: %w", err)
			}
		case "extensions":
			if len(parts) == 2 {
				extension, err := decodeExtension(file.Content, strings.TrimSuffix(parts[1], ".json"))
				if err != nil {
					return fmt.Errorf("package extension: %w", err)
				}
				found := false
				program := filepath.ToSlash(filepath.Join("extensions", extension.Command[0]))
				for _, candidate := range pkg.Files {
					if candidate.Path == program && candidate.Executable {
						found = true
					}
				}
				if !found {
					return fmt.Errorf("package extension executable missing: %s", program)
				}
			}
		case "skills":
			fields, _, err := frontmatter(file.Content, true)
			if err != nil {
				return err
			}
			if fields["name"] != parts[1] || strings.TrimSpace(fields["description"]) == "" || len(fields["description"]) > 1024 {
				return fmt.Errorf("invalid package skill metadata")
			}
		case "prompts":
			if _, _, err := frontmatter(file.Content, false); err != nil {
				return err
			}
		}
	}
	return nil
}
