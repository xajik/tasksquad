package agent

import (
	"encoding/json"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/gorilla/websocket"
	"github.com/tasksquad/daemon/analytics"
	"github.com/tasksquad/daemon/config"
	"github.com/tasksquad/daemon/logger"
	"github.com/tasksquad/daemon/provider"
	"github.com/tasksquad/daemon/tasklog"
)

// Live input and live status.
//
// A user can send any number of follow-ups while a task is open. Each one
// reaches this daemon either pushed over the task's terminal relay
// ({"t":"msg"} frame, right after the user sends it) or in a heartbeat's
// `replies` list (the fallback, which repeats until acked). Both land in
// deliverReplies, which types each message into the CLI session once and acks
// it with POST /daemon/messages/delivered.
//
// Mid-turn delivery is limited to providers whose TUI queues typed input while
// the agent works (liveInputProviders). For the others a follow-up waits until
// the turn ends, exactly like a reply did before.
//
// Live status: lifecycle hooks (/hooks/event) are turned into one short line
// ("Editing api.ts", "Running tests") and sent to the relay as a
// {"t":"status"} text frame; the inbox shows it in place of the reply the agent
// is still writing.

// liveInputProviders accept a prompt typed while a turn is running and run it
// after (or within) that turn, firing UserPromptSubmit when it starts.
var liveInputProviders = map[string]bool{"claude-code": true}

// relayWriteMu serialises writes to relay connections: gorilla/websocket allows
// one concurrent writer, and PTY bytes and status frames come from different
// goroutines.
var relayWriteMu sync.Mutex

func writeRelay(conn *websocket.Conn, messageType int, data []byte) error {
	if conn == nil {
		return nil
	}
	relayWriteMu.Lock()
	defer relayWriteMu.Unlock()
	return conn.WriteMessage(messageType, data)
}

// liveReply is one user follow-up handed to this daemon.
type liveReply struct {
	ID          string
	Body        string
	Attachments []any
}

func parseReplies(raw []any) []liveReply {
	out := make([]liveReply, 0, len(raw))
	for _, item := range raw {
		m, _ := item.(map[string]any)
		id, _ := m["id"].(string)
		body, _ := m["body"].(string)
		if id == "" || body == "" {
			continue
		}
		atts, _ := m["attachments"].([]any)
		out = append(out, liveReply{ID: id, Body: body, Attachments: atts})
	}
	return out
}

// claimReplies drops replies this task already typed or is typing, and claims
// the rest. A claim is released by unclaimReplies when nothing was typed.
func (a *Agent) claimReplies(replies []liveReply) []liveReply {
	a.st.mu.Lock()
	defer a.st.mu.Unlock()
	if a.st.deliveredTask != a.st.taskID {
		a.st.deliveredTask = a.st.taskID
		a.st.deliveredMsgs = make(map[string]bool)
	}
	if a.st.deliveredMsgs == nil {
		a.st.deliveredMsgs = make(map[string]bool)
	}
	fresh := make([]liveReply, 0, len(replies))
	for _, r := range replies {
		if a.st.deliveredMsgs[r.ID] {
			continue
		}
		a.st.deliveredMsgs[r.ID] = true
		fresh = append(fresh, r)
	}
	return fresh
}

func (a *Agent) unclaimReplies(replies []liveReply) {
	a.st.mu.Lock()
	defer a.st.mu.Unlock()
	for _, r := range replies {
		delete(a.st.deliveredMsgs, r.ID)
	}
}

// canTypeMidTurn reports whether a follow-up can go into the session right now
// while the agent is working.
func (a *Agent) canTypeMidTurn() bool {
	a.st.mu.Lock()
	sess := a.st.tmuxSession
	a.st.mu.Unlock()
	return liveInputProviders[a.prov.Name()] && sess != "" && !a.st.TUIBlocked()
}

