package agent

import (
	"sync"
	"testing"
	"time"

	"github.com/tasksquad/daemon/config"
)

// The Codex screen from a sandbox task that waited 10 minutes for a hook review.
const codexHookReview = `  Hooks need review
  1 hook is new or changed.
  Hooks can run outside the sandbox after you trust them.

› 1. Review hooks
  2. Trust all and continue
  3. Continue without trusting (hooks won't run)

  enter confirm · esc skip`

func TestBlockingPrompt(t *testing.T) {
	if got := blockingPrompt(codexHookReview); got != "Hooks need review" {
		t.Fatalf("hook review: got %q", got)
	}
	if got := blockingPrompt("> Do you trust the files in this folder?"); got != "Do you trust" {
		t.Fatalf("folder trust: got %q", got)
	}
	if got := blockingPrompt("• Ran git status\n  On branch main"); got != "" {
		t.Fatalf("ordinary output flagged: %q", got)
	}
}

func TestWatchScreenFlagsAndClearsPrompt(t *testing.T) {
	old := promptWatchInterval
	promptWatchInterval = 5 * time.Millisecond
	defer func() { promptWatchInterval = old }()

	a := New(config.AgentConfig{ID: "agent", Name: "codex", Command: "codex"})
	a.st.mode = ModeRunning
	a.st.tmuxSession = "tsq-x"

	var mu sync.Mutex
	screen := codexHookReview
	set := func(s string) { mu.Lock(); screen = s; mu.Unlock() }
	done := make(chan struct{})
	go func() {
		a.watchScreen("tsq-x", func(string) string { mu.Lock(); defer mu.Unlock(); return screen })
		close(done)
	}()

	waitFor(t, func() bool { return a.st.TUIBlocked() }, "prompt not flagged")
	set("• Working (3s)")
	waitFor(t, func() bool { return !a.st.TUIBlocked() }, "flag not cleared after the prompt was answered")

	a.st.mu.Lock()
	a.st.tmuxSession = ""
	a.st.mu.Unlock()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("watcher did not stop when the session ended")
	}
}

func TestWatchScreenKeepsAHookFlag(t *testing.T) {
	old := promptWatchInterval
	promptWatchInterval = 5 * time.Millisecond
	defer func() { promptWatchInterval = old }()

	a := New(config.AgentConfig{ID: "agent", Name: "claude", Command: "claude"})
	a.st.mode = ModeRunning
	a.st.tmuxSession = "tsq-x"
	a.st.tuiBlocked = true // set by an AskUserQuestion hook
	go a.watchScreen("tsq-x", func(string) string { return "ordinary output" })
	time.Sleep(50 * time.Millisecond)
	if !a.st.TUIBlocked() {
		t.Fatal("the watcher cleared a flag a hook set")
	}
	a.st.mu.Lock()
	a.st.tmuxSession = ""
	a.st.mu.Unlock()
}

func waitFor(t *testing.T, ok func() bool, msg string) {
	t.Helper()
	deadline := time.Now().Add(time.Second)
	for !ok() {
		if time.Now().After(deadline) {
			t.Fatal(msg)
		}
		time.Sleep(2 * time.Millisecond)
	}
}
