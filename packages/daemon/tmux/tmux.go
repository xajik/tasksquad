package tmux

import (
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"
)

const tmuxBin = "tmux"

// sessionPrefix is prepended to short session-name arguments (e.g. a bare
// taskID) so they resolve to the daemon's tmux naming convention.
const sessionPrefix = "tsq-"

// NormalizeSessionName resolves a user-supplied session argument to a full
// tmux session name. Arguments already prefixed with "tsq-" are returned
// as-is; otherwise the first 8 characters are taken and prefixed, matching
// the daemon's `tsq-<first8CharsOfTaskID>` session naming convention.
func NormalizeSessionName(arg string) string {
	if strings.HasPrefix(arg, sessionPrefix) {
		return arg
	}
	suffix := arg
	if len(suffix) > 8 {
		suffix = suffix[:8]
	}
	return sessionPrefix + suffix
}

// SessionReadyWait is how long to wait after starting a tmux session before
// sending the initial prompt. CLI tools (Claude Code, Claw, etc.) need time
// to initialise their TUI before they can accept keyboard input.
const SessionReadyWait = 15 * time.Second

// SubmitWait is how long to wait between sending prompt text and sending Enter.
// Two separate send-keys calls are required — merging them causes Claude's TUI
// to miss the Enter keystroke.
const SubmitWait = 2 * time.Second

// WaitForReady sleeps SessionReadyWait to let a freshly started tmux session
// fully initialise before any input is sent.
func WaitForReady() {
	time.Sleep(SessionReadyWait)
}

// WaitForScreen returns once marker is on the session's screen, or after limit,
// or when the session is gone.
func WaitForScreen(session, marker string, limit time.Duration) {
	for deadline := time.Now().Add(limit); time.Now().Before(deadline) && HasSession(session); {
		if strings.Contains(CaptureScreen(session), marker) {
			return
		}
		time.Sleep(500 * time.Millisecond)
	}
}

// SendKeys sends text to a tmux session, waits SubmitWait, then sends Enter
// (C-m) as a separate call. Use for single-line prompts or keypress replies.
func SendKeys(session, text string) error {
	if err := exec.Command(tmuxBin, "send-keys", "-t", session, text).Run(); err != nil {
		return err
	}
	time.Sleep(SubmitWait)
	return exec.Command(tmuxBin, "send-keys", "-t", session, "C-m").Run()
}

// PastePromptFile loads a file into a named tmux buffer, pastes it into the
// session (avoiding shell-quoting issues with multi-line text), waits
// SubmitWait, then sends Enter. Call WaitForReady() before this.
func PastePromptFile(session, bufName, promptFile string) error {
	if err := exec.Command(tmuxBin, "load-buffer", "-b", bufName, promptFile).Run(); err != nil {
		return err
	}
	if err := exec.Command(tmuxBin, "paste-buffer", "-p", "-b", bufName, "-t", session).Run(); err != nil {
		return err
	}
	time.Sleep(SubmitWait)
	return exec.Command(tmuxBin, "send-keys", "-t", session, "C-m").Run()
}

// MaxKeysPrompt is the longest single-line prompt typed with send-keys. Longer
// or multi-line prompts (graph tasks are multi-KB YAML) are truncated or
// submitted line by line when typed, so they go through a paste buffer.
const MaxKeysPrompt = 800

// SendPrompt delivers a prompt to a session: typed for short single-line text,
// pasted through a tmux buffer otherwise.
func SendPrompt(session, text string) error {
	if len(text) <= MaxKeysPrompt && !strings.ContainsAny(text, "\r\n") {
		return SendKeys(session, text)
	}
	f, err := os.CreateTemp("", "tsq-prompt-*.txt")
	if err != nil {
		return err
	}
	path := f.Name()
	defer os.Remove(path)
	_, werr := f.WriteString(text)
	if cerr := f.Close(); werr == nil {
		werr = cerr
	}
	if werr != nil {
		return werr
	}
	buf := "tsq-" + strings.TrimPrefix(session, "tsq-")
	defer DeleteBuffer(buf)
	return PastePromptFile(session, buf, path)
}

// DeleteBuffer removes a named tmux buffer.
func DeleteBuffer(bufName string) {
	exec.Command(tmuxBin, "delete-buffer", "-b", bufName).Run() //nolint:errcheck
}

// HasSession reports whether a tmux session with the given name currently exists.
func HasSession(name string) bool {
	return exec.Command(tmuxBin, "has-session", "-t", name).Run() == nil
}

// KillSession terminates a tmux session by name.
// Returns an error if tmux reports failure; callers may ignore "not found" errors.
func KillSession(name string) error {
	return exec.Command(tmuxBin, "kill-session", "-t", name).Run()
}

// KillAllSessions ends every session TaskSquad started (tasks, portals, supervisors,
// dreams), and no other tmux session of the user. It returns the names it ended.
func KillAllSessions() []string {
	out, err := exec.Command(tmuxBin, "list-sessions", "-F", "#{session_name}").Output()
	if err != nil {
		return nil // no tmux, or no server running
	}
	var killed []string
	for _, name := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		if strings.HasPrefix(name, sessionPrefix) && KillSession("="+name) == nil {
			killed = append(killed, name)
		}
	}
	return killed
}

// CapturePane returns the last n lines of visible output from a tmux session.
// Returns an empty string if the session does not exist or capture fails.
func CapturePane(session string, lines int) string {
	out, err := exec.Command(tmuxBin, "capture-pane", "-t", session, "-p",
		"-S", fmt.Sprintf("-%d", lines)).Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

// CaptureScreen returns what a tmux session shows now, without scrollback.
// Returns an empty string if the session does not exist or capture fails.
func CaptureScreen(session string) string {
	out, err := exec.Command(tmuxBin, "capture-pane", "-t", session, "-p").Output()
	if err != nil {
		return ""
	}
	return string(out)
}

// SendKey presses one named key (e.g. "Escape") in a tmux session.
func SendKey(session, key string) error {
	return exec.Command(tmuxBin, "send-keys", "-t", session, key).Run()
}

// SendEnter sends a bare Enter (C-m) to a tmux session without any preceding text.
// Use for arrow-key menus or empty-input confirms.
func SendEnter(session string) error {
	return exec.Command(tmuxBin, "send-keys", "-t", session, "C-m").Run()
}