// deliverReplies types follow-ups into the task's CLI session and acks them.
// While waiting for input they are sent as one prompt that resumes the task;
// mid-turn each is typed on its own and queued by the CLI. Anything that cannot
// be delivered now stays unacked, so a later heartbeat offers it again.
func (a *Agent) deliverReplies(cfg *config.Config, replies []liveReply) {
	if len(replies) == 0 {
		return
	}
	// One delivery at a time, so pushed and heartbeat follow-ups keep their order.
	a.deliverMu.Lock()
	defer a.deliverMu.Unlock()
	mode := a.st.ModeValue()
	if mode == ModeRunning && !a.canTypeMidTurn() {
		return
	}
	if mode != ModeRunning && mode != ModeWaitingInput {
		return
	}
	fresh := a.claimReplies(replies)
	if len(fresh) == 0 {
		return
	}

	a.st.mu.Lock()
	sess := a.st.tmuxSession
	pw := a.st.stdinWrite
	sessionID := a.st.sessionID
	tlog := a.st.taskLog
	a.st.mu.Unlock()

	bodies := make([]string, len(fresh))
	for i, r := range fresh {
		bodies[i] = r.Body
		if len(r.Attachments) > 0 {
			bodies[i] = materializeReplyAttachments(cfg, a.Config.ID, a.Config.WorkDir, r.Body,
				map[string]any{"reply_attachments": r.Attachments, "reply_message_id": r.ID})
		}
	}

	var err error
	switch {
	case sess != "" && mode == ModeRunning:
		for _, body := range bodies {
			if err = a.sendTmuxPrompt(sess, provider.FormatPrompt(a.prov, body)); err != nil {
				break
			}
		}
	case sess != "":
		time.Sleep(1 * time.Second)
		err = a.sendTmuxPrompt(sess, provider.FormatPrompt(a.prov, strings.Join(bodies, "\n\n")))
	case pw != nil && mode == ModeWaitingInput:
		_, err = fmt.Fprintln(pw, strings.Join(bodies, "\n\n"))
	default:
		a.unclaimReplies(fresh)
		return
	}
	if err != nil {
		logger.Warn(fmt.Sprintf("[%s] Could not type %d follow-up(s): %v", a.Config.Name, len(fresh), err))
		a.unclaimReplies(fresh)
		return
	}

	if mode == ModeWaitingInput {
		a.resumeTurn()
	}
	a.st.mu.Lock()
	a.st.lastPrompt = bodies[len(bodies)-1]
	a.st.mu.Unlock()
	for _, body := range bodies {
		if tlog != nil {
			tlog.Write(tasklog.EventUserReply{Type: "user_reply", Body: body, Ts: tasklog.Now()}) //nolint:errcheck
		}
	}
	logger.Info(fmt.Sprintf("[%s] Delivered %d follow-up(s) (mode=%s)", a.Config.Name, len(fresh), mode))
	analytics.Track("user_reply_received", map[string]interface{}{
		"task_id":  a.st.TaskID(),
		"count":    len(fresh),
		"mid_turn": mode == ModeRunning,
	})
	a.PublishStatus("Reading your message…")

	ids := make([]string, len(fresh))
	for i, r := range fresh {
		ids[i] = r.ID
	}
	go a.ackReplies(cfg, sessionID, ids)
}

// resumeTurn moves a waiting task back to running for a new turn, so the
// turn's Stop hook posts its own reply.
func (a *Agent) resumeTurn() {
	if err := a.st.Transition(EventUserReplied); err != nil {
		return
	}
	a.st.mu.Lock()
	a.st.notifyPosted = false
	a.st.lastActivityAt = time.Now()
	a.st.mu.Unlock()
}

func (a *Agent) ackReplies(cfg *config.Config, sessionID string, ids []string) {
	if sessionID == "" {
		return
	}
	for attempt := 0; attempt < 3; attempt++ {
		if _, err := a.post(cfg, "/daemon/messages/delivered", map[string]any{"session_id": sessionID, "message_ids": ids}); err == nil {
			return
		} else {
			logger.Warn(fmt.Sprintf("[%s] Follow-up ack failed (attempt %d): %v", a.Config.Name, attempt+1, err))
		}
		time.Sleep(time.Duration(attempt+1) * 2 * time.Second)
	}
}

