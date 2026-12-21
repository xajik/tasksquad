package agent

import (
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
	"time"

	"al.essio.dev/pkg/shellescape"
	"github.com/tasksquad/daemon/agentmode"
	"github.com/tasksquad/daemon/analytics"
	"github.com/tasksquad/daemon/auth"
	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/hookauth"
	"github.com/tasksquad/daemon/kb"
	"github.com/tasksquad/daemon/logger"
	"github.com/tasksquad/daemon/provider"
	"github.com/tasksquad/daemon/sessionauth"
	"github.com/tasksquad/daemon/tasklog"
	"github.com/tasksquad/daemon/tmux"
)

// tmux's command messages are size-limited. Expand the CLI's initial arguments
// inside the pane so the full prompt is queued by the CLI even on a trust screen.
func startTaskSession(session, directory string, environment, command, initialArgs []string) error {
	args := []string{"new-session", "-d", "-s", session, "-c", directory}
	for _, entry := range environment {
		args = append(args, "-e", entry)
	}
	args = append(args, "--")
	var launcher string
	if len(initialArgs) > 0 {
		f, err := os.CreateTemp("", "tsq-launch-*.sh")
		if err != nil {
			return err
		}
		launcher = f.Name()
		_, err = f.WriteString("rm -f -- \"$0\" || exit 1\nexec \"$@\" " + shellescape.QuoteCommand(initialArgs) + "\n")
		if closeErr := f.Close(); err == nil {
			err = closeErr
		}
		if err != nil {
			os.Remove(launcher)
			return err
		}
		args = append(args, "/bin/sh", launcher)
	}
	cmd := exec.Command(tmuxBin, append(args, command...)...)
	cmd.Env = append(os.Environ(), environment...)
	if output, err := cmd.CombinedOutput(); err != nil {
		if launcher != "" {
			os.Remove(launcher)
		}
		return fmt.Errorf("tmux new-session: %w: %s", err, strings.TrimSpace(string(output)))
	}
	return nil
}

// buildConversationPrompt constructs the prompt to send to the CLI provider.
// For a fresh task (single message), it uses that message directly.
// For a follow-up (multiple messages), it formats the full thread as a
// Human/Assistant conversation so the model has prior context.
//
// memoryRollup, when non-empty, is the team's recent-activity summary
// (server-computed from global-scope memory; see the agentic memory spec)
// and is prepended as a clearly-delimited section ahead of the usual
// subject/thread content. An empty memoryRollup leaves the prompt exactly as
// it was before this parameter existed.
func buildConversationPrompt(subject string, rawMsgs any, memoryRollup string) string {
	base := buildBasePrompt(subject, rawMsgs)
	if memoryRollup == "" {
		return base
	}
	return fmt.Sprintf("## Project memory (recent activity)\n%s\n\n---\n\n%s", memoryRollup, base)
}

// injectKBNote appends a short note about the project's git-tracked
// knowledge base (tsq/kb/, see packages/daemon/kb) when one has been
// bootstrapped, independent of memoryRollup/team Memory settings — kb.Exists
// is a purely local filesystem check scoped to this checkout, not a
// team-level feature flag, so it fires even when Memory is disabled or empty
// for the team. This is unrelated to Dreaming as a process — Dreaming only
// ever runs as a nightly background job that writes tsq/kb/ files and never
// touches a live task prompt; this note just reports whether tsq/kb/
// happens to be populated right now, regardless of what (or whether
// anything) put it there.
func injectKBNote(prompt, workDir string) string {
	if !kb.Exists(workDir) {
		return prompt
	}
	return prompt + "\n\n## Knowledge base available\n" +
		"This project has a knowledge base at tsq/kb/. Run `tsq kb search <query>` " +
		"to look up package/API details before exploring the codebase from scratch."
}

func buildBasePrompt(subject string, rawMsgs any) string {
	msgs, _ := rawMsgs.([]interface{})
	if len(msgs) == 0 {
		return subject
	}
	if len(msgs) == 1 {
		m, _ := msgs[0].(map[string]interface{})
		if body, _ := m["body"].(string); body != "" {
			return body
		}
		return subject
	}
	// Multi-turn: format as Human/Assistant turns
	var sb strings.Builder
	for _, raw := range msgs {
		m, _ := raw.(map[string]interface{})
		role, _ := m["role"].(string)
		body, _ := m["body"].(string)
		switch role {
		case "user":
			sb.WriteString("Human: ")
			sb.WriteString(body)
			sb.WriteString("\n\n")
		case "agent":
			sb.WriteString("Assistant: ")
			sb.WriteString(body)
			sb.WriteString("\n\n")
		}
	}
	return strings.TrimSpace(sb.String())
}

