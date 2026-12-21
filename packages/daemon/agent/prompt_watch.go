package agent

import (
	"fmt"
	"strings"
	"time"

	"github.com/tasksquad/daemon/logger"
	"github.com/tasksquad/daemon/tmux"
)

// promptRule is a terminal prompt that stops a task before its first turn.
// key, when set, is the one answer that is always safe to give unattended;
// any other prompt is left to a person and shown to the user.
type promptRule struct {
	marker string
	key    string
	answer string
}

var blockingPrompts = []promptRule{
	// Codex: a new or changed hook must be trusted first. Esc is "Continue
	// without trusting": the task starts and the hooks don't run. Trusting them
	// unattended would run hooks a task or a cloned repo wrote itself.
	{"Hooks need review", "Escape", "continued without trusting the new hooks; they won't run"},
	// Claude Code: a CLAUDE.md imports files from outside the project. Esc
	// disables those imports; the task starts without them.
	{"Allow external CLAUDE.md file imports?", "Escape", "disabled imports from outside the project"},
	// Codex and Claude Code: an untrusted folder. Codex is trusted per run
	// (Codex.WorkDirArgs); Claude Code's trust is set up with the machine.
	{"Trust this folder?", "", ""},
	{"Do you trust", "", ""}, // older Codex, Claude Code and agy
	// Claude Code in bypass mode, until skipDangerousModePermissionPrompt is set.
	{"running in Bypass Permissions mode", "", ""},
}

var promptWatchInterval = 5 * time.Second

func blockingPrompt(screen string) (promptRule, bool) {
	for _, p := range blockingPrompts {
		if strings.Contains(screen, p.marker) {
			return p, true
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