// onRelayMessages handles follow-ups pushed over the terminal relay: every
// undelivered one for the task, oldest first, so ids already typed are skipped.
func (a *Agent) onRelayMessages(cfg *config.Config, raw []any) {
	a.deliverReplies(cfg, parseReplies(raw))
}

// ── Live status ───────────────────────────────────────────────────────────────

const statusMinInterval = 400 * time.Millisecond

// OnLifecycleHook receives every /hooks/event payload for this task. A prompt
// that starts while the task waits for input (a follow-up the CLI had queued)
// opens a new turn; every event updates the live status line.
func (a *Agent) OnLifecycleHook(body []byte) {
	var in statusHook
	if json.Unmarshal(body, &in) != nil || in.Event == "" {
		return
	}
	a.st.MarkStarted(in.Event + " hook")
	if in.Event == "UserPromptSubmit" {
		a.st.mu.Lock()
		a.st.promptStartedAt = time.Now()
		a.st.mu.Unlock()
		if a.st.ModeValue() == ModeWaitingInput {
			a.resumeTurn()
			logger.Info(fmt.Sprintf("[%s] Queued follow-up started a new turn", a.Config.Name))
		}
	}
	if text, ok := a.statusLine(in); ok {
		a.PublishStatus(text)
	}
}

// statusLine is describeHook for this task's turns. Once the main turn ended,
// only a new one brings the line back: Claude Code still runs hidden subagents
// (its prompt suggestion) after Stop, and their SubagentStop would otherwise
// leave "Thinking…" up with nothing to clear it.
func (a *Agent) statusLine(in statusHook) (string, bool) {
	a.statusMu.Lock()
	defer a.statusMu.Unlock()
	switch {
	case in.Event == "Stop" || in.Event == "StopFailure" || in.Event == "SessionEnd":
		a.statusEnded = true
	case in.Event == "UserPromptSubmit" || (in.Event == "PreToolUse" && in.AgentID == ""):
		a.statusEnded = false
	case a.statusEnded:
		return "", false
	}
	return describeHook(in)
}

// PublishStatus sends the live status line to the relay, at most one frame per
// statusMinInterval; a burst ends with its latest line.
func (a *Agent) PublishStatus(text string) {
	a.statusMu.Lock()
	defer a.statusMu.Unlock()
	if text == a.statusSent && a.statusTimer == nil {
		return
	}
	a.statusNext = text
	if a.statusTimer != nil {
		return
	}
	wait := statusMinInterval - time.Since(a.statusAt)
	if wait <= 0 {
		a.flushStatusLocked()
		return
	}
	a.statusTimer = time.AfterFunc(wait, func() {
		a.statusMu.Lock()
		defer a.statusMu.Unlock()
		a.statusTimer = nil
		a.flushStatusLocked()
	})
}

func (a *Agent) flushStatusLocked() {
	text := a.statusNext
	if text == a.statusSent {
		return
	}
	conn := a.relayConn
	if conn == nil {
		return
	}
	frame, _ := json.Marshal(map[string]string{"t": "status", "text": text})
	if err := writeRelay(conn, websocket.TextMessage, frame); err != nil {
		logger.Debug(fmt.Sprintf("[%s] status frame not sent: %v", a.Config.Name, err))
		return
	}
	a.statusSent = text
	a.statusAt = time.Now()
}

// resetStatus forgets the last line sent, for a fresh relay connection.
func (a *Agent) resetStatus() {
	a.statusMu.Lock()
	defer a.statusMu.Unlock()
	if a.statusTimer != nil {
		a.statusTimer.Stop()
		a.statusTimer = nil
	}
	a.statusSent, a.statusNext = "", ""
	a.statusEnded = false
	a.statusAt = time.Time{}
}