// readyMarkerWait is how much longer than tmux.SessionReadyWait a CLI with a
// ReadyMarker may take to show it before the prompt is typed anyway.
const readyMarkerWait = 45 * time.Second

func (a *Agent) startTask(cfg *config.Config, task map[string]any, memoryRollup string) {
	_, graphTask := task["graph"].(map[string]any)
	if graphTask {
		memoryRollup = ""
	}

	taskID, _ := task["id"].(string)
	subject, _ := task["subject"].(string)

	if err := a.st.Transition(EventTaskStarted); err != nil {
		logger.Warn(fmt.Sprintf("[%s] startTask: unexpected transition error: %v", a.Config.Name, err))
	}
	now := time.Now()
	a.st.mu.Lock()
	a.st.taskID = taskID
	a.st.startedAt = now
	a.st.pendingSteps = nil
	a.st.executedSteps = nil
	a.st.outputLines = nil
	a.st.completing = false
	a.st.notifyPosted = false
	a.st.hookMessage = ""
	a.st.lastActivityAt = now
	a.st.transcriptPath = ""
	a.st.lastTmuxCapturePath = ""
	a.st.cliSessionID = ""
	a.st.startedVia = ""
	a.st.resumed = false
	a.st.pipeTurnEnded = false
	a.st.pipeTurnTranscript = ""
	a.st.tuiBlocked = false
	a.st.typedTurns = 0
	a.st.typedSkills = nil
	a.st.mu.Unlock()

	logger.Lifecycle(fmt.Sprintf("[%s] event=started task_id=%s subject=%q", a.Config.Name, taskID, subject))
	logger.Info(fmt.Sprintf("[%s] Starting task %s: \"%s\"", a.Config.Name, taskID, subject))

	// Open a per-task log file for the full run output.
	runLog, err := logger.CreateRunLog(a.Config.Name, taskID)
	if err != nil {
		logger.Warn(fmt.Sprintf("[%s] Could not create run log: %v", a.Config.Name, err))
	} else {
		fmt.Fprintf(runLog, "# TaskSquad run log\n# agent=%s  task_id=%s  subject=%s\n# started=%s\n\n",
			a.Config.Name, taskID, subject, time.Now().Format(time.RFC3339))
		a.st.mu.Lock()
		a.st.runLog = runLog
		a.st.lastLogPath = runLog.Name()
		a.st.mu.Unlock()
	}

	// Open session on the server.
	sessResp, err := a.post(cfg, "/daemon/session/open", map[string]any{
		"daemon_device": config.DeviceID(),
		"task_id":       taskID,
	})
	if err != nil {
		logger.Error(fmt.Sprintf("[%s] Session open failed: %v", a.Config.Name, err))
		analytics.Track("task_spawn_failed", map[string]interface{}{
			"task_id":    taskID,
			"agent_name": a.Config.Name,
			"error":      "session_open_failed",
		})
		a.st.mu.Lock()
		if a.st.runLog != nil {
			a.st.runLog.Close()
			a.st.runLog = nil
		}
		a.st.taskID = ""
		a.st.mu.Unlock()
		a.st.Transition(EventSpawnFailed) //nolint:errcheck
		return
	}

	sessionID, _ := sessResp["session_id"].(string)
	a.st.mu.Lock()
	a.st.sessionID = sessionID
	a.st.mu.Unlock()

	// Dial the terminal relay DO so raw PTY bytes stream to the portal in real-time.
	if token, err := auth.GetToken(cfg.Firebase.APIKey, cfg.Server.URL); err == nil {
		a.st.mu.Lock()
		agentID := a.st.agentID
		a.st.mu.Unlock()
		a.resetStatus()
		a.relayConn = dialTerminalRelay(cfg, token, agentID, sessionID)
	}

	// Open per-task JSONL record.
	tlog, tlErr := tasklog.Open(taskID)
	if tlErr != nil {
		logger.Warn(fmt.Sprintf("[%s] Could not open task log: %v", a.Config.Name, tlErr))
	} else {
		a.st.mu.Lock()
		a.st.taskLog = tlog
		logPath := a.st.lastLogPath
		agentID := a.st.agentID
		a.st.mu.Unlock()
		tlog.Write(tasklog.EventTaskStart{ //nolint:errcheck
			Type:      "task_start",
			TaskID:    taskID,
			Agent:     a.Config.Name,
			AgentID:   agentID,
			SessionID: sessionID,
			Subject:   subject,
			LogPath:   logPath,
			Ts:        tasklog.Now(),
		})
		if msgs, ok := task["messages"].([]interface{}); ok {
			for _, raw := range msgs {
				m, _ := raw.(map[string]interface{})
				role, _ := m["role"].(string)
				body, _ := m["body"].(string)
				tlog.Write(tasklog.EventMessage{ //nolint:errcheck
					Type: "message",
					Role: role,
					Body: body,
					Ts:   tasklog.Now(),
				})
			}
		}
	}

	// Let the provider write any hook/config files it needs.
	if err := provider.SetupForTask(a.prov, a.Config.WorkDir, cfg.Hooks.Port, a.Config.ID, taskID); err != nil {
		logger.Warn(fmt.Sprintf("[%s] Provider setup warning: %v", a.Config.Name, err))
	}

	// Build prompt from the full conversation history. Any inbound image
	// attachments are downloaded and written into the agent's working
	// directory first, so the prompt can reference them by local path.
	msgs, _ := task["messages"].([]interface{})
	msgs = materializeInboundImages(cfg, a.Config.ID, a.Config.WorkDir, msgs)
	// A resumed CLI session already holds the thread, memory and KB note, so
	// it only gets what it hasn't seen.
	resumeID := a.resumeTarget(task)
	var prompt string
	if resumeID != "" {
		prompt = buildResumePrompt(msgs)
		a.st.mu.Lock()
		a.st.resumed = true
		tlog := a.st.taskLog
		a.st.mu.Unlock()
		logger.Lifecycle(fmt.Sprintf("[%s] event=resuming task_id=%s provider=%s cli_session=%s", a.Config.Name, taskID, a.prov.Name(), resumeID))
		a.writeRunLog(fmt.Sprintf("[EVENT] event=resuming cli_session=%s", resumeID))
		if tlog != nil {
			tlog.Write(tasklog.EventResume{Type: "resume", Provider: a.prov.Name(), CLISessionID: resumeID, Ts: tasklog.Now()}) //nolint:errcheck
		}
	} else {
		prompt = buildConversationPrompt(subject, msgs, memoryRollup)
		if !graphTask {
			prompt = injectKBNote(prompt, a.Config.WorkDir)
		}
	}
	// Claude Code runs graph roles as their published sub-agent (--agent); every other CLI, or a
	// work directory without the sub-agent, gets the same identity as plain text in the prompt.
	subAgent := graphAgentArgs(a.prov, task, a.Config.WorkDir)
	if graphTask && subAgent == nil && resumeID == "" {
		if identity := graphIdentityText(task, a.Config.WorkDir); identity != "" {
			prompt = "Identity:\n" + identity + "\n\n" + prompt
		}
	}
	a.st.mu.Lock()
	a.st.lastPrompt = prompt
	a.st.mu.Unlock()
	a.recordTyped(prompt)

	// Spawn the command.
	parts := strings.Fields(a.Config.Command)
	extraArgs := a.prov.ExtraArgs()
	// Hook config scoped to this exact invocation (e.g. Claude Code's
	// --settings flag) — takes precedence over Setup()'s workDir-shared file
	// so an unrelated process in the same directory can't fire this task's
	// hooks. See provider.Provider.SetupArgs.
	extraArgs = append(extraArgs, a.prov.SetupArgs(cfg.Hooks.Port, a.Config.ID, taskID)...)
	if p, ok := a.prov.(interface{ WorkDirArgs(string) []string }); ok {
		extraArgs = append(extraArgs, p.WorkDirArgs(a.Config.WorkDir)...)
	}
	if subAgent != nil {
		extraArgs = append(extraArgs, subAgent...)
		logger.Info(fmt.Sprintf("[%s] graph task %s runs as sub-agent %s", a.Config.Name, taskID, subAgent[1]))
	}
	stdinData := a.prov.Stdin(provider.FormatPrompt(a.prov, prompt))
	var args []string
	if stdinData != "" {
		args = append(parts[1:], extraArgs...)
	} else {
		args = append(append(parts[1:], extraArgs...), "-p", prompt)
	}
	if resumeID != "" {
		args = a.prov.(provider.Resumer).ResumeArgs(args, resumeID)
	}
	var initialArgs []string
	if initial, ok := a.prov.(interface{ InitialPromptArgs(string) []string }); ok {
		initialArgs = initial.InitialPromptArgs(provider.FormatPrompt(a.prov, prompt))
	}
	cmd := exec.Command(parts[0], args...)
	cmd.Dir = a.Config.WorkDir

	// TSQ_TASK_ID lets the agent invoke `tsq attach --task "$TSQ_TASK_ID" <path>`
	// (see the tsq-attach-image system skill) without the task ID ever needing
	// to appear in the prompt text itself.
	provEnv := append(a.prov.Env(cfg.Hooks.Port), fmt.Sprintf("TSQ_TASK_ID=%s", taskID), "TSQ_AGENT_ID="+a.Config.ID)
	provEnv = append(provEnv, hookauth.Env(cfg.Hooks.Port)...)
	// TSQ_AGENT_TOKEN is this process's own identity for `tsq note|skill|memory`
	// (hooks /agent/*): bound to this agent and task, revoked when it ends.
	if token, err := sessionauth.Default().Mint(a.Config.ID, taskID, sessionID); err != nil {
		logger.Warn(fmt.Sprintf("[%s] agent session token unavailable: %v", a.Config.Name, err))
	} else {
		provEnv = append(provEnv, sessionauth.EnvVar+"="+token, fmt.Sprintf("%s=%d", sessionauth.PortEnvVar, cfg.Hooks.Port))
	}
	if len(provEnv) > 0 {
		cmd.Env = append(os.Environ(), provEnv...)
	} else {
		cmd.Env = os.Environ()
	}

	outputDone := make(chan struct{})
	a.st.mu.Lock()
	a.st.outputDone = outputDone
	a.st.mu.Unlock()

	var outputReader io.Reader
	usingTmux := false

	if reason := provider.RetiredCommand(a.Config.Command); reason != "" {
		logger.Error(fmt.Sprintf("[%s] %s", a.Config.Name, reason))
		a.SetHookMessage("Task could not start: " + reason)
		close(outputDone)
		a.complete(cfg, string(agentmode.StatusCrashed))
		return
	}

	// ── tmux path (required for stdin-based providers) ────────────────────────
	if stdinData != "" {
		if _, err := exec.LookPath(tmuxBin); err != nil {
			logger.Error(fmt.Sprintf("[%s] tmux is required but not found — cannot start task", a.Config.Name))
			a.SetHookMessage("Task could not start: tmux is required but was not found in the daemon's PATH.")
			close(outputDone)
			a.complete(cfg, string(agentmode.StatusCrashed))
			return
		}

		sessionName := fmt.Sprintf("tsq-%s", sessionID)
		fifoPath := fmt.Sprintf("/tmp/tsq-%s.fifo", sessionID)
		os.Remove(fifoPath)

		if err := mkfifo(fifoPath, 0644); err != nil {
			logger.Error(fmt.Sprintf("[%s] mkfifo failed: %v — cannot start task", a.Config.Name, err))
			close(outputDone)
			a.complete(cfg, string(agentmode.StatusCrashed))
			return
		}

		if err := startTaskSession(sessionName, a.Config.WorkDir, provEnv, cmd.Args, initialArgs); err != nil {
			logger.Error(fmt.Sprintf("[%s] tmux launch failed: %v", a.Config.Name, err))
			a.SetHookMessage(fmt.Sprintf("Task could not start: %v", err))
			os.Remove(fifoPath)
			close(outputDone)
			a.complete(cfg, string(agentmode.StatusCrashed))
			return
		}

		a.st.mu.Lock()
		a.st.tmuxSession = sessionName
		a.st.fifoPath = fifoPath
		a.st.mu.Unlock()

		fifoCh := make(chan *os.File, 1)
		go func() {
			f, err := os.Open(fifoPath)
			if err != nil {
				return
			}
			fifoCh <- f
		}()

		exec.Command(tmuxBin, "pipe-pane", "-t", sessionName, "cat > "+fifoPath).Run() //nolint:errcheck

		if len(initialArgs) == 0 {
			tmux.WaitForReady()
			if p, ok := a.prov.(interface{ ReadyMarker() string }); ok {
				tmux.WaitForScreen(sessionName, p.ReadyMarker(), readyMarkerWait)
			}
			tmux.SendPrompt(sessionName, stdinData) //nolint:errcheck
		}

		logger.Info(fmt.Sprintf("[%s] tmux session started — attach: tmux attach-session -t %s", a.Config.Name, sessionName))
		go a.watchBlockingPrompts(sessionName, time.Now())

		if a.relayConn != nil {
			// Forward browser keystrokes/resizes from the task's live terminal
			// into this tmux session, mirroring what portal.go already does
			// for Portals — the relay/worker/frontend already carry these
			// frames end-to-end. Typing is allowed at any time, mid-turn included:
			// the user drives the CLI directly, so Esc or Ctrl-C interrupts it.
			go handleRelayInput(a.relayConn, sessionName,
				func(msgs []any) { a.onRelayMessages(cfg, msgs) })
		}

		select {
		case f := <-fifoCh:
			outputReader = f
			usingTmux = true
		case <-time.After(5 * time.Second):
			logger.Error(fmt.Sprintf("[%s] FIFO open timed out — cannot start task", a.Config.Name))
			exec.Command(tmuxBin, "kill-session", "-t", sessionName).Run() //nolint:errcheck
			os.Remove(fifoPath)
			a.st.mu.Lock()
			a.st.tmuxSession = ""
			a.st.fifoPath = ""
			a.st.mu.Unlock()
			close(outputDone)
			a.complete(cfg, string(agentmode.StatusCrashed))
			return
		}
	} else {
		// Non-interactive providers use a regular stdout pipe.
		newProcessGroup(cmd)
		stdout, serr := cmd.StdoutPipe()
		if serr != nil {
			logger.Error(fmt.Sprintf("[%s] StdoutPipe error: %v", a.Config.Name, serr))
			close(outputDone)
			a.complete(cfg, string(agentmode.StatusCrashed))
			return
		}
		stderr, _ := cmd.StderrPipe()
		if serr = cmd.Start(); serr != nil {
			logger.Error(fmt.Sprintf("[%s] Spawn failed: %v", a.Config.Name, serr))
			// Surface the reason in the thread — otherwise the task just fails
			// with an empty reply (e.g. the CLI isn't in launchd's PATH).
			a.SetHookMessage(fmt.Sprintf("Task could not start: %v", serr))
			close(outputDone)
			a.complete(cfg, string(agentmode.StatusCrashed))
			return
		}
		go io.Copy(io.Discard, stderr)
		outputReader = stdout
	}

	a.st.mu.Lock()
	if !usingTmux {
		a.st.proc = cmd
	}
	agentID := a.st.agentID
	a.st.mu.Unlock()

	via := "pipe"
	if usingTmux {
		via = "tmux"
		sessionSuffix := sessionID
		if len(sessionSuffix) > 8 {
			sessionSuffix = sessionSuffix[:8]
		}
		logger.Lifecycle(fmt.Sprintf("[%s] event=running task_id=%s via=tmux session=tsq-%s", a.Config.Name, taskID, sessionSuffix))
		a.writeRunLog("[EVENT] event=running via=tmux")
	} else {
		logger.Lifecycle(fmt.Sprintf("[%s] event=running task_id=%s via=pipe pid=%d", a.Config.Name, taskID, cmd.Process.Pid))
		a.writeRunLog(fmt.Sprintf("[EVENT] event=running via=pipe pid=%d", cmd.Process.Pid))
	}
	analytics.Track("task_started", map[string]interface{}{
		"task_id":    taskID,
		"agent_name": a.Config.Name,
		"provider":   a.Provider(),
		"via":        via,
	})

	go func() {
		a.streamOutput(cfg, agentID, outputReader)
		close(outputDone)
	}()

	if usingTmux {
		<-outputDone
		if a.prov.UsesHooks() {
			// The CLI exited without a Stop/close. If it was only waiting for
			// the user (or was a resume that never got going), keep the task
			// open: the next reply re-spawns it, resuming when possible.
			if detach, resumeFailed := a.st.detachReason(); detach {
				a.detach(cfg, resumeFailed)
				return
			}
			a.complete(cfg, string(agentmode.StatusCrashed))
		} else {
			a.complete(cfg, "")
		}
		return
	}

	// ── PTY / pipe path: wait for process exit ────────────────────────────────
	code := 0
	if err := cmd.Wait(); err != nil {
		if exitErr, ok := err.(*exec.ExitError); ok {
			code = exitErr.ExitCode()
		}
	}

	a.st.mu.Lock()
	if pw := a.st.stdinWrite; pw != nil {
		pw.Close()
		a.st.stdinWrite = nil
	}
	a.st.mu.Unlock()

	logger.Info(fmt.Sprintf("[%s] Process exited (code %d)", a.Config.Name, code))
	logger.Lifecycle(fmt.Sprintf("[%s] event=exit code=%d task_id=%s", a.Config.Name, code, taskID))
	a.writeRunLog(fmt.Sprintf("[EVENT] event=exit code=%d", code))

	if code == 0 && a.finishPipeTurn(cfg) {
		return
	}
	// A resumed one-shot run that never reported a turn (e.g. Pi declining a
	// session from another directory) failed to resume: replay the thread.
	if detach, resumeFailed := a.st.detachReason(); detach && resumeFailed {
		a.detach(cfg, true)
		return
	}
	status := string(agentmode.StatusClosed)
	if code != 0 {
		status = string(agentmode.StatusCrashed)
	}
	a.complete(cfg, status)
}

