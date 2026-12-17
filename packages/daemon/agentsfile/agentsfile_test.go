package agentsfile

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/tasksquad/daemon/config"
)

func read(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	return string(data)
}

func put(t *testing.T, path, content string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(content), 0644); err != nil {
		t.Fatal(err)
	}
}

func TestBlockHasMarkers(t *testing.T) {
	if !strings.HasPrefix(string(block), string(beginMarker)) || !strings.HasSuffix(string(block), string(endMarker)+"\n") {
		t.Fatal("block.md must start and end with the markers")
	}
}

func TestEnsure(t *testing.T) {
	b := string(block)
	stale := "<!-- BEGIN TASKSQUAD old -->\nold\n<!-- END TASKSQUAD -->"
	cases := []struct {
		name, old, want, action string
		add                     bool
	}{
		{"append", "# Mine\n", "# Mine\n\n" + b, "Appended to", true},
		{"append without newline", "# Mine", "# Mine\n\n" + b, "Appended to", true},
		{"empty", "", b, "Appended to", true},
		{"already reviewed", "# Mine\n", "# Mine\n", "", false},
		{"current", "# Mine\n\n" + b + "tail", "# Mine\n\n" + b + "tail", "", true},
		{"stale", "a\n" + stale + "\nz\n", "a\n" + b + "z\n", "Updated", false},
		{"half a block", "<!-- BEGIN TASKSQUAD\nx", "<!-- BEGIN TASKSQUAD\nx", "", true},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			dir := t.TempDir()
			path := filepath.Join(dir, FileName)
			put(t, path, c.old)
			action, err := Ensure(dir, c.add)
			if err != nil || action != c.action {
				t.Fatalf("Ensure = %q, %v; want %q", action, err, c.action)
			}
			if got := read(t, path); got != c.want {
				t.Errorf("got:\n%s\nwant:\n%s", got, c.want)
			}
		})
	}
}

func TestEnsureFollowsLinksOnlyInsideWorkDir(t *testing.T) {
	dir := t.TempDir()
	put(t, filepath.Join(dir, "CLAUDE.md"), "# Claude\n")
	os.Chmod(filepath.Join(dir, "CLAUDE.md"), 0600)
	link := filepath.Join(dir, FileName)
	if err := os.Symlink("CLAUDE.md", link); err != nil {
		t.Skip(err)
	}
	if _, err := Ensure(dir, true); err != nil {
		t.Fatal(err)
	}
	if got := read(t, filepath.Join(dir, "CLAUDE.md")); got != "# Claude\n\n"+string(block) {
		t.Errorf("link target = %q", got)
	}
	if info, _ := os.Lstat(link); info.Mode()&os.ModeSymlink == 0 {
		t.Error("link was replaced by a file")
	}
	if info, _ := os.Stat(link); info.Mode().Perm() != 0600 {
		t.Errorf("mode changed to %v", info.Mode().Perm())
	}

	outside := filepath.Join(t.TempDir(), "profile")
	put(t, outside, "secret\n")
	for _, target := range []string{outside, "missing.md"} {
		os.Remove(link)
		os.Symlink(target, link)
		if _, err := Ensure(dir, true); err == nil {
			t.Errorf("link to %s: want an error", target)
		}
	}
	if got := read(t, outside); got != "secret\n" {
		t.Errorf("file outside the work directory changed: %q", got)
	}
}

func TestEnsureAllReviewsOncePerAgent(t *testing.T) {
	t.Setenv("TSQ_STATE_DIR", t.TempDir())
	dir := t.TempDir()
	path := filepath.Join(dir, FileName)
	a, b := config.AgentConfig{ID: "a", WorkDir: dir}, config.AgentConfig{ID: "b", WorkDir: dir}

	EnsureAll([]config.AgentConfig{a})
	if got := read(t, path); got != "# AGENTS.md\n\n"+string(block) {
		t.Fatalf("created file = %q", got)
	}

	// The user removed the block: a restart keeps it removed, a new agent adds it back.
	put(t, path, "# Mine\n")
	EnsureAll([]config.AgentConfig{a})
	if got := read(t, path); got != "# Mine\n" {
		t.Fatalf("restart changed the file: %q", got)
	}
	EnsureAll([]config.AgentConfig{a, b})
	if got := read(t, path); got != "# Mine\n\n"+string(block) {
		t.Fatalf("after adding an agent = %q", got)
	}

	// A missing work directory is not created, and is retried once it exists.
	missing := filepath.Join(t.TempDir(), "later")
	c := config.AgentConfig{ID: "c", WorkDir: missing}
	EnsureAll([]config.AgentConfig{c})
	if _, err := os.Stat(missing); !os.IsNotExist(err) {
		t.Fatal("work directory was created")
	}
	os.Mkdir(missing, 0755)
	EnsureAll([]config.AgentConfig{c})
	read(t, filepath.Join(missing, FileName))
}
