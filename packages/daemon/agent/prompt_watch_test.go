package agent

import (
	"os"
	"path/filepath"
	"strings"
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
		"  Folder access\n  /root/worktrees/x\n  Trust this folder? Codex can read\n› 1. Trust and continue\n  2. Back to Agent Command Center": "Trust this folder?",
		" Trust this folder?\n /tmp/w1\n ❯ No, exit\n   Yes, I trust this folder":                                                               "Trust this folder?",
		"> Do you trust the files in this folder?\n❯ 1. Yes, proceed\n  2. No, exit":                                                            "Do you trust",
		"  WARNING: Claude Code running in Bypass Permissions mode\n  ❯ No, exit\n    Yes, I accept":                                            "running in Bypass Permissions mode",
		"  Allow external CLAUDE.md file imports?\n  ❯ No, disable external imports":                                                            "Allow external CLAUDE.md file imports?",
		"  Update available! 0.179 -> 0.180\n› 1. Update now\n  2. Skip\n  3. Skip until next version":                                          "Update available",
		"  Sign in with ChatGPT to use Codex":                                                                                                   "Sign in with ChatGPT",
	} {
		if rule, ok := blockingPrompt(screen); !ok || rule.marker != want {
			t.Fatalf("%q: got %q", screen, rule.marker)
		}
	}
	// A turn that prints the prompt's words (reading this file, say) is not the
	// prompt: no selection cursor on its options, so no key and no flag.
	quoted := "• Read prompt_watch.go\n  {marker: \"Hooks need review\", options: \"Trust all and continue\"}\n› Ask Codex to do anything"
	if rule, ok := blockingPrompt(quoted); ok {
		t.Fatalf("quoted text matched %q", rule.marker)
	}
	// Only the last 40 lines count: an old dialog scrolled up is gone.
	if _, ok := blockingPrompt(codexHookReview + strings.Repeat("\nworking", 40)); ok {
		t.Fatal("a dialog scrolled off the bottom 40 lines matched")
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
func noStop(string)               {}

func TestWatchScreenFlagsAndClearsPrompt(t *testing.T) {
	old := promptWatchInterval
	promptWatchInterval = 5 * time.Millisecond
	defer func() { promptWatchInterval = old }()

	a := New(config.AgentConfig{ID: "agent", Name: "codex", Command: "codex"})
	a.st.mode = ModeRunning
	a.st.tmuxSession = "tsq-x"

	var mu sync.Mutex
	screen := " Trust this folder?\n /tmp/w1\n ❯ No, exit\n   Yes, I trust this folder"
	set := func(s string) { mu.Lock(); screen = s; mu.Unlock() }
	done := make(chan struct{})
	go func() {
		a.watchScreen("tsq-x", time.Now(), func(string) string { mu.Lock(); defer mu.Unlock(); return screen }, func(string, string) error {
			t.Error("a folder-trust prompt was answered unattended")
			return nil
		}, noStop)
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
	go a.watchScreen("tsq-x", time.Now(), func(string) string { return "ordinary output" }, noKeys, noStop)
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
	go a.watchScreen("tsq-x", time.Now(), func(string) string { mu.Lock(); defer mu.Unlock(); return screen }, press, noStop)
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

// gateFixture runs the watcher for an agent of command with fast timings and
// an empty Codex home, and returns what stop was called with.
func gateFixture(t *testing.T, command, workDir string, screen func() string) (*Agent, chan string) {
	t.Helper()
	t.Setenv("CODEX_HOME", t.TempDir())
	oldTick, oldStart, oldAnswer := promptWatchInterval, startupDeadline, answerDeadline
	promptWatchInterval, startupDeadline, answerDeadline = 5*time.Millisecond, 80*time.Millisecond, 300*time.Millisecond
	t.Cleanup(func() { promptWatchInterval, startupDeadline, answerDeadline = oldTick, oldStart, oldAnswer })

	a := New(config.AgentConfig{ID: "agent", Name: command, Command: command, WorkDir: workDir})
	a.st.mode = ModeRunning
	a.st.tmuxSession = "tsq-x"
	stopped := make(chan string, 1)
	go a.watchScreen("tsq-x", time.Now(), func(string) string { return screen() }, noKeys, func(s string) { stopped <- s })
	t.Cleanup(func() { a.st.mu.Lock(); a.st.tmuxSession = ""; a.st.mu.Unlock() })
	return a, stopped
}

func hookMessage(a *Agent) string {
	a.st.mu.Lock()
	defer a.st.mu.Unlock()
	return a.st.hookMessage
}

func TestStartGateFailsASignedOutCLIAtOnce(t *testing.T) {
	a, stopped := gateFixture(t, "codex", t.TempDir(), func() string { return "  Sign in with ChatGPT to use Codex" })
	select {
	case <-stopped:
	case <-time.After(60 * time.Millisecond): // well before the startup deadline
		t.Fatal("a sign-in screen did not fail the task at once")
	}
	if msg := hookMessage(a); !strings.Contains(msg, "codex is signed out") {
		t.Fatalf("message: %q", msg)
	}
}

func TestStartGateFailsWhenNothingStarts(t *testing.T) {
	a, stopped := gateFixture(t, "claude", t.TempDir(), func() string { return "loading\n\n  ▐▛███▜▌ Claude Code\n" })
	select {
	case <-stopped:
	case <-time.After(time.Second):
		t.Fatal("the deadline passed without failing the task")
	}
	msg := hookMessage(a)
	if !strings.Contains(msg, "claude-code did not take the prompt within") || !strings.Contains(msg, "Claude Code") {
		t.Fatalf("message should name the deadline and quote the screen: %q", msg)
	}
}

func TestStartGateGivesAPersonLongerToAnswer(t *testing.T) {
	trust := " Trust this folder?\n /w\n ❯ No, exit\n   Yes, I trust this folder"
	a, stopped := gateFixture(t, "claude", t.TempDir(), func() string { return trust })
	select {
	case <-stopped:
		t.Fatal("failed at the startup deadline while the user was asked to answer")
	case <-time.After(150 * time.Millisecond):
	}
	select {
	case <-stopped:
	case <-time.After(time.Second):
		t.Fatal("the answer deadline passed without failing the task")
	}
	if msg := hookMessage(a); !strings.Contains(msg, `stopped at "Trust this folder?"`) {
		t.Fatalf("message: %q", msg)
	}
}

func TestStartGatePassesOnAHook(t *testing.T) {
	a, stopped := gateFixture(t, "claude", t.TempDir(), func() string { return "❯ " })
	a.OnLifecycleHook([]byte(`{"hook_event_name":"UserPromptSubmit"}`))
	select {
	case <-stopped:
		t.Fatal("a started CLI was stopped")
	case <-time.After(200 * time.Millisecond):
	}
	if via := a.st.StartedVia(); via != "UserPromptSubmit hook" {
		t.Fatalf("started via %q", via)
	}
}

func TestStartGatePassesOnCodexSessionFile(t *testing.T) {
	work := t.TempDir()
	a, stopped := gateFixture(t, "codex", work, func() string { return "› Working (2s)" })
	now := time.Now()
	dir := filepath.Join(os.Getenv("CODEX_HOME"), "sessions", now.Format("2006"), now.Format("01"), now.Format("02"))
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	// Another folder's session does not count; this task's does.
	write := func(name, cwd string) {
		line := `{"type":"session_meta","payload":{"id":"x","cwd":"` + cwd + `","base_instructions":"` + strings.Repeat("x", 200<<10) + `"}}` + "\n"
		if err := os.WriteFile(filepath.Join(dir, name), []byte(line), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	write("rollout-a-other.jsonl", "/elsewhere")
	time.Sleep(40 * time.Millisecond)
	if a.st.StartedVia() != "" {
		t.Fatal("another folder's Codex session started this task")
	}
	write("rollout-b-task.jsonl", work)
	select {
	case <-stopped:
		t.Fatal("a started Codex was stopped")
	case <-time.After(200 * time.Millisecond):
	}
	if via := a.st.StartedVia(); !strings.Contains(via, "rollout-b-task.jsonl") {
		t.Fatalf("started via %q", via)
	}
}

func TestStartGateSkipsProvidersWithoutASignal(t *testing.T) {
	_, stopped := gateFixture(t, "pi", t.TempDir(), func() string { return "" })
	select {
	case <-stopped:
		t.Fatal("a provider that reports no start was stopped")
	case <-time.After(200 * time.Millisecond):
	}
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