// EndPipeTurn implements hooks.Agent: a pipe provider (Pi) finished a turn.
func (a *Agent) EndPipeTurn(hookMessage, transcriptPath string) {
	a.st.mu.Lock()
	defer a.st.mu.Unlock()
	if a.st.mode != ModeRunning || a.st.completing {
		return
	}
	a.st.hookMessage = hookMessage
	a.st.pipeTurnEnded = true
	a.st.pipeTurnTranscript = transcriptPath
}

// finishPipeTurn handles a pipe provider that exited cleanly after reporting
// its turn: it posts the reply (the task goes to waiting_input, or is closed
// when auto_close is set) and detaches, so the agent is free and the user's
// next reply re-spawns the CLI on the same session (`pi --session <id>`).
// Returns false when no turn was reported, leaving the exit status to decide.
func (a *Agent) finishPipeTurn(cfg *config.Config) bool {
	a.st.mu.Lock()
	ended, transcript, msg := a.st.pipeTurnEnded, a.st.pipeTurnTranscript, a.st.hookMessage
	sessionID, taskID, startedAt := a.st.sessionID, a.st.taskID, a.st.startedAt
	a.st.hookMessage = ""
	a.st.mu.Unlock()
	if !ended {
		return false
	}
	a.StopAndPause(cfg, msg, transcript)
	a.postSessionReport(cfg, sessionID, taskID, startedAt, transcript)
	if a.st.ModeValue() == ModeWaitingInput {
		a.detach(cfg, false)
	} else if a.relayConn != nil { // auto-closed by the server
		a.relayConn.Close()
		a.relayConn = nil
	}
	return true
}

