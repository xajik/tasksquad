package tmux

import (
	"os"
	"os/exec"
	"testing"
	"time"
)

func TestWaitForScreen(t *testing.T) {
	if _, err := exec.LookPath("tmux"); err != nil {
		t.Skip("tmux not installed")
	}
	// A server of its own, away from the machine's real sessions. The path must stay short.
	dir, err := os.MkdirTemp("/tmp", "tsq")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	t.Setenv("TMUX", "")
	t.Setenv("TMUX_TMPDIR", dir)
	if out, err := exec.Command("tmux", "new-session", "-d", "-s", "slow", "sleep 2; echo box ready; sleep 60").CombinedOutput(); err != nil {
		t.Fatalf("tmux: %v %s", err, out)
	}
	defer exec.Command("tmux", "kill-server").Run() //nolint:errcheck
	timed := func(session, marker string, limit time.Duration) time.Duration {
		start := time.Now()
		WaitForScreen(session, marker, limit)
		return time.Since(start)
	}
	if d := timed("slow", "ready", 20*time.Second); d < time.Second || d > 10*time.Second {
		t.Errorf("marker: waited %s", d)
	}
	if d := timed("slow", "never", time.Second); d < time.Second || d > 5*time.Second {
		t.Errorf("limit: waited %s", d)
	}
	if d := timed("gone", "ready", 20*time.Second); d > 5*time.Second {
		t.Errorf("no session: waited %s", d)
	}
}
