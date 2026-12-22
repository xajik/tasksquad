package agent

import (
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/tasksquad/daemon/agentmode"
	"github.com/tasksquad/daemon/analytics"
	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/logger"
	"github.com/tasksquad/daemon/sessionauth"
	"github.com/tasksquad/daemon/tasklog"
)

// complete finalises the current task. Safe to call from both the hook handler
// and the process-exit path — the completing flag prevents double execution.
func (a *Agent) complete(cfg *config.Config, status string) {
	a.st.mu.Lock()
	if a.st.completing || a.st.sessionID == "" {
		a.st.mu.Unlock()
		return
	}
	a.st.completing = true
	sessionID := a.st.sessionID
	agentID := a.st.agentID
	taskID := a.st.taskID
	pw := a.st.stdinWrite
	a.st.stdinWrite = nil
	pid := processPID(a.st.proc)
	runLog := a.st.runLog
	a.st.runLog = nil
	outputDone := a.st.outputDone
	sess := a.st.tmuxSession
	fifo := a.st.fifoPath
	transcriptPath := a.st.transcriptPath
	a.st.tmuxSession = ""
	a.st.fifoPath = ""
	a.st.transcriptPath = ""
	a.st.mu.Unlock()

	a.internalComplete(cfg, status, sessionID, agentID, taskID, pw, pid, runLog, outputDone, sess, fifo, transcriptPath, false)
}

func (a *Agent) captureTerminalState(sess string) (content string, path string) {
	if sess == "" || tmuxBin == "" {
		return "", ""
	}
	out, err := exec.Command(tmuxBin, "capture-pane", "-t", sess, "-p", "-S", "-").Output()
	if err == nil {
		result := strings.TrimSpace(string(out))
		logger.Info(fmt.Sprintf("[%s] Captured %d chars from tmux scrollback", a.Config.Name, len(result)))

		fallbackPath := filepath.Join(config.DefaultDir(), "tasks", filepath.Base(sess)+".capture.txt")
		if writeErr := os.WriteFile(fallbackPath, []byte(result), 0600); writeErr == nil {
			logger.Debug(fmt.Sprintf("[%s] Wrote tmux capture to %s", a.Config.Name, fallbackPath))
			return result, fallbackPath
		} else {
			logger.Warn(fmt.Sprintf("[%s] Failed to write tmux capture file: %v", a.Config.Name, writeErr))
		}
		return result, ""
	}
	logger.Warn(fmt.Sprintf("[%s] tmux capture-pane failed: %v", a.Config.Name, err))
	return "", ""
}

// closeProcessResources ends the task's process. A pipe provider (pid > 0)
// gets until its output drains to exit on its own; a cancelled task, or one
// whose output is still held open after the wait (by the provider or a tool it
// spawned), has its whole process group terminated.
func (a *Agent) closeProcessResources(status, sess, fifo string, pw io.WriteCloser, pid int, outputDone chan struct{}) {
	if sess != "" {
		for {
			if exec.Command(tmuxBin, "kill-session", "-t", "="+sess).Run() == nil {
				break
			}
			if exec.Command(tmuxBin, "has-session", "-t", "="+sess).Run() != nil {
				break
			}
			logger.Warn(fmt.Sprintf("[%s] Waiting for tmux session %s to terminate", a.Config.Name, sess))
			time.Sleep(time.Second)
		}
	} else if pw != nil {
		pw.Close()
	}
	if pid > 0 && status == string(agentmode.StatusCancelled) {
		terminateProcessGroup(pid)
	}

	if outputDone != nil {
		select {
		case <-outputDone:
		case <-time.After(15 * time.Second):
			logger.Warn(fmt.Sprintf("[%s] Timed out waiting for stdout drain", a.Config.Name))
			if pid > 0 {
				terminateProcessGroup(pid)
				select {
				case <-outputDone:
				case <-time.After(5 * time.Second):
				}
			}
		}
	}

	if fifo != "" {
		os.Remove(fifo)
	}
}

func (a *Agent) emitLifecycleEvent(status, taskID string, runLog *os.File, tmuxCapture string) {
	if status == string(agentmode.StatusClosed) {
		logger.Lifecycle(fmt.Sprintf("[%s] event=success task_id=%s", a.Config.Name, taskID))
		if runLog != nil {
			fmt.Fprintf(runLog, "\n[EVENT] event=success\n# ended=%s\n", time.Now().Format(time.RFC3339))
		}
	} else {
		logger.Lifecycle(fmt.Sprintf("[%s] event=failure task_id=%s status=%s", a.Config.Name, taskID, status))
		if runLog != nil {
			fmt.Fprintf(runLog, "\n[EVENT] event=failure status=%s\n# ended=%s\n", status, time.Now().Format(time.RFC3339))
		}
	}
	if runLog != nil && tmuxCapture != "" {
		fmt.Fprintf(runLog, "\n# --- terminal scrollback ---\n%s\n", tmuxCapture)
	}
	if runLog != nil {
		runLog.Close()
	}
}

