package skills

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tasksquad/daemon/config"
)

func TestValidFilePath(t *testing.T) {
	for _, p := range []string{"scripts/run.sh", "reference.md", "agents/openai.yaml", "scripts/pkg/__init__.py"} {
		if !validFilePath(p) {
			t.Errorf("rejected %q", p)
		}
	}
	for _, p := range []string{"", "/etc/passwd", "../x", "a/../b", "a//b", "a/", ".git/config", "a\\b", "SKILL.md", "sub/skill.md",
		"a/b/c/d/e/f/g/h/i", strings.Repeat("a", 101)} {
		if validFilePath(p) {
			t.Errorf("accepted %q", p)
		}
	}
}

func TestParseFiles_RejectsWholeBundle(t *testing.T) {
	ok := map[string]any{"path": "a.txt", "content": "a"}
	for _, bad := range []any{
		map[string]any{"path": "../a", "content": "x"},
		map[string]any{"path": "b.txt"},
		map[string]any{"path": "b.bin", "content": "%%%", "encoding": "base64"},
		"not an object",
	} {
		if files, err := parseFiles([]any{ok, bad}); err == nil {
			t.Errorf("accepted %v as %v", bad, files)
		}
	}
}

func TestWriteFile_RefusesSymlinkedSubdirectory(t *testing.T) {
	dir, outside := t.TempDir(), t.TempDir()
	if err := os.Symlink(outside, filepath.Join(dir, "scripts")); err != nil {
		t.Fatal(err)
	}
	if err := writeFile(dir, skillFile{Path: "scripts/x.sh", Data: []byte("x")}); err == nil {
		t.Error("wrote through a symlink")
	}
	if _, err := os.Stat(filepath.Join(outside, "x.sh")); !os.IsNotExist(err) {
		t.Error("file escaped the skill directory")
	}
}

// Drives syncAgentSkills against a fake worker through install, local edit, new
// version and deletion.
func TestSync_BundledFilesLifecycle(t *testing.T) {
	t.Setenv("HOME", t.TempDir())
	wd := t.TempDir()
	skill := map[string]any{"id": "s1", "name": "deploy", "auto_install": 1, "etag": etagOf("body"), "files_etag": "f1"}
	files := []map[string]any{
		{"path": "scripts/run.sh", "content": "#!/bin/sh\n", "encoding": "utf8", "executable": true},
		{"path": "assets/logo.bin", "content": "AP8=", "encoding": "base64", "executable": false},
	}
	list := []any{skill}
	fetches := 0
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/daemon/user/skills" {
			_ = json.NewEncoder(w).Encode(map[string]any{"skills": list})
			return
		}
		fetches++
		_ = json.NewEncoder(w).Encode(map[string]any{"content": "body", "etag": skill["etag"], "files_etag": skill["files_etag"], "files": files})
	}))
	defer srv.Close()
	cfg := &config.Config{}
	cfg.Server.URL = srv.URL
	sync := func() { syncAgentSkills(cfg, "token", "agent", wd) }

	sync()
	for _, dir := range skillCopies(wd, "deploy") {
		script := filepath.Join(dir, "scripts", "run.sh")
		if read(t, script) != "#!/bin/sh\n" || read(t, filepath.Join(dir, "assets", "logo.bin")) != "\x00\xff" {
			t.Errorf("wrong content in %s", dir)
		}
		if info, _ := os.Stat(script); info.Mode().Perm() != 0755 {
			t.Errorf("%s mode = %v", script, info.Mode())
		}
	}
	sync()
	if fetches != 1 {
		t.Errorf("unchanged skill fetched %d times, want 1", fetches)
	}

	claude := filepath.Join(wd, ".claude", "skills", "deploy")
	write(t, filepath.Join(claude, "scripts", "run.sh"), "edited")
	write(t, filepath.Join(claude, "scripts", "mine.sh"), "mine")
	sync()
	if got := read(t, filepath.Join(claude, "scripts", "run.sh")); got != "#!/bin/sh\n" {
		t.Errorf("local edit survived: %q", got)
	}

	skill["files_etag"] = "f2"
	files = []map[string]any{{"path": "assets", "content": "now a file"}}
	sync()
	if got := read(t, filepath.Join(claude, "assets")); got != "now a file" {
		t.Errorf("assets = %q", got)
	}
	if _, err := os.Stat(filepath.Join(wd, ".pi", "skills", "deploy", "scripts")); !os.IsNotExist(err) {
		t.Error("files dropped by the new version must be removed")
	}

	list = []any{}
	sync()
	if _, err := os.Stat(skillDir(wd, "deploy")); !os.IsNotExist(err) {
		t.Error("deleted skill must leave nothing behind")
	}
	if read(t, filepath.Join(claude, "scripts", "mine.sh")) != "mine" {
		t.Error("user file must be kept")
	}
	if _, err := os.Stat(manifestPath(wd)); !os.IsNotExist(err) {
		t.Error("empty manifest must be removed")
	}
}
