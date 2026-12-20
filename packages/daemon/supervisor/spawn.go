package supervisor

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"al.essio.dev/pkg/shellescape"
	"github.com/tasksquad/daemon/analytics"
	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/logger"
	"github.com/tasksquad/daemon/provider"
	"github.com/tasksquad/daemon/screenshot"
	"github.com/tasksquad/daemon/tmux"
	"github.com/tasksquad/daemon/util"
)

// safeIDRe accepts only ULID-style identifiers (alphanumeric, up to 32 chars).
// This prevents shell injection when IDs are embedded in command strings.
var safeIDRe = regexp.MustCompile(`^[A-Za-z0-9_-]{1,32}$`)

// ansiEscape matches ANSI/VT100 escape sequences produced by terminal UIs.
var ansiEscape = regexp.MustCompile(`\x1b(\[[0-9;?]*[A-Za-z]|\][^\x07]*(\x07|\x1b\\)|\(B|[0-9A-Za-z])`)

// cleanLine strips ANSI escape sequences and handles carriage returns (\r).
func cleanLine(s string) string {
	if i := strings.LastIndex(s, "\r"); i >= 0 {
		s = s[i+1:]
	}
	return strings.TrimRight(ansiEscape.ReplaceAllString(s, ""), " \t")
}

// resolveSupervisorCLI resolves the binary path and full command from SupervisorConfig.
// Returns ("", "") if the command is empty or the binary cannot be found in PATH.
func resolveSupervisorCLI(scfg *config.SupervisorConfig) (cli, fullCmd string) {
	parts := strings.Fields(scfg.Command)
	if len(parts) == 0 {
		logger.Warn("[supervisor] supervisor.command is empty — supervisor disabled")
		return "", ""
	}
	p, err := exec.LookPath(parts[0])
	if err != nil {
		logger.Warn(fmt.Sprintf("[supervisor] supervisor CLI %q not found in PATH — supervisor disabled", parts[0]))
		return "", ""
	}
	logger.Info(fmt.Sprintf("[supervisor] Using supervisor command: %s", scfg.Command))
	return p, scfg.Command
}