func (a *Agent) postSessionClose(cfg *config.Config, sessionID, agentID, status, finalText string) map[string]any {
	resp, err := a.post(cfg, "/daemon/session/close", map[string]any{
		"session_id": sessionID,
		"agent_id":   agentID,
		"status":     status,
		"final_text": finalText,
	})
	if err != nil {
		logger.Error(fmt.Sprintf("[%s] Session close error: %v", a.Config.Name, err))
		return nil
	}
	logger.Debug(fmt.Sprintf("[%s] Session close response: %v", a.Config.Name, resp))
	return resp
}

func (a *Agent) uploadTaskArtifacts(cfg *config.Config, sessionID, msgID, logContent, tmuxCapture, transcriptPath string) {
	go a.uploadAndAttachLog(cfg, sessionID, logContent)

	if msgID != "" {
		// Prioritize transcript.jsonl (rich JSONL data), fallback to transcript.txt (plain tmux capture)
		if transcriptPath != "" {
			go a.uploadAndAttach(cfg, sessionID, msgID, "transcript.jsonl", transcriptPath)
		} else if tmuxCapture != "" {
			go a.uploadAndAttachContent(cfg, sessionID, msgID, "transcript.txt", []byte(tmuxCapture))
		}
	}
}

func (a *Agent) internalComplete(cfg *config.Config, status, sessionID, agentID, taskID string, pw io.WriteCloser, pid int, runLog *os.File, outputDone chan struct{}, sess, fifo, transcriptPath string, wasLearning bool) {
	logger.Info(fmt.Sprintf("[%s] internalComplete called — status=%q taskID=%s transcriptPath=%q", a.Config.Name, status, taskID, transcriptPath))
	if status == "" {
		status = string(agentmode.StatusClosed)
	}

	a.st.mu.Lock()
	if a.st.cleanupTimer != nil {
		a.st.cleanupTimer.Stop()
		a.st.cleanupTimer = nil
	}
	startedAt := a.st.startedAt
	a.st.mu.Unlock()

	tmuxCapture, tmuxCapturePath := a.captureTerminalState(sess)

	// Store tmux capture path in state for potential stale hook fallback
	a.st.mu.Lock()
	a.st.lastTmuxCapturePath = tmuxCapturePath
	a.st.mu.Unlock()

	a.closeProcessResources(status, sess, fifo, pw, pid, outputDone)
	a.revokeAgentToken(taskID)

	// Close terminal relay after output is fully drained.
	if a.relayConn != nil {
		a.relayConn.Close()
		a.relayConn = nil
	}

	a.st.mu.Lock()
	lines := append([]string(nil), a.st.outputLines...)
	a.st.mu.Unlock()

	logger.Info(fmt.Sprintf("[%s] Completing task %s — status=%s", a.Config.Name, taskID, status))

	a.emitLifecycleEvent(status, taskID, runLog, tmuxCapture)

	durationSecs := 0.0
	if !startedAt.IsZero() {
		durationSecs = time.Since(startedAt).Seconds()
	}
	switch status {
	case string(agentmode.StatusClosed):
		analytics.Track("task_completed", map[string]interface{}{
			"task_id":       taskID,
			"agent_name":    a.Config.Name,
			"provider":      a.Provider(),
			"duration_secs": durationSecs,
		})
	case string(agentmode.StatusCrashed):
		analytics.Track("task_failed", map[string]interface{}{
			"task_id":       taskID,
			"agent_name":    a.Config.Name,
			"provider":      a.Provider(),
			"duration_secs": durationSecs,
		})
	case string(agentmode.StatusCancelled):
		analytics.Track("task_cancelled", map[string]interface{}{
			"task_id":       taskID,
			"agent_name":    a.Config.Name,
			"duration_secs": durationSecs,
		})
	}

	a.st.mu.Lock()
	hookMsg := a.st.hookMessage
	a.st.hookMessage = ""
	a.st.mu.Unlock()

	finalText := a.extractFinalText(hookMsg, transcriptPath, tmuxCapture, lines, wasLearning)

	closeResp := a.postSessionClose(cfg, sessionID, agentID, status, finalText)

	msgID := ""
	if closeResp != nil {
		msgID, _ = closeResp["message_id"].(string)
	}

	logContent := strings.Join(lines, "\n")
	if tmuxCapture != "" {
		logContent = tmuxCapture
	}
	a.uploadTaskArtifacts(cfg, sessionID, msgID, logContent, tmuxCapture, transcriptPath)
	a.postSessionReport(cfg, sessionID, taskID, startedAt, transcriptPath)

	a.st.mu.Lock()
	tlog := a.st.taskLog
	a.st.taskLog = nil
	a.st.mu.Unlock()
	if tlog != nil {
		r2LogKey := ""
		if closeResp != nil {
			r2LogKey, _ = closeResp["r2_log_key"].(string)
		}
		tlog.Write(tasklog.EventTaskEnd{ //nolint:errcheck
			Type:      "task_end",
			Status:    status,
			FinalText: finalText,
			R2LogKey:  r2LogKey,
			Ts:        tasklog.Now(),
		})
		tlog.Close()
	}

	a.st.mu.Lock()
	a.st.mode = ModeIdle
	a.st.sessionID = ""
	a.st.outputLines = nil
	a.st.outputDone = nil
	a.st.proc = nil
	a.st.completing = false
	a.st.mu.Unlock()
}

