package hookscmd

import (
	"archive/zip"
	"bytes"
	"os"
	"path/filepath"
	"reflect"
	"testing"
)

func TestSkillArchive(t *testing.T) {
	dir := t.TempDir()
	write := func(path, content string) {
		t.Helper()
		full := filepath.Join(dir, path)
		if err := os.MkdirAll(filepath.Dir(full), 0755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0644); err != nil {
			t.Fatal(err)
		}
	}
	write("notes.md", "n")
	if _, err := skillArchive(dir); err == nil {
		t.Fatal("packed a folder without SKILL.md")
	}
	write("SKILL.md", "s")
	write("scripts/lib/a.sh", "a")
	write(".git/config", "secret")
	write(".env", "secret")

	data, err := skillArchive(dir)
	if err != nil {
		t.Fatal(err)
	}
	r, err := zip.NewReader(bytes.NewReader(data), int64(len(data)))
	if err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, f := range r.File {
		names = append(names, f.Name)
	}
	if want := []string{"SKILL.md", "notes.md", "scripts/lib/a.sh"}; !reflect.DeepEqual(names, want) {
		t.Fatalf("packed %v, want %v", names, want)
	}

	archive := filepath.Join(t.TempDir(), "s.zip")
	if err := os.WriteFile(archive, data, 0644); err != nil {
		t.Fatal(err)
	}
	if got, err := skillArchive(archive); err != nil || !bytes.Equal(got, data) {
		t.Fatalf("zip file not passed through: %v", err)
	}

	if err := os.Symlink("/etc/hosts", filepath.Join(dir, "link")); err != nil {
		t.Fatal(err)
	}
	if _, err := skillArchive(dir); err == nil {
		t.Fatal("packed a symlink")
	}
}