// spawn starts a supervisor tmux session for the given stuck task.
func (s *Supervisor) spawn(a MonitoredAgent, taskID string) {
	defer func() {
		s.mu.Lock()
		delete(s.activeForTask, taskID)
		delete(s.cancelled, taskID)
		s.mu.Unlock()
	}()

	// Guard against shell injection: taskID must match the safe allowlist.
	if !safeIDRe.MatchString(taskID) {
		logger.Error(fmt.Sprintf("[supervisor] Rejecting unsafe taskID %q — contains disallowed characters", taskID))
		return
	}

	sessionName := "tsq-sup-" + taskID
	workDir := config.DefaultDir() // ~/.tasksquad — direct access to all logs
	agentWorkDir := a.WorkDir()
	agentTmux := a.TmuxSession()
	agentID := a.AgentID()
	logPath := a.LastLogPath()
	troubleshootPath := troubleshootingFile(agentWorkDir)
	supLog := SupervisorLogPath(taskID)

	if err := os.MkdirAll(filepath.Dir(supLog), 0755); err != nil {
		logger.Error(fmt.Sprintf("[supervisor] Failed to create log dir: %v", err))
		return
	}

	snapshot, snapshotIsImage := captureSnapshot(agentTmux, supLog, taskID)
	contextBlock := buildContextBlock(a.Name(), taskID, agentTmux, logPath, troubleshootPath, snapshot, snapshotIsImage)

	header := fmt.Sprintf(
		"# TaskSquad Supervisor Log\n# agent=%s  task_id=%s\n# started=%s\n\n--- CONTEXT ---\n%s\n\n--- OUTPUT ---\n",
		a.Name(), taskID, time.Now().Format(time.RFC3339), contextBlock,
	)
	os.WriteFile(supLog, []byte(header), 0644) //nolint:errcheck

	tmpF, err := os.CreateTemp("", "tsq-sup-*.prompt")
	if err != nil {
		logger.Error(fmt.Sprintf("[supervisor] Failed to create temp prompt file: %v", err))
		return
	}
	promptFile := tmpF.Name()
	if _, err := tmpF.WriteString(provider.FormatPrompt(provider.Detect(s.fullCmd, ""), contextBlock)); err != nil {
		tmpF.Close()
		os.Remove(promptFile) //nolint:errcheck
		logger.Error(fmt.Sprintf("[supervisor] Failed to write prompt file: %v", err))
		return
	}
	tmpF.Close()

	if s.isCancelled(taskID) {
		os.Remove(promptFile) //nolint:errcheck
		logger.Info(fmt.Sprintf("[supervisor] Agent finished before session %s started", sessionName))
		return
	}
	shellCmd := printModeCmd(s.cli, s.fullCmd, promptFile, supLog, s.daemonBinDir)
	err = exec.Command("tmux", "new-session", "-d", "-s", sessionName,
		"-c", workDir, "sh", "-c", shellCmd).Run()
	if err != nil {
		logger.Error(fmt.Sprintf("[supervisor] Failed to start tmux session %s: %v", sessionName, err))
		return
	}
	logger.Info(fmt.Sprintf("[supervisor] Session %s started for task %s — attach: tmux attach-session -t %s",
		sessionName, taskID, sessionName))

	verdict, verdictFound := s.waitForVerdictOrKill(taskID, sessionName)

	os.Remove(promptFile) //nolint:errcheck

	// The agent finished on its own: the killed CLI's last words ("This operation
	// was aborted") say nothing about the task.
	if !verdictFound && s.isCancelled(taskID) {
		appendToLog(supLog, fmt.Sprintf("\n--- SUPERVISOR CANCELLED: %s ---\n", time.Now().Format(time.RFC3339)))
		logger.Info(fmt.Sprintf("[supervisor] Session %s cancelled", sessionName))
		return
	}

	if !verdictFound {
		appendToLog(supLog, fmt.Sprintf("\n--- SUPERVISOR TIMEOUT/EXIT: %s ---\n", time.Now().Format(time.RFC3339)))
		s.mu.Lock()
		s.failCount[taskID]++
		count := s.failCount[taskID]
		s.mu.Unlock()
		logger.Warn(fmt.Sprintf("[supervisor] Session %s ended without verdict (attempt %d/%d)", sessionName, count, maxSupervisorFailures))
		analytics.Track("supervisor_timeout", map[string]interface{}{
			"task_id":       taskID,
			"attempt_count": count,
		})
		// Fall back to posting the raw CLI output so the task thread reflects what
		// the supervisor actually did, even when tsq report was not called.
		if output := readSupervisorOutput(supLog); output != "" {
			go s.reportToWorker(taskID, agentID, a.Name(), a.SessionID(), agentTmux, output)
		}
		if count >= maxSupervisorFailures {
			s.mu.Lock()
			s.failCount[taskID] = 0
			s.mu.Unlock()
			logger.Error(fmt.Sprintf("[supervisor] Task %s: %d consecutive failures — escalating", taskID, count))
			analytics.Track("supervisor_escalated", map[string]interface{}{
				"task_id":  taskID,
				"failures": count,
			})
			go s.escalate(taskID, agentID, count)
		}
		return
	}

	appendToLog(supLog, fmt.Sprintf("\n--- SUPERVISOR COMPLETE: %s ---\n", time.Now().Format(time.RFC3339)))
	s.mu.Lock()
	s.failCount[taskID] = 0
	s.mu.Unlock()
	logger.Info(fmt.Sprintf("[supervisor] Session %s complete for task %s (status=%s)", sessionName, taskID, verdict.Status))
	analytics.Track("supervisor_verdict", map[string]interface{}{
		"task_id": taskID,
		"verdict": string(verdict.Status),
	})

	report := fmt.Sprintf("[Supervisor] %s\nStatus: %s\nFound: %s\nAction: %s",
		verdict.Summary, verdict.Status, verdict.Found, verdict.Action)

	if verdict.Status == VerdictWorkingFine {
		go s.notifyProgress(taskID, agentID, "Task is running well — picked up and in progress")
	} else {
		go s.reportToWorker(taskID, agentID, a.Name(), a.SessionID(), agentTmux, report)
	}
}

// captureTmuxPane returns the last n lines of a tmux pane's scrollback.
func captureTmuxPane(session string, lines int) string {
	if session == "" {
		return ""
	}
	return tmux.CapturePane(session, lines)
}

// captureSnapshot renders the agent's tmux pane to a PNG screenshot next to
// the supervisor log, returning its path for the context block. If
// screenshot capture fails for any reason, it falls back to the plain-text
// pane capture so a rendering bug never leaves the supervisor with zero
// context.
func captureSnapshot(session, supLog, taskID string) (content string, isImage bool) {
	if session == "" {
		return "", false
	}
	png, err := screenshot.Capture(session, 0)
	if err != nil {
		logger.Warn(fmt.Sprintf("[supervisor] Screenshot capture failed, falling back to text: %v", err))
		return cleanLine(captureTmuxPane(session, 50)), false
	}
	snapshotPath := filepath.Join(filepath.Dir(supLog), taskID+"-snapshot.png")
	if err := os.WriteFile(snapshotPath, png, 0644); err != nil {
		logger.Warn(fmt.Sprintf("[supervisor] Failed to write screenshot, falling back to text: %v", err))
		return cleanLine(captureTmuxPane(session, 50)), false
	}
	return snapshotPath, true
}

