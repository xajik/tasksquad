package supervisor

import (
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/tasksquad/daemon/api"
	"github.com/tasksquad/daemon/auth"
	"github.com/tasksquad/daemon/logger"
	"github.com/tasksquad/daemon/screenshot"
	"github.com/tasksquad/daemon/tmux"
	"github.com/tasksquad/daemon/upload"
)

// maxEscalationLogLines is how many trailing lines of the supervisor log are
// appended to the escalation message so the user can see what was tried.
const maxEscalationLogLines = 150

// waitForVerdictOrKill waits for the supervisor agent to POST /hooks/supervisor
// (delivered via HandleVerdict), the session to die naturally, or the timeout.
// Returns the verdict and whether one was received.
func (s *Supervisor) waitForVerdictOrKill(taskID, sessionName string) (supervisorVerdict, bool) {
	ch := make(chan supervisorVerdict, 1)
	s.mu.Lock()
	s.verdictChans[taskID] = ch
	s.mu.Unlock()
	defer func() {
		s.mu.Lock()
		delete(s.verdictChans, taskID)
		s.mu.Unlock()
	}()

	deadline := time.NewTimer(supervisorTimeout)
	defer deadline.Stop()
	checkTicker := time.NewTicker(sessionCheckInterval)
	defer checkTicker.Stop()

	for {
		select {
		case v := <-ch:
			// Verdict delivered via /hooks/supervisor — kill session and return.
			time.Sleep(500 * time.Millisecond) // let output flush
			logKill(sessionName, tmux.KillSession(sessionName))
			return v, true

		case <-deadline.C:
			logKill(sessionName, tmux.KillSession(sessionName))
			logger.Warn(fmt.Sprintf("[supervisor] Session %s timed out after %s", sessionName, supervisorTimeout))
			return supervisorVerdict{}, false

		case <-checkTicker.C:
			if s.isCancelled(taskID) {
				// Usually gone already; covers a cancel that raced the session's start.
				logKill(sessionName, tmux.KillSession(sessionName))
				return supervisorVerdict{}, false
			}
			// Print mode: CLI process exits when done, killing the tmux session.
			if !tmux.HasSession(sessionName) {
				logger.Warn(fmt.Sprintf("[supervisor] Session %s: process exited without calling /hooks/supervisor", sessionName))
				return supervisorVerdict{}, false
			}
		}
	}
}

// cleanOrphans scans tmux for tsq-sup-* sessions that are not actively managed
// by the current daemon run (left over from previous runs or crashes) and kills them.
func (s *Supervisor) cleanOrphans() {
	out, err := exec.Command("tmux", "list-sessions", "-F", "#{session_name}").Output()
	if err != nil {
		return // tmux not running or no sessions
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
		name := strings.TrimSpace(line)
		if !strings.HasPrefix(name, "tsq-sup-") {
			continue
		}
		suffix := strings.TrimPrefix(name, "tsq-sup-")
		isActive := false
		for taskID := range s.activeForTask {
			if taskID == suffix {
				isActive = true
				break
			}
		}
		if !isActive {
			logKill(name, tmux.KillSession(name))
			logger.Info(fmt.Sprintf("[supervisor] Orphan cleanup: killed %s", name))
		}
	}
}

// appendToLog appends text to a file, ignoring errors.
func appendToLog(path, text string) {
	f, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0644)
	if err != nil {
		return
	}
	defer f.Close()
	fmt.Fprint(f, text) //nolint:errcheck
}

// maxRawOutputLines is the cap on lines posted when no tsq report was called.
const maxRawOutputLines = 50

// readSupervisorOutput extracts the CLI output section from a supervisor log
// (everything after "--- OUTPUT ---", stripped of trailing markers) and returns
// the last maxRawOutputLines lines. Returns "" if there is no output.
func readSupervisorOutput(logPath string) string {
	data, err := os.ReadFile(logPath)
	if err != nil || len(data) == 0 {
		return ""
	}
	content := string(data)
	const marker = "--- OUTPUT ---\n"
	idx := strings.LastIndex(content, marker)
	if idx < 0 {
		return ""
	}
	output := content[idx+len(marker):]
	// Strip any trailing daemon-added markers (TIMEOUT/EXIT, SUPERVISOR COMPLETE).
	if end := strings.Index(output, "\n--- SUPERVISOR"); end >= 0 {
		output = output[:end]
	}
	output = strings.TrimSpace(output)
	if len(output) < 10 {
		return ""
	}
	lines := strings.Split(output, "\n")
	if len(lines) > maxRawOutputLines {
		lines = lines[len(lines)-maxRawOutputLines:]
		output = "…\n" + strings.Join(lines, "\n")
	}
	return output
}

// readLastLines reads the last max lines of a file. Returns "" if the file is
// missing or empty.
func readLastLines(path string, max int) string {
	data, err := os.ReadFile(path)
	if err != nil || len(data) == 0 {
		return ""
	}
	lines := strings.Split(strings.TrimRight(string(data), "\n"), "\n")
	if len(lines) > max {
		lines = lines[len(lines)-max:]
	}
	return strings.Join(lines, "\n")
}

