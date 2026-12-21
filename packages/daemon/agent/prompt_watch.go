package agent

import (
	"fmt"
	"strings"
	"time"

	"github.com/tasksquad/daemon/logger"
	"github.com/tasksquad/daemon/tmux"
)

// blockingPrompts are screens on which a CLI waits for a person before it does
// anything else. Nobody answers them in an unattended run, so the task would
// look busy forever: report them as a terminal prompt, which the portal shows
// as "Agent is waiting on a terminal prompt" with the live terminal to answer it.
var blockingPrompts = []string{
	"Hooks need review", // Codex: a new or changed hook must be trusted first
	"Do you trust",      // Codex, Claude Code and agy: an untrusted folder
}

var promptWatchInterval = 5 * time.Second

// blockingPrompt returns the blocking prompt shown on screen, or "".
func blockingPrompt(screen string) string {
	for _, p := range blockingPrompts {
		if strings.Contains(screen, p) {
			return p
		}
	}
	return ""
}

// watchBlockingPrompts flags the task while its tmux session shows a blocking
// prompt and clears the flag once the prompt is gone. It stops when the
// session ends. It clears only a flag it set itself, never one a hook set.
func (a *Agent) watchBlockingPrompts(session string) {
	a.watchScreen(session, tmux.CaptureScreen)
}

func (a *Agent) watchScreen(session string, capture func(string) string) {
	flagged := false
	ticker := time.NewTicker(promptWatchInterval)
	defer ticker.Stop()
	for range ticker.C {
		a.st.mu.Lock()
		current := a.st.tmuxSession
		a.st.mu.Unlock()
		if current != session {
			return
		}
		prompt := blockingPrompt(capture(session))
		switch {
		case prompt != "" && !flagged:
			flagged = true
			a.st.SetTUIBlocked(true)
			logger.Warn(fmt.Sprintf("[%s] Waiting on a terminal prompt (%q): answer it in the task's live terminal", a.Config.Name, prompt))
			a.writeRunLog(fmt.Sprintf("[EVENT] event=blocked prompt=%q", prompt))
		case prompt == "" && flagged:
			flagged = false
			a.st.SetTUIBlocked(false)
			logger.Info(fmt.Sprintf("[%s] Terminal prompt answered", a.Config.Name))
		}
	}
}