// buildContextBlock returns the initial message sent to the supervisor CLI.
func buildContextBlock(agentName, taskID, tmuxSession, logPath, troubleshootingPath, snapshot string, snapshotIsImage bool) string {
	sessionID := "(none — session may have crashed)"
	if tmuxSession != "" {
		sessionID = tmuxSession
	}
	logSection := "(no run log available)"
	if logPath != "" {
		logSection = logPath
	}
	snapshotLabel := "Terminal snapshot (last 50 lines captured at supervisor start):"
	snapshotSection := "(session not available)"
	if snapshot != "" {
		if snapshotIsImage {
			snapshotLabel = "Terminal screenshot (captured at supervisor start):"
			snapshotSection = fmt.Sprintf(
				"View this image with your Read tool to see the terminal's actual colors and layout:\n%s",
				snapshot,
			)
		} else {
			snapshotSection = snapshot
		}
	}

	return fmt.Sprintf(
		`You are a TaskSquad Supervisor. The agent below has been in "running" state for over 10 minutes with no activity.

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
CONTEXT
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
Agent:        %q
Task ID:      %s
tmux session: %s
Run log:      %s
Past fixes:   %s
Hooks port:   7374

%s
────────────────────────────────────────────────────────
%s
────────────────────────────────────────────────────────

Known blocking patterns (check these first):
- Rate limit: "Usage limit reached for <model>. Access resets at HH:MM"
  followed by "● 1. Keep trying   2. Stop" → send "2" to stop gracefully.
- Claude "❯ Result?" prompt → send "done" to complete the current turn.

Load /tsq-supervisor and follow its instructions to perform the health check.

━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
MANDATORY FINAL STEP — do not skip this
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
You MUST call tsq report as the very last action, regardless of outcome:

  tsq report --task %s --status <status> --summary "<one line>"

  status values: resolved | working_fine | cannot_help
  - resolved     → you took action and unblocked the agent
  - working_fine → agent is healthy, nothing to do
  - cannot_help  → you inspected but could not unblock

The daemon uses this call to know you are finished. If you exit without
calling tsq report, the session is counted as a failure.`,
		agentName, taskID, sessionID, logSection, troubleshootingPath, snapshotLabel, snapshotSection, taskID,
	)
}

// SupervisorLogPath returns the per-task supervisor log path.
func SupervisorLogPath(taskID string) string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".tasksquad", "logs", "supervisor", taskID+".log")
}

// troubleshootingFile returns the per-project troubleshooting notes path.
func troubleshootingFile(workDir string) string {
	home, _ := os.UserHomeDir()
	project := util.Sanitize(filepath.Base(workDir))
	if project == "" || project == "." {
		project = "default"
	}
	dir := filepath.Join(home, ".tasksquad", "projects", project)
	os.MkdirAll(dir, 0755) //nolint:errcheck
	return filepath.Join(dir, "troubleshooting.md")
}

// printModeCmd builds a shell command that runs the CLI in print mode,
// piping the prompt from promptFile and appending output to logFile.
// No fallback curl is used — the supervisor skill is responsible for always
// calling `tsq report`. If the CLI exits without a report, spawn() treats it
// as a no-verdict attempt and increments the failure counter silently.
func printModeCmd(cli, fullCmd, promptFile, logFile, daemonBinDir string) string {
	base := filepath.Base(cli)
	pathPrefix := ""
	if daemonBinDir != "" {
		pathPrefix = fmt.Sprintf("PATH=%s:$PATH ", daemonBinDir)
	}
	if base == "codex" {
		prefix := ""
		if daemonBinDir != "" {
			prefix = "PATH=" + shellescape.Quote(daemonBinDir) + ":$PATH "
		}
		return fmt.Sprintf("%s%s exec -c notify=[] --sandbox workspace-write - < %s >> %s 2>&1", prefix, fullCmd, shellescape.Quote(promptFile), shellescape.Quote(logFile))
	}
	if base == "agy" {
		// agy takes the prompt as -p's value, not from stdin.
		return fmt.Sprintf(`%s%s -p "$(cat %s)" >> %s 2>&1 < /dev/null`,
			pathPrefix, fullCmd, shellescape.Quote(promptFile), shellescape.Quote(logFile))
	}
	if strings.HasPrefix(base, "claude") {
		return fmt.Sprintf(`%scat %s | %s -p --dangerously-skip-permissions >> %s 2>&1`,
			pathPrefix, promptFile, cli, logFile)
	}
	return fmt.Sprintf(`%scat %s | %s >> %s 2>&1`, pathPrefix, promptFile, fullCmd, logFile)
}