// statusHook is the part of a Claude Code hook payload the status line reads.
type statusHook struct {
	Event            string `json:"hook_event_name"`
	ToolName         string `json:"tool_name"`
	AgentID          string `json:"agent_id"` // set on a subagent's own hooks
	AgentType        string `json:"agent_type"`
	NotificationType string `json:"notification_type"`
	ToolInput        struct {
		FilePath     string `json:"file_path"`
		NotebookPath string `json:"notebook_path"`
		Path         string `json:"path"`
		Description  string `json:"description"`
		Command      string `json:"command"`
		Pattern      string `json:"pattern"`
		Query        string `json:"query"`
		URL          string `json:"url"`
		SubagentType string `json:"subagent_type"`
		Skill        string `json:"skill"`
	} `json:"tool_input"`
}

const statusMaxChars = 120

// describeHook turns one hook into the status line shown in the inbox. It names
// files by base name and commands by their description or program only, never
// their full arguments, which can carry secrets. ok is false for events that
// should leave the current line alone.
func describeHook(in statusHook) (string, bool) {
	var text string
	switch in.Event {
	case "UserPromptSubmit", "PostToolUse", "PostToolUseFailure", "SubagentStop", "PostModelSwitch":
		text = "Thinking…"
	case "PreToolUse":
		text = describeTool(in)
	case "SubagentStart":
		text = "Running subagent " + orDefault(in.AgentType, "task")
	case "PreCompact":
		text = "Compacting context…"
	case "Notification":
		if in.NotificationType != "permission_prompt" {
			return "", false
		}
		text = "Waiting for permission"
	case "Stop", "StopFailure", "SessionEnd":
		text = ""
	default:
		return "", false
	}
	return truncateStatus(text), true
}

func describeTool(in statusHook) string {
	ti := in.ToolInput
	file := filepath.Base(firstNonEmpty(ti.FilePath, ti.NotebookPath))
	switch in.ToolName {
	case "Read":
		return "Reading " + orDefault(file, "a file")
	case "Edit", "MultiEdit", "Write", "NotebookEdit":
		return "Editing " + orDefault(file, "a file")
	case "Bash", "BashOutput":
		if ti.Description != "" {
			return ti.Description
		}
		if prog := commandProgram(ti.Command); prog != "" {
			return "Running " + prog
		}
		return "Running a command"
	case "Grep", "Glob":
		if ti.Pattern != "" {
			return "Searching for " + ti.Pattern
		}
		return "Searching the code"
	case "WebSearch":
		return "Searching the web"
	case "WebFetch":
		return "Reading a web page"
	case "Task", "Agent":
		return "Running subagent " + orDefault(firstNonEmpty(ti.SubagentType, ti.Description), "task")
	case "TodoWrite":
		return "Updating the plan"
	case "Skill":
		return "Using skill " + orDefault(ti.Skill, "")
	case "AskUserQuestion":
		return "Waiting for your answer"
	case "ExitPlanMode":
		return "Finishing the plan"
	}
	if strings.HasPrefix(in.ToolName, "mcp__") {
		parts := strings.SplitN(strings.TrimPrefix(in.ToolName, "mcp__"), "__", 2)
		if len(parts) == 2 {
			return "Using " + parts[1] + " (" + parts[0] + ")"
		}
	}
	if in.ToolName == "" {
		return "Working…"
	}
	return "Using " + in.ToolName
}

// commandProgram returns the program a shell command runs, skipping leading
// VAR=value assignments, with its directory stripped.
func commandProgram(cmd string) string {
	for _, field := range strings.Fields(cmd) {
		if strings.Contains(field, "=") && !strings.HasPrefix(field, "-") {
			continue
		}
		if field == "sudo" || field == "env" {
			continue
		}
		return filepath.Base(field)
	}
	return ""
}

func truncateStatus(s string) string {
	s = strings.Join(strings.Fields(s), " ")
	if r := []rune(s); len(r) > statusMaxChars {
		return string(r[:statusMaxChars-1]) + "…"
	}
	return s
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if v != "" && v != "." {
			return v
		}
	}
	return ""
}

func orDefault(v, def string) string {
	if v == "" || v == "." {
		return def
	}
	return v
}
