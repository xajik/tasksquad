package agent

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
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
	signIn  bool // only the user can get past it: the task fails at once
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
	{marker: "Select login method", signIn: true},
	{marker: "Sign in with ChatGPT", signIn: true},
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

// The startup gate. A spawn has started once the CLI shows it took its
// prompt: a hook for this task or, for Codex (which gets no hooks), its session
// file for the work dir. Until then a sign-in screen fails the task at once,
// and so does running out of time, instead of a task that never moves.
var (
	// startupDeadline is how long a CLI may take to start on its own.
	startupDeadline = 2 * time.Minute
	// answerDeadline replaces it once the user was asked to answer a prompt.
	answerDeadline = 10 * time.Minute
)

// startSignals are the providers that always report a start. Others are not gated.
var startSignals = map[string]bool{"claude-code": true, "codex": true, "agy": true, "opencode": true, "claw": true}

func (a *Agent) watchBlockingPrompts(session string, spawned time.Time) {
	a.watchScreen(session, spawned, tmux.CaptureScreen, tmux.SendKey, func(string) { tmux.KillSession(session) }) //nolint:errcheck
}

// startedVia returns how the CLI was seen to start since spawned, or "".
func (a *Agent) startedVia(spawned time.Time) string {
	if via := a.st.StartedVia(); via != "" {
		return via
	}
	if a.prov.Name() == "codex" {
		if path := codexSessionSince(a.Config.WorkDir, spawned); path != "" {
			via := "Codex session " + filepath.Base(path)
			a.st.MarkStarted(via)
			return via
		}
	}
	return ""
}

// watchScreen answers a prompt with a safe answer once per appearance, flags
// the task when a prompt needs a person or is still there after it, and holds
// the startup gate. stop ends the CLI when the task can't start.
func (a *Agent) watchScreen(session string, spawned time.Time, capture func(string) string, press func(session, key string) error, stop func(session string)) {
	flagged, answered, started := false, false, !startSignals[a.prov.Name()]
	ticker := time.NewTicker(promptWatchInterval)
	defer ticker.Stop()
	for range ticker.C {
		a.st.mu.Lock()
		current := a.st.tmuxSession
		a.st.mu.Unlock()
		if current != session {
			return
		}
		screen := capture(session)
		rule, found := blockingPrompt(screen)
		if !started {
			if via := a.startedVia(spawned); via != "" {
				started = true
				logger.Info(fmt.Sprintf("[%s] Started (%s) after %s", a.Config.Name, via, time.Since(spawned).Round(time.Second)))
				a.writeRunLog(fmt.Sprintf("[EVENT] event=started via=%q", via))
			} else if reason := a.startFailure(rule, found, flagged, screen, time.Since(spawned)); reason != "" {
				logger.Error(fmt.Sprintf("[%s] Task could not start: %s", a.Config.Name, reason))
				a.writeRunLog(fmt.Sprintf("[EVENT] event=start_failed reason=%q", reason))
				a.SetHookMessage("Task could not start: " + reason)
				stop(session)
				return
			}
		}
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

// startFailure says why a CLI that hasn't started yet never will, or "".
func (a *Agent) startFailure(rule promptRule, found, flagged bool, screen string, waited time.Duration) string {
	cli := a.prov.Name()
	switch {
	case found && rule.signIn:
		return fmt.Sprintf("%s is signed out (%q is on screen). Sign in to it on this machine, then send the task again.", cli, rule.marker)
	case flagged && waited > answerDeadline:
		return fmt.Sprintf("%s stopped at %q and nobody answered it within %s. Answer it once in a terminal on this machine, then send the task again.", cli, rule.marker, answerDeadline)
	case !flagged && waited > startupDeadline:
		return fmt.Sprintf("%s did not take the prompt within %s.%s", cli, startupDeadline, lastLines(screen, 6))
	}
	return ""
}

// lastLines quotes the end of the screen, so the failure shows what the CLI showed.
func lastLines(screen string, n int) string {
	var lines []string
	for _, ln := range strings.Split(screen, "\n") {
		if t := strings.TrimRight(ln, " \t"); strings.TrimSpace(t) != "" {
			lines = append(lines, t)
		}
	}
	if len(lines) == 0 {
		return ""
	}
	if len(lines) > n {
		lines = lines[len(lines)-n:]
	}
	text := strings.Join(lines, "\n")
	if len(text) > 600 {
		text = text[len(text)-600:]
	}
	return " Its screen ended with:\n" + text
}

// codexSessionSince returns a Codex session file for workDir written since
// spawned. Codex writes it when it takes its first prompt. Only today's and the
// spawn day's folders are read (sessions/YYYY/MM/DD).
func codexSessionSince(workDir string, spawned time.Time) string {
	home := os.Getenv("CODEX_HOME")
	if home == "" {
		h, err := os.UserHomeDir()
		if err != nil {
			return ""
		}
		home = filepath.Join(h, ".codex")
	}
	want := cleanDir(workDir)
	since := spawned.Add(-2 * time.Second)
	seen := map[string]bool{}
	for _, day := range []time.Time{spawned, time.Now()} {
		dir := filepath.Join(home, "sessions", day.Format("2006"), day.Format("01"), day.Format("02"))
		if seen[dir] {
			continue
		}
		seen[dir] = true
		entries, _ := os.ReadDir(dir)
		for _, e := range entries {
			name := e.Name()
			if !strings.HasPrefix(name, "rollout-") || !strings.HasSuffix(name, ".jsonl") {
				continue
			}
			info, err := e.Info()
			if err != nil || info.ModTime().Before(since) {
				continue
			}
			path := filepath.Join(dir, name)
			if codexSessionCwd(path) == want {
				return path
			}
		}
	}
	return ""
}

// codexSessionCwd reads the cwd from a Codex session file's first line.
func codexSessionCwd(path string) string {
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	// The first line can carry the full base instructions.
	scanner := bufio.NewScanner(f)
	scanner.Buffer(make([]byte, 1<<20), 16<<20)
	if !scanner.Scan() {
		return ""
	}
	line := scanner.Bytes()
	var meta struct {
		Type    string `json:"type"`
		Payload struct {
			Cwd string `json:"cwd"`
		} `json:"payload"`
	}
	if json.Unmarshal(line, &meta) != nil || meta.Type != "session_meta" {
		return ""
	}
	return cleanDir(meta.Payload.Cwd)
}

func cleanDir(dir string) string {
	if dir == "" {
		return ""
	}
	if real, err := filepath.EvalSymlinks(dir); err == nil {
		return real
	}
	return filepath.Clean(dir)
}