// processPID is the pipe provider's pid, or 0 on the tmux path.
func processPID(cmd *exec.Cmd) int {
	if cmd == nil || cmd.Process == nil {
		return 0
	}
	return cmd.Process.Pid
}

// detach ends this spawn of the task without finishing the task: the CLI went
// away while waiting for the user, or a resumed CLI never got going
// (resumeFailed). Unlike complete it posts no reply and does not fail the task.
// The server keeps the task open (pending when a user message is unanswered,
// else waiting_input) and the next spawn resumes the CLI session it reported,
// or replays the thread when resumeFailed made the server drop that session.
func (a *Agent) detach(cfg *config.Config, resumeFailed bool) {
	a.st.mu.Lock()
	if a.st.completing || a.st.sessionID == "" {
		a.st.mu.Unlock()
		return
	}
	a.st.completing = true
	sessionID := a.st.sessionID
	agentID := a.st.agentID
	taskID := a.st.taskID
	pw := a.st.stdinWrite
	a.st.stdinWrite = nil
	runLog := a.st.runLog
	a.st.runLog = nil
	outputDone := a.st.outputDone
	sess := a.st.tmuxSession
	fifo := a.st.fifoPath
	a.st.tmuxSession = ""
	a.st.fifoPath = ""
	a.st.transcriptPath = ""
	lines := append([]string(nil), a.st.outputLines...)
	a.st.mu.Unlock()

	a.closeProcessResources(string(agentmode.StatusDetached), sess, fifo, pw, 0, outputDone)
	a.revokeAgentToken(taskID)
	if a.relayConn != nil {
		a.relayConn.Close()
		a.relayConn = nil
	}

	reason := "exited_waiting_for_input"
	if resumeFailed {
		reason = "resume_failed"
	}
	logger.Info(fmt.Sprintf("[%s] CLI process ended without finishing task %s (%s) — detaching; the next reply re-spawns it", a.Config.Name, taskID, reason))
	logger.Lifecycle(fmt.Sprintf("[%s] event=detached task_id=%s reason=%s", a.Config.Name, taskID, reason))
	if runLog != nil {
		fmt.Fprintf(runLog, "\n[EVENT] event=detached reason=%s\n# ended=%s\n", reason, time.Now().Format(time.RFC3339))
		runLog.Close()
	}
	analytics.Track("task_detached", map[string]interface{}{
		"task_id":    taskID,
		"agent_name": a.Config.Name,
		"provider":   a.Provider(),
		"reason":     reason,
	})

	if _, err := a.post(cfg, "/daemon/session/close", map[string]any{
		"session_id":    sessionID,
		"agent_id":      agentID,
		"status":        string(agentmode.StatusDetached),
		"resume_failed": resumeFailed,
	}); err != nil {
		logger.Error(fmt.Sprintf("[%s] Session detach error: %v", a.Config.Name, err))
	}
	if len(lines) > 0 {
		go a.uploadAndAttachLog(cfg, sessionID, strings.Join(lines, "\n"))
	}

	a.st.mu.Lock()
	tlog := a.st.taskLog
	a.st.taskLog = nil
	a.st.mu.Unlock()
	if tlog != nil {
		tlog.Write(tasklog.EventTaskEnd{Type: "task_end", Status: string(agentmode.StatusDetached), Ts: tasklog.Now()}) //nolint:errcheck
		tlog.Close()
	}

	a.st.mu.Lock()
	a.st.mode = ModeIdle
	a.st.sessionID = ""
	a.st.cliSessionID = ""
	a.st.resumed = false
	a.st.outputLines = nil
	a.st.outputDone = nil
	a.st.proc = nil
	a.st.notifyPosted = false
	a.st.completing = false
	a.st.mu.Unlock()
}

// revokeAgentToken ends the TSQ_AGENT_TOKEN of the process that ran taskID, so
// `tsq note|skill|memory` stop working the moment that process is gone.
func (a *Agent) revokeAgentToken(taskID string) {
	sessionauth.Default().RevokeTask(a.Config.ID, taskID)
}
