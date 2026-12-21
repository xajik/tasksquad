package update

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

func guardFixture(t *testing.T) (dir, target, backup string) {
	t.Helper()
	dir = t.TempDir()
	target = filepath.Join(dir, "tsq")
	backup = target + ".previous"
	if err := os.WriteFile(target, []byte("new"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(backup, []byte("old"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := writeGuard(dir, guardRecord{Version: "1.1.0", Previous: "1.0.0", Backup: backup, Target: target}); err != nil {
		t.Fatal(err)
	}
	return dir, target, backup
}

func noExec(t *testing.T) func(string, []string, []string) error {
	return func(string, []string, []string) error { t.Fatal("restarted"); return nil }
}

func TestGuardRollsBackAVersionThatNeverReachesTheServer(t *testing.T) {
	dir, target, backup := guardFixture(t)
	for i := 0; i < maxUnconfirmedStarts; i++ {
		rollBack(dir, "v1.1.0", noExec(t))
	}
	var started string
	rollBack(dir, "1.1.0", func(executable string, _, _ []string) error { started = executable; return nil })
	if started != target {
		t.Fatalf("started %q, want %q", started, target)
	}
	if data, _ := os.ReadFile(target); string(data) != "old" {
		t.Fatalf("target holds %q, want the previous binary", data)
	}
	if _, err := os.Stat(backup); !os.IsNotExist(err) {
		t.Fatalf("backup still there: %v", err)
	}
	if got := skippedVersion(dir); got != "1.1.0" {
		t.Fatalf("skipped %q, want 1.1.0", got)
	}
	// The previous version runs now and is left alone, and the record stays.
	rollBack(dir, "1.0.0", noExec(t))
	ConfirmGuard(dir, "1.0.0")
	if got := skippedVersion(dir); got != "1.1.0" {
		t.Fatalf("after the previous version started, skipped %q", got)
	}
}

func TestGuardConfirmKeepsTheUpdate(t *testing.T) {
	dir, target, backup := guardFixture(t)
	rollBack(dir, "1.1.0", noExec(t))
	ConfirmGuard(dir, "1.1.0")
	if _, ok := readGuard(dir); ok {
		t.Fatal("record kept after confirmation")
	}
	if _, err := os.Stat(backup); !os.IsNotExist(err) {
		t.Fatalf("backup kept: %v", err)
	}
	if data, _ := os.ReadFile(target); string(data) != "new" {
		t.Fatalf("target holds %q", data)
	}
	for i := 0; i < 10; i++ {
		rollBack(dir, "1.1.0", noExec(t))
	}
}

func TestGuardForgetsAVersionReplacedByHand(t *testing.T) {
	dir, _, backup := guardFixture(t)
	rollBack(dir, "1.2.0", noExec(t))
	if _, ok := readGuard(dir); ok {
		t.Fatal("record kept for another version")
	}
	if _, err := os.Stat(backup); !os.IsNotExist(err) {
		t.Fatalf("backup kept: %v", err)
	}
}

func TestStagedInstallKeepsThePreviousBinary(t *testing.T) {
	dir := t.TempDir()
	target := filepath.Join(dir, "tsq")
	os.WriteFile(target, []byte("old"), 0o755)
	stage, _ := os.MkdirTemp(dir, ".tasksquad-update-")
	os.WriteFile(filepath.Join(stage, "tsq"), []byte("new"), 0o755)
	s := &Staged{u: &Updater{Kind: KindBinary, Target: target}, release: &Release{Version: "1.1.0"},
		dir: stage, path: filepath.Join(stage, "tsq"), KeepPrevious: true}
	if err := s.Install(context.Background()); err != nil {
		t.Fatal(err)
	}
	if s.Previous != target+".previous" {
		t.Fatalf("previous at %q", s.Previous)
	}
	if data, _ := os.ReadFile(s.Previous); string(data) != "old" {
		t.Fatalf("previous holds %q", data)
	}
	if data, _ := os.ReadFile(target); string(data) != "new" {
		t.Fatalf("target holds %q", data)
	}
}
