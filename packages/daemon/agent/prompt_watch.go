package agent

import (
	"fmt"
	"strings"
	"time"

	"github.com/tasksquad/daemon/logger"
	"github.com/tasksquad/daemon/tmux"
)

// promptRule is a terminal prompt that stops a task before its first turn.
// It matches only while every marker is on screen and a selection cursor
// points at one of its options, so a reply that merely quotes the text is not
// a prompt (pressing a key then would interrupt the turn). Rules without
// options match on their markers alone and are only ever flagged. key, when
// set, is the one answer that is always safe to give unattended; any other
// prompt is left to a person and shown to the user.
type promptRule struct {
	marker  string
	more    []string
	options []string
	key     string
	answer  string
}

var blockingPrompts = []promptRule{
	// Codex: a new or changed hook must be trusted first. Esc is "Continue
	// without trusting": the task starts and the hooks don't run. Trusting them
	// unattended would run hooks a task or a cloned repo wrote itself.
	{marker: "Hooks need review", options: []string{"Review hooks", "Trust all and continue", "Continue without trusting"},
		key: "Escape", answer: "continued without trusting the new hooks; they won't run"},
	// Claude Code: a CLAUDE.md imports files from outside the project. Esc
	// disables those imports; the task starts without them.
	{marker: "Allow external CLAUDE.md file imports?", options: []string{"No, disable external imports", "Yes, allow external imports"},
		key: "Escape", answer: "disabled imports from outside the project"},
	// Codex and Claude Code: an untrusted folder. Codex is trusted per run
	// (Codex.WorkDirArgs); Claude Code's trust is set up with the machine.
	{marker: "Trust this folder?", options: []string{"Trust and continue", "Back to Agent", "No, exit", "Yes, I trust this folder"}},
	{marker: "Do you trust", options: []string{"Yes", "No", "Trust", "Back"}}, // older Codex, Claude Code and agy
	// Claude Code in bypass mode, until skipDangerousModePermissionPrompt is set.
	{marker: "running in Bypass Permissions mode", options: []string{"No, exit", "Yes, I accept"}},
	// Codex: an update notice. Codex.ExtraArgs turns the startup check off.
	{marker: "Update available", more: []string{"Skip until next version"}, options: []string{"Update now", "Skip"}},
	// Signed out: only the user can sign in again.
	{marker: "Select login method"},
	{marker: "Sign in with ChatGPT"},
}

var promptWatchInterval = 5 * time.Second

func blockingPrompt(screen string) (promptRule, bool) {
	lines := strings.Split(strings.TrimRight(screen, "\n"), "\n")
	if len(lines) > 40 {
		lines = lines[len(lines)-40:]
	}
	text := strings.Join(lines, "\n")
	var cursors []string
	for _, ln := range lines {
		if t := strings.TrimSpace(ln); strings.HasPrefix(t, "❯") || strings.HasPrefix(t, "›") {
			cursors = append(cursors, t)
		}
	}
next:
	for _, p := range blockingPrompts {
		for _, m := range append([]string{p.marker}, p.more...) {
			if !strings.Contains(text, m) {
				continue next
			}
		}
		if len(p.options) == 0 {
			return p, true
		}
		for _, c := range cursors {
			for _, o := range p.options {
				if strings.Contains(c, o) {
					return p, true
				}
			}
		}
	}
	return promptRule{}, false
}

func (a *Agent) watchBlockingPrompts(session string) {
	a.watchScreen(session, tmux.CaptureScreen, tmux.SendKey)
}

// watchScreen answers a prompt with a safe answer once per appearance, and
// flags the task when a prompt needs a person or is still there after it.
func (a *Agent) watchScreen(session string, capture func(string) string, press func(session, key string) error) {
	flagged, answered := false, false
	ticker := time.NewTicker(promptWatchInterval)
	defer ticker.Stop()
	for range ticker.C {
		a.st.mu.Lock()
		current := a.st.tmuxSession
		a.st.mu.Unlock()
		if current != session {
			return
		}
		rule, found := blockingPrompt(capture(session))
		if !found {
			answered = false
			if flagged {
				flagged = false
				a.st.SetTUIBlocked(false)
				logger.Info(fmt.Sprintf("[%s] Terminal prompt answered", a.Config.Name))
			}
			continue
		}
		if rule.key != "" && !answered {
			answered = true
			if err := press(session, rule.key); err == nil {
				logger.Info(fmt.Sprintf("[%s] %q: %s", a.Config.Name, rule.marker, rule.answer))
				a.writeRunLog(fmt.Sprintf("[EVENT] event=answered prompt=%q key=%s", rule.marker, rule.key))
				continue
			}
		}
		if !flagged {
			flagged = true
			a.st.SetTUIBlocked(true)
			logger.Warn(fmt.Sprintf("[%s] Waiting on a terminal prompt (%q): answer it in the task's live terminal", a.Config.Name, rule.marker))
			a.writeRunLog(fmt.Sprintf("[EVENT] event=blocked prompt=%q", rule.marker))
		}
	}
}
