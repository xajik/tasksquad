package hooks

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
	"sync"
	"time"

	hookadapter "github.com/tasksquad/daemon/adapter"
	"github.com/tasksquad/daemon/agentmode"
	"github.com/tasksquad/daemon/analytics"
	"github.com/tasksquad/daemon/api"
	"github.com/tasksquad/daemon/auth"
	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/logger"
	"github.com/tasksquad/daemon/metrics"
)

// unsafeCharsRe matches non-printable and control characters (except tab, LF, CR).
// Used to strip potentially dangerous characters from supervisor verdict fields
// before they are stored or displayed in the portal.
var unsafeCharsRe = regexp.MustCompile(`[^\x09\x0A\x0D\x20-\x7E]`)

// hookServer holds the shared state needed by every hook handler.
type codexTaskTurns struct {
	agentID  string
	taskID   string
	threadID string
	seen     map[string]bool
}

type hookServer struct {
	codexMu    sync.Mutex
	codexTurns map[string]*codexTaskTurns
	cfg        *config.Config
	agents     []Agent
	reporter   SupervisorReporter
	ctrl       Poller // nil-safe; used to force an immediate heartbeat poll
}

// handleStop handles POST /hooks/stop.
// Dispatches to Complete (on failure or learning) or StopAndPause (normal turn end).
func (s *hookServer) handleStop(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	logger.Info(fmt.Sprintf("[hooks] ★ POST /hooks/stop from %s body: %s", r.RemoteAddr, string(body)))

	agentID := r.URL.Query().Get("agent")
	taskIDParam := r.URL.Query().Get("task_id")
	provider := r.URL.Query().Get("provider")
	isFailure := r.URL.Query().Get("failure") == "true"

	adpt := hookadapter.For(provider)
	ev, err := adpt.ParseStop(body, isFailure)
	if err != nil {
		logger.Error(fmt.Sprintf("[hooks] Failed to parse Stop hook (provider=%s): %v", provider, err))
	}
	if ev.Ignore {
		logger.Debug(fmt.Sprintf("[hooks] Stop ignored: the main turn is not over (provider=%s session=%s)", provider, ev.SessionID))
		writeJSON(w, http.StatusOK, map[string]string{"status": "ignored"})
		return
	}
	if isFailure {
		logger.Warn(fmt.Sprintf("[hooks] StopFailure received: agent=%s task_id=%s error_type=%s", agentID, taskIDParam, ev.Reason))
	}
	if provider == "opencode" && ev.TranscriptPath == "" {
		logger.Warn("[hooks] OpenCode stop missing transcript_path - will fallback to tmux capture")
	}

	logger.Info(fmt.Sprintf("[hooks] Stop received: provider=%s stop_reason=%s transcript_path=%s",
		provider, ev.Reason, ev.TranscriptPath))

	if isFailure {
		analytics.Track("task_stop_failure", map[string]interface{}{
			"task_id":  taskIDParam,
			"provider": provider,
		})
	} else {
		analytics.Track("task_stop_received", map[string]interface{}{
			"task_id":  taskIDParam,
			"provider": provider,
		})
	}

	found := findAndDispatch(s.runtimes(), agentID, taskIDParam, func(a Agent) {
		if !a.PinCLISessionID(ev.SessionID) && strictSessionPin(provider) {
			logger.Warn(fmt.Sprintf("[hooks] Stop hook session_id=%q does not match agent %s's pinned CLI session for task_id=%q — ignoring (likely an unrelated process sharing this agent's hook URL)",
				ev.SessionID, a.Name(), taskIDParam))
			return
		}
		switch agentmode.Mode(a.GetMode()) {
		case agentmode.ModeLearning:
			logger.Debug(fmt.Sprintf("[hooks] Advancing close step for agent %s", a.Name()))
			go a.AdvanceCloseStep(s.cfg)
		case agentmode.ModeRunning, agentmode.ModeWaitingInput:
			if ev.IsFailure {
				logger.Debug(fmt.Sprintf("[hooks] Dispatching Complete(crashed) to agent %s", a.Name()))
				// Carry the provider's error text (e.g. PI's "API key not valid")
				// into the thread instead of closing the task with an empty reply.
				a.SetHookMessage(ev.HookMessage)
				go a.Complete(s.cfg, string(agentmode.StatusCrashed), ev.TranscriptPath)
			} else if provider == "pi" && ev.HookMessage == "" {
				// PI fires agent_end even when the model call failed (e.g. invalid
				// API key) — with no assistant text. Completing here as "closed"
				// would beat the pipe-exit path and hide the non-zero exit code, so
				// let the exit path pick closed vs crashed instead.
				logger.Debug(fmt.Sprintf("[hooks] PI stop with no message for agent %s — deferring to process exit", a.Name()))
			} else if provider == "pi" {
				// PI's process exits immediately after agent_end fires, so the turn
				// is only recorded here (synchronously, before this response lets
				// Pi exit); the pipe-exit path posts the reply and keeps the task
				// open for a follow-up that resumes the Pi session.
				logger.Debug(fmt.Sprintf("[hooks] Recording PI turn end for agent %s", a.Name()))
				a.EndPipeTurn(ev.HookMessage, ev.TranscriptPath)
			} else {
				logger.Debug(fmt.Sprintf("[hooks] Dispatching StopAndPause to agent %s", a.Name()))
				go a.StopAndPause(s.cfg, ev.HookMessage, ev.TranscriptPath)
			}
		}
	})
	if !found {
		logger.Warn(fmt.Sprintf("[hooks] Stop received but no matching active agent found (agent=%q task_id=%q)", agentID, taskIDParam))
	}

	if s.reporter != nil && taskIDParam != "" {
		s.reporter.CancelForTask(taskIDParam)
	}

	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// handleNotification handles POST /hooks/notification.
// Fires when the CLI is waiting for user input.
func (s *hookServer) handleNotification(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	logger.Info(fmt.Sprintf("[hooks] ★ POST /hooks/notification from %s body: %s", r.RemoteAddr, string(body)))

	agentID := r.URL.Query().Get("agent")
	taskIDParam := r.URL.Query().Get("task_id")
	provider := r.URL.Query().Get("provider")

	nev, err := hookadapter.For(provider).ParseNotification(body)
	if err != nil {
		logger.Error(fmt.Sprintf("[hooks] Failed to parse Notification hook (provider=%s): %v", provider, err))
	}
	if provider == "opencode" {
		logger.Debug(fmt.Sprintf("[hooks] OpenCode notification parsed: msg=%q transcript_path=%q", nev.Message, nev.TranscriptPath))
		if nev.TranscriptPath == "" {
			logger.Warn("[hooks] OpenCode notification missing transcript_path - message may not be captured correctly")
		}
	}

	msg := nev.Message
	if msg == "" {
		msg = "Waiting for your input"
	}
	logger.Info(fmt.Sprintf("[hooks] Notification received: provider=%s msg=%q transcript_path=%s",
		provider, msg, nev.TranscriptPath))

	found := findAndDispatch(s.runtimes(), agentID, taskIDParam, func(a Agent) {
		if !a.PinCLISessionID(nev.SessionID) && strictSessionPin(provider) {
			logger.Warn(fmt.Sprintf("[hooks] Notification session_id=%q does not match agent %s's pinned CLI session for task_id=%q — ignoring",
				nev.SessionID, a.Name(), taskIDParam))
			return
		}
		if agentmode.Mode(a.GetMode()) == agentmode.ModeRunning {
			logger.Debug(fmt.Sprintf("[hooks] Dispatching SetWaitingInput to agent %s", a.Name()))
			go a.SetWaitingInput(s.cfg, msg, nev.TranscriptPath)
		}
	})
	if !found {
		logger.Warn(fmt.Sprintf("[hooks] Notification received but no matching active agent (agent=%q task_id=%q modes: %s)", agentID, taskIDParam, getAgentModes(s.runtimes())))
	}

	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// handleAfterAgent handles POST /hooks/after_agent.
// For CLIs that report each model turn (no bundled one does); streams per-turn responses.
func (s *hookServer) handleAfterAgent(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	logger.Debug(fmt.Sprintf("[hooks] POST /hooks/after_agent from %s raw body: %s", r.RemoteAddr, string(body)))

	agentID := r.URL.Query().Get("agent")
	taskIDParam := r.URL.Query().Get("task_id")
	provider := r.URL.Query().Get("provider")

	aev, err := hookadapter.For(provider).ParseAfterAgent(body)
	if err != nil {
		logger.Error(fmt.Sprintf("[hooks] Failed to parse AfterAgent hook (provider=%s): %v", provider, err))
	}

	logger.Info(fmt.Sprintf("[hooks] AfterAgent received: provider=%s transcript_path=%s prompt_response_len=%d",
		provider, aev.TranscriptPath, len(aev.PromptResponse)))

	found := findAndDispatch(s.runtimes(), agentID, taskIDParam, func(a Agent) {
		mode := agentmode.Mode(a.GetMode())
		if mode == agentmode.ModeRunning || mode == agentmode.ModeWaitingInput {
			logger.Debug(fmt.Sprintf("[hooks] Dispatching PushIntermediateResponse to agent %s (AfterAgent)", a.Name()))
			go a.PushIntermediateResponse(s.cfg, aev.PromptResponse, aev.TranscriptPath)
		}
	})
	if !found {
		logger.Debug(fmt.Sprintf("[hooks] AfterAgent ignored: agent %q task_id=%q not in 'running' state", agentID, taskIDParam))
	}

	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// handleTUIBlocked handles POST /hooks/tui-blocked — a PreToolUse
// (state=on) / PostToolUse (state=off) hook pair scoped to tools that
// present a blocking interactive TUI menu (e.g. AskUserQuestion; see
// provider/claudecode.go for the matcher list). Gates whether the live
// terminal's raw keystrokes are forwarded into the tmux session.
//
// Deliberately responds with the same plain {"status":"ok"} body every
// other fire-and-forget hook here returns — a decision-bearing PreToolUse
// response could otherwise affect whether the tool call proceeds.
func (s *hookServer) handleTUIBlocked(w http.ResponseWriter, r *http.Request) {
	agentID := r.URL.Query().Get("agent")
	taskIDParam := r.URL.Query().Get("task_id")
	blocked := r.URL.Query().Get("state") == "on"

	found := findAndDispatch(s.runtimes(), agentID, taskIDParam, func(a Agent) {
		logger.Info(fmt.Sprintf("[hooks] tui-blocked: agent=%s task_id=%s blocked=%v", a.Name(), taskIDParam, blocked))
		a.SetTUIBlocked(blocked)
	})
	if !found {
		logger.Debug(fmt.Sprintf("[hooks] tui-blocked ignored: no matching agent (agent=%q task_id=%q)", agentID, taskIDParam))
	}
	if s.ctrl != nil {
		s.ctrl.ForcePoll()
	}

	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// handleOpenCode handles POST /hooks/opencode.
// Receives generic lifecycle events from the OpenCode plugin (currently log-only).
// handleEvent feeds a lifecycle hook into the task's analytics collector.
// It's observational only: it never changes agent state, and it answers
// with an empty JSON object so blocking events (PreToolUse,
// UserPromptSubmit) proceed untouched. Payloads aren't logged — they carry
// prompts and tool output.
func (s *hookServer) handleEvent(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	agentID, taskID := r.URL.Query().Get("agent"), r.URL.Query().Get("task_id")
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 4<<20))
	// Harnesses whose hooks POST no body (Claw) name the event in the URL.
	if event := r.URL.Query().Get("event"); event != "" && len(strings.TrimSpace(string(body))) == 0 {
		body, _ = json.Marshal(map[string]string{"hook_event_name": event, "tool_name": r.URL.Query().Get("tool")})
	}
	if err == nil && agentID != "" && taskID != "" && s.isCurrentTask(agentID, taskID) {
		metrics.Live(agentID, taskID).Hook(body, time.Now())
		// Live status line for the inbox, and a queued follow-up starting its turn.
		findAndDispatch(s.runtimes(), agentID, taskID, func(a Agent) {
			if l, ok := a.(interface{ OnLifecycleHook([]byte) }); ok {
				l.OnLifecycleHook(body)
			}
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{})
}

// isCurrentTask reports whether agentID is working on taskID, so a hook
// arriving after the task closed can't start a collector nobody takes.
func (s *hookServer) isCurrentTask(agentID, taskID string) bool {
	for _, a := range s.runtimes() {
		if a.ID() == agentID && a.GetTaskID() == taskID {
			return true
		}
	}
	return false
}

func (s *hookServer) handleOpenCode(w http.ResponseWriter, r *http.Request) {
	body, _ := io.ReadAll(r.Body)
	agentName := r.URL.Query().Get("agent")

	var payload struct {
		Type string `json:"type"`
	}
	json.Unmarshal(body, &payload) //nolint:errcheck

	logger.Info(fmt.Sprintf("[hooks] OpenCode event: %s (agent=%s)", payload.Type, agentName))
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// handleCodex handles POST /hooks/codex.
// Codex fires this after each turn; we store the last assistant message so
// internalComplete can use it as finalText without a transcript file.
func (s *hookServer) handleCodex(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if r.URL.Query().Get("agent") == "" || r.URL.Query().Get("task_id") == "" {
		http.Error(w, "agent and task_id are required", http.StatusBadRequest)
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, 4<<20))
	if err != nil {
		http.Error(w, "invalid payload", http.StatusBadRequest)
		return
	}
	var payload struct {
		Type          string   `json:"type"`
		ThreadID      string   `json:"thread-id"`
		TurnID        string   `json:"turn-id"`
		InputMessages []string `json:"input-messages"`
	}
	if json.Unmarshal(body, &payload) != nil || payload.ThreadID == "" {
		http.Error(w, "invalid payload", http.StatusBadRequest)
		return
	}
	if payload.Type != "agent-turn-complete" {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ignored"})
		return
	}
	// Codex generates the thread title in a separate auxiliary thread that also
	// fires agent-turn-complete. Letting it through would pin the wrong thread and
	// post {"title":...} as the agent's reply while the real turn is dropped.
	if isCodexTitleTurn(payload.InputMessages) {
		logger.Debug(fmt.Sprintf("[hooks] Ignoring codex title-generation turn (thread=%s)", payload.ThreadID))
		writeJSON(w, http.StatusOK, map[string]string{"status": "ignored"})
		return
	}
	// Only a matching active task may claim a turn. Deduplicate callbacks before
	// the asynchronous state transition to prevent duplicate responses/close steps.
	agentID, taskID := r.URL.Query().Get("agent"), r.URL.Query().Get("task_id")
	accepted := false
	s.codexMu.Lock()
	for _, a := range s.runtimes() {
		if a.ID() != agentID || a.GetTaskID() != taskID || !a.PinCLISessionID(payload.ThreadID) {
			continue
		}
		if s.codexTurns == nil {
			s.codexTurns = make(map[string]*codexTaskTurns)
		}
		for previousID := range s.codexTurns {
			if !s.isCurrentTask(agentID, previousID) && s.codexTurns[previousID].agentID == agentID {
				delete(s.codexTurns, previousID)
			}
		}
		turns := s.codexTurns[taskID]
		if turns == nil || turns.taskID != taskID || turns.threadID != payload.ThreadID {
			turns = &codexTaskTurns{agentID: agentID, taskID: taskID, threadID: payload.ThreadID, seen: make(map[string]bool)}
			s.codexTurns[taskID] = turns
		}
		if payload.TurnID != "" && turns.seen[payload.TurnID] {
			break
		}
		turns.seen[payload.TurnID] = true
		accepted = true
		break
	}
	s.codexMu.Unlock()
	if !accepted {
		writeJSON(w, http.StatusOK, map[string]string{"status": "ignored"})
		return
	}
	// Reuse session pinning, pause/reply, and close-step handling for all turns.
	clone := r.Clone(r.Context())
	q := clone.URL.Query()
	q.Set("provider", "codex")
	clone.URL.RawQuery = q.Encode()
	clone.Body = io.NopCloser(strings.NewReader(string(body)))
	s.handleStop(w, clone)
}

// strictSessionPin reports whether a hook whose session_id differs from the
// task's pinned CLI session is rejected. agy's is only recorded (the first
// one is kept for resuming): its hooks come from the work dir's shared
// hooks file, which a process outside the task cannot fire (no hook token), and
// a conversation switched in the terminal must not leave the task stuck running.
func strictSessionPin(provider string) bool {
	return provider != "agy"
}

// codexTitlePromptPrefix is the start of the prompt Codex sends to its internal
// thread-title generator (observed in codex-tui 0.159).
const codexTitlePromptPrefix = "Generate a concise, single-line task title"

func isCodexTitleTurn(inputMessages []string) bool {
	return len(inputMessages) == 1 && strings.HasPrefix(inputMessages[0], codexTitlePromptPrefix)
}

// handleSkill handles POST /hooks/skill.
// Called from within a running session to push a learned skill to the server.
func (s *hookServer) handleSkill(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	body, _ := io.ReadAll(r.Body)
	var payload struct {
		Name        string `json:"name"`
		Description string `json:"description"`
		Content     string `json:"content"`
	}
	if err := json.Unmarshal(body, &payload); err != nil || payload.Name == "" || payload.Content == "" {
		http.Error(w, "invalid payload: name and content required", http.StatusBadRequest)
		return
	}
	if !strings.HasPrefix(payload.Name, "tsq-") {
		http.Error(w, "skill name must start with tsq-", http.StatusBadRequest)
		return
	}

	agentIDParam := r.URL.Query().Get("agent")
	var active Agent
	for _, a := range s.runtimes() {
		if a.IsLearning() {
			active = a
			break
		}
		if agentIDParam != "" && a.ID() == agentIDParam {
			active = a
		}
	}
	if active == nil {
		logger.Warn("[hooks/skill] No active agent found for skill push")
		http.Error(w, "no active agent", http.StatusNotFound)
		return
	}

	token, err := auth.GetToken(s.cfg.Firebase.APIKey, s.cfg.Server.URL)
	if err != nil {
		logger.Error(fmt.Sprintf("[hooks/skill] Auth failed: %v", err))
		http.Error(w, "auth failed", http.StatusInternalServerError)
		return
	}

	resp, err := api.Post(s.cfg, token, active.ID(), "/daemon/skills", map[string]any{
		"name":        payload.Name,
		"description": payload.Description,
		"content":     payload.Content,
	})
	if err != nil {
		logger.Error(fmt.Sprintf("[hooks/skill] Failed to push skill %q: %v", payload.Name, err))
		http.Error(w, fmt.Sprintf("upstream error: %v", err), http.StatusBadGateway)
		return
	}

	logger.Info(fmt.Sprintf("[hooks/skill] Agent %s pushed skill %q", active.Name(), payload.Name))
	w.Header().Set("Content-Type", "application/json")
	json.NewEncoder(w).Encode(resp) //nolint:errcheck
}

// handleTriggerSupervisor handles POST /hooks/trigger-supervisor.
// Called from the portal to manually launch a supervisor session for a task.
func (s *hookServer) handleTriggerSupervisor(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	if s.reporter == nil {
		http.Error(w, "supervisor not configured", http.StatusServiceUnavailable)
		return
	}
	body, _ := io.ReadAll(r.Body)
	var payload struct {
		TaskID string `json:"task_id"`
	}
	if err := json.Unmarshal(body, &payload); err != nil || payload.TaskID == "" {
		http.Error(w, "invalid payload: task_id required", http.StatusBadRequest)
		return
	}
	if err := s.reporter.TriggerForTask(payload.TaskID); err != nil {
		logger.Warn(fmt.Sprintf("[hooks/trigger-supervisor] %v", err))
		writeJSON(w, http.StatusConflict, map[string]string{"error": err.Error()})
		return
	}
	logger.Info(fmt.Sprintf("[hooks/trigger-supervisor] Manual trigger accepted for task %s", payload.TaskID))
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// handleSupervisor handles POST /hooks/supervisor.
// Called via curl from the supervisor tmux session to deliver a verdict.
func (s *hookServer) handleSupervisor(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	body, _ := io.ReadAll(r.Body)
	var payload struct {
		TaskID  string `json:"task_id"`
		Status  string `json:"status"`
		Summary string `json:"summary"`
		Found   string `json:"found"`
		Action  string `json:"action"`
	}
	if err := json.Unmarshal(body, &payload); err != nil || payload.TaskID == "" {
		http.Error(w, "invalid payload: task_id required", http.StatusBadRequest)
		return
	}
	switch payload.Status {
	case "working_fine", "resolved", "cannot_help":
		// valid
	default:
		http.Error(w, "status must be working_fine|resolved|cannot_help", http.StatusBadRequest)
		return
	}
	const maxFieldLen = 1000
	if len(payload.Summary) > maxFieldLen || len(payload.Found) > maxFieldLen || len(payload.Action) > maxFieldLen {
		http.Error(w, "summary/found/action fields must be ≤1000 chars", http.StatusBadRequest)
		return
	}
	// Strip non-printable/control characters to prevent XSS or display corruption.
	payload.Summary = unsafeCharsRe.ReplaceAllString(payload.Summary, "")
	payload.Found = unsafeCharsRe.ReplaceAllString(payload.Found, "")
	payload.Action = unsafeCharsRe.ReplaceAllString(payload.Action, "")

	logger.Info(fmt.Sprintf("[hooks/supervisor] Verdict for task %s: status=%s summary=%q",
		payload.TaskID, payload.Status, payload.Summary))
	if s.reporter != nil {
		s.reporter.HandleVerdict(payload.TaskID, payload.Status, payload.Summary, payload.Found, payload.Action)
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}

// handleAttach handles POST /hooks/attach — the CLI tool itself (via
// `tsq send-image --task <id> <path>`, taught by the tsq-attach-image system
// skill) asking to send an image back to the user as part of its response.
// Resolves the agent by task_id via findAndDispatch, the same lookup every
// other hook route uses.
func (s *hookServer) handleAttach(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	body, _ := io.ReadAll(r.Body)
	var payload struct {
		TaskID  string `json:"task_id"`
		Path    string `json:"path"`
		Caption string `json:"caption"`
	}
	if err := json.Unmarshal(body, &payload); err != nil || payload.TaskID == "" || payload.Path == "" {
		http.Error(w, "invalid payload: task_id and path required", http.StatusBadRequest)
		return
	}

	var attachErr error
	found := findAndDispatch(s.runtimes(), "", payload.TaskID, func(a Agent) {
		attachErr = a.AttachImage(s.cfg, payload.Path, payload.Caption)
	})
	if !found {
		http.Error(w, "no active agent for task", http.StatusNotFound)
		return
	}
	if attachErr != nil {
		logger.Error(fmt.Sprintf("[hooks/attach] AttachImage failed for task %s: %v", payload.TaskID, attachErr))
		http.Error(w, fmt.Sprintf("attach failed: %v", attachErr), http.StatusInternalServerError)
		return
	}

	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})
}