// reportToWorker posts a supervisor message to the task inbox via the daemon
// API, then attaches a fresh screenshot of the monitored agent's terminal —
// captured now, reflecting the outcome of the supervisor's work, not the
// stale snapshot taken when supervision started — so a human reviewing the
// task thread can see what happened without re-running anything. Screenshot
// capture/upload failures only log a warning; the text report has already
// posted successfully by that point and must not be affected.
func (s *Supervisor) reportToWorker(taskID, agentID, agentName, sessionID, agentTmux, body string) {
	if s.cfg == nil {
		return
	}
	token, err := auth.GetToken(s.cfg.Firebase.APIKey, s.cfg.Server.URL)
	if err != nil {
		logger.Error(fmt.Sprintf("[supervisor] Auth failed for report (task %s): %v", taskID, err))
		return
	}
	resp, err := api.Post(s.cfg, token, agentID, "/daemon/supervisor/report", map[string]any{
		"task_id": taskID,
		"body":    body,
	})
	if err != nil {
		logger.Error(fmt.Sprintf("[supervisor] Failed to post report for task %s: %v", taskID, err))
		return
	}
	logger.Info(fmt.Sprintf("[supervisor] Report posted for task %s (%d chars)", taskID, len(body)))

	msgID, _ := resp["message_id"].(string)
	if msgID == "" || sessionID == "" || agentTmux == "" {
		return
	}
	png, err := screenshot.Capture(agentTmux, 0)
	if err != nil {
		logger.Warn(fmt.Sprintf("[supervisor] Could not capture closing screenshot for task %s: %v", taskID, err))
		return
	}
	uploader := upload.NewUploader(s.cfg, token, agentID, agentName)
	if err := uploader.Attach(upload.AttachOptions{
		SessionID: sessionID,
		MessageID: msgID,
		Filename:  "supervisor-snapshot.png",
		Content:   png,
		AsImage:   true,
		MimeType:  "image/png",
	}); err != nil {
		logger.Warn(fmt.Sprintf("[supervisor] Failed to attach closing screenshot for task %s: %v", taskID, err))
		return
	}
	logger.Info(fmt.Sprintf("[supervisor] Closing screenshot attached to message %s for task %s", msgID, taskID))
}

// notifyProgress posts a minimal "running well" progress message to the task inbox.
func (s *Supervisor) notifyProgress(taskID, agentID, message string) {
	if s.cfg == nil {
		return
	}
	token, err := auth.GetToken(s.cfg.Firebase.APIKey, s.cfg.Server.URL)
	if err != nil {
		logger.Error(fmt.Sprintf("[supervisor] Auth failed for progress (task %s): %v", taskID, err))
		return
	}
	_, err = api.Post(s.cfg, token, agentID, "/daemon/supervisor/report", map[string]any{
		"task_id": taskID,
		"body":    "[Supervisor] " + message,
		"type":    "progress",
	})
	if err != nil {
		logger.Error(fmt.Sprintf("[supervisor] Failed to post progress for task %s: %v", taskID, err))
		return
	}
	logger.Info(fmt.Sprintf("[supervisor] Progress posted for task %s", taskID))
}

// escalate is called when a task has exceeded maxSupervisorFailures consecutive
// no-verdict supervisor attempts. It posts a message to the task thread so the
// user knows manual intervention is required.
func (s *Supervisor) escalate(taskID, agentID string, attempts int) {
	if s.cfg == nil {
		return
	}
	body := fmt.Sprintf(
		"[Supervisor] Task has been stuck for %d supervision cycles (~%s) with no resolution. "+
			"Manual intervention required — check `tmux ls` or restart the agent.",
		attempts, time.Duration(attempts)*inactivityTimeout,
	)
	if tail := readLastLines(SupervisorLogPath(taskID), maxEscalationLogLines); tail != "" {
		body += fmt.Sprintf("\n\nSupervisor log (last %d lines):\n```\n%s\n```", maxEscalationLogLines, tail)
	}
	token, err := auth.GetToken(s.cfg.Firebase.APIKey, s.cfg.Server.URL)
	if err != nil {
		logger.Error(fmt.Sprintf("[supervisor] Auth failed for escalation (task %s): %v", taskID, err))
		return
	}
	_, err = api.Post(s.cfg, token, agentID, "/daemon/supervisor/report", map[string]any{
		"task_id": taskID,
		"body":    body,
		"type":    "escalation",
	})
	if err != nil {
		logger.Error(fmt.Sprintf("[supervisor] Failed to post escalation for task %s: %v", taskID, err))
		return
	}
	logger.Info(fmt.Sprintf("[supervisor] Escalation posted for task %s after %d failures", taskID, attempts))
}

// logKill logs a tmux kill-session error at Debug level; nil errors are silent.
func logKill(name string, err error) {
	if err != nil {
		logger.Debug(fmt.Sprintf("[supervisor] kill-session %s: %v (may be OK if already gone)", name, err))
	}
}