// resumeTarget returns the provider CLI session to reopen for task, or "" to
// start a fresh process. The server hands back the session this task's hooks
// reported on an earlier spawn; it is used only when this agent's provider can
// resume and the session is in the CLI's local store (it isn't after a switch
// of machine or provider, or once the CLI has pruned it).
func (a *Agent) resumeTarget(task map[string]any) string {
	if _, graphTask := task["graph"].(map[string]any); graphTask {
		return ""
	}

	r, _ := task["resume"].(map[string]any)
	if r == nil {
		return ""
	}
	prov, _ := r["provider"].(string)
	id, _ := r["session_id"].(string)
	res, ok := a.prov.(provider.Resumer)
	if !ok || prov != a.prov.Name() || !provider.ValidResumeID(id) {
		return ""
	}
	if !res.CanResume(a.Config.Command, a.Config.WorkDir, id) {
		logger.Info(fmt.Sprintf("[%s] CLI session %s not found locally — replaying the thread instead of resuming", a.Config.Name, id))
		return ""
	}
	return id
}

// resumeInterruptedPrompt is sent to a resumed CLI session when there is no
// unanswered user message, i.e. the previous process died mid-turn.
const resumeInterruptedPrompt = "Your previous session was interrupted before you finished. Continue the task where you left off."

// buildResumePrompt returns what a resumed CLI session has not seen yet: the
// user messages after the last agent message.
func buildResumePrompt(rawMsgs []interface{}) string {
	var pending []string
	for _, raw := range rawMsgs {
		m, _ := raw.(map[string]interface{})
		role, _ := m["role"].(string)
		body, _ := m["body"].(string)
		switch role {
		case "agent":
			pending = pending[:0]
		case "user":
			if body = strings.TrimSpace(body); body != "" {
				pending = append(pending, body)
			}
		}
	}
	if len(pending) == 0 {
		return resumeInterruptedPrompt
	}
	return strings.Join(pending, "\n\n")
}
