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
	for screen, want := range map[string]string{
		codexHookReview: "Hooks need review",
		"  Folder access\n  /root/worktrees/x\n  Trust this folder? Codex can read, edit, and run files here": "Trust this folder?",
		" Trust this folder?\n /tmp/w1\n ❯ No, exit\n   Yes, I trust this folder":                             "Trust this folder?",
		"> Do you trust the files in this folder?":                                                            "Do you trust",
		"  WARNING: Claude Code running in Bypass Permissions mode":                                           "running in Bypass Permissions mode",
	} {
		if rule, ok := blockingPrompt(screen); !ok || rule.marker != want {
			t.Fatalf("%q: got %q", screen, rule.marker)
		}
	}
	if rule, ok := blockingPrompt("• Ran git status\n  On branch main"); ok {
		t.Fatalf("ordinary output flagged: %q", rule.marker)
	}
	// Only prompts whose Esc turns something down are answered unattended: the
	// hook review (hooks don't run) and outside imports (not loaded). Trust is never given.
	safe := map[string]bool{"Hooks need review": true, "Allow external CLAUDE.md file imports?": true}
	for _, rule := range blockingPrompts {
		if (rule.key != "") != safe[rule.marker] || (rule.key != "" && rule.key != "Escape") {
			t.Fatalf("unexpected answer for %q: %q", rule.marker, rule.key)
		}
	}
}

func noKeys(string, string) error { return nil }

func TestWatchScreenFlagsAndClearsPrompt(t *testing.T) {
	old := promptWatchInterval
	promptWatchInterval = 5 * time.Millisecond
	defer func() { promptWatchInterval = old }()

	a := New(config.AgentConfig{ID: "agent", Name: "codex", Command: "codex"})
	a.st.mode = ModeRunning
	a.st.tmuxSession = "tsq-x"

	var mu sync.Mutex
	screen := " Trust this folder?\n /tmp/w1"
	set := func(s string) { mu.Lock(); screen = s; mu.Unlock() }
	done := make(chan struct{})
	go func() {
		a.watchScreen("tsq-x", func(string) string { mu.Lock(); defer mu.Unlock(); return screen }, func(string, string) error {
			t.Error("a folder-trust prompt was answered unattended")
			return nil
		})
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
	go a.watchScreen("tsq-x", func(string) string { return "ordinary output" }, noKeys)
	time.Sleep(50 * time.Millisecond)
	if !a.st.TUIBlocked() {
		t.Fatal("the watcher cleared a flag a hook set")
	}
	a.st.mu.Lock()
	a.st.tmuxSession = ""
	a.st.mu.Unlock()
}

func TestWatchScreenSkipsHookReviewOnce(t *testing.T) {
	old := promptWatchInterval
	promptWatchInterval = 5 * time.Millisecond
	defer func() { promptWatchInterval = old }()

	a := New(config.AgentConfig{ID: "agent", Name: "codex", Command: "codex"})
	a.st.mode = ModeRunning
	a.st.tmuxSession = "tsq-x"

	var mu sync.Mutex
	var keys []string
	screen := codexHookReview
	press := func(session, key string) error {
		mu.Lock()
		defer mu.Unlock()
		keys = append(keys, session+":"+key)
		if len(keys) == 1 {
			screen = "› Ask Codex to do anything"
		}
		return nil
	}
	go a.watchScreen("tsq-x", func(string) string { mu.Lock(); defer mu.Unlock(); return screen }, press)
	waitFor(t, func() bool { mu.Lock(); defer mu.Unlock(); return len(keys) == 1 }, "hook review not skipped")
	time.Sleep(30 * time.Millisecond)
	if a.st.TUIBlocked() {
		t.Fatal("an answered prompt was flagged")
	}

	// It shows again and Esc no longer clears it: one more Esc, then the user is told.
	mu.Lock()
	screen = codexHookReview
	mu.Unlock()
	waitFor(t, func() bool { return a.st.TUIBlocked() }, "a prompt still showing after its answer was not flagged")
	mu.Lock()
	if len(keys) > 2 || keys[0] != "tsq-x:Escape" {
		t.Fatalf("keys: %v", keys)
	}
	mu.Unlock()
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
