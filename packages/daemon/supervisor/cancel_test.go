package supervisor

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

type fakeAgent struct{ taskID, workDir string }

func (a fakeAgent) Name() string                 { return "coder" }
func (a fakeAgent) AgentID() string              { return "agent-1" }
func (a fakeAgent) GetMode() string              { return "running" }
func (a fakeAgent) GetTaskID() string            { return a.taskID }
func (a fakeAgent) TmuxSession() string          { return "" }
func (a fakeAgent) SessionID() string            { return "" }
func (a fakeAgent) WorkDir() string              { return a.workDir }
func (a fakeAgent) LastLogPath() string          { return "" }
func (a fakeAgent) GetLastActivityAt() time.Time { return time.Now() }

// The agent finishes while it is being checked: the run ends as cancelled, so
// the killed CLI's abort message is neither reported nor counted as a failure.
func TestCancelForTask_EndsCheckWithoutFailure(t *testing.T) {
	if _, err := exec.LookPath("tmux"); err != nil {
		t.Skip("tmux is required")
	}
	home := t.TempDir()
	// A private tmux server; its socket path must stay short.
	sockets, err := os.MkdirTemp("/tmp", "tsq-sup")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(sockets)
	t.Setenv("HOME", home)
	t.Setenv("TMUX_TMPDIR", sockets)
	t.Setenv("TMUX", "")
	defer exec.Command("tmux", "kill-server").Run() //nolint:errcheck
	if err := os.MkdirAll(filepath.Join(home, ".tasksquad"), 0755); err != nil {
		t.Fatal(err)
	}
	cli := filepath.Join(home, "fakesup")
	script := "#!/bin/sh\ntrap 'echo This operation was aborted; exit 1' HUP TERM\necho started\nwhile :; do sleep 0.05; done\n"
	if err := os.WriteFile(cli, []byte(script), 0755); err != nil {
		t.Fatal(err)
	}

	const taskID = "01MA6YSBQY7DJGFC8NSF49GMX0"
	s := &Supervisor{
		activeForTask: map[string]bool{taskID: true},
		cancelled:     map[string]bool{},
		lastAttempt:   map[string]time.Time{},
		failCount:     map[string]int{},
		verdictChans:  map[string]chan supervisorVerdict{},
		cli:           cli,
		fullCmd:       cli,
	}
	done := make(chan struct{})
	go func() { s.spawn(fakeAgent{taskID, home}, taskID); close(done) }()
	log := func() string { b, _ := os.ReadFile(SupervisorLogPath(taskID)); return string(b) }
	for i := 0; i < 100 && !strings.Contains(log(), "--- OUTPUT ---\nstarted"); i++ {
		time.Sleep(50 * time.Millisecond)
	}
	s.CancelForTask(taskID)
	select {
	case <-done:
	case <-time.After(2 * sessionCheckInterval):
		t.Fatal("spawn did not end after the agent finished")
	}
	if got := log(); !strings.Contains(got, "--- SUPERVISOR CANCELLED: ") || strings.Contains(got, "TIMEOUT/EXIT") {
		t.Fatalf("unexpected log:\n%s", got)
	}
	if s.failCount[taskID] != 0 || s.activeForTask[taskID] || s.cancelled[taskID] {
		t.Fatalf("state not cleared: fail=%v active=%v cancelled=%v", s.failCount, s.activeForTask, s.cancelled)
	}
}
