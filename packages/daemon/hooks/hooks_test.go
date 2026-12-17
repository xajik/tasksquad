package hooks

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/tasksquad/daemon/config"
)

// ── Fake Agent ────────────────────────────────────────────────────────────────

type fakeAgent struct {
	id       string
	name     string
	mode     string
	taskID   string
	learning bool
	hookMsg  string

	pinnedSessionID string
	tuiBlocked      bool

	completeCalled        bool
	stopAndPauseCalled    bool
	setWaitingInputCalled bool
	setHookMessageCalled  bool
	attachImageCalled     bool
	endPipeTurnCalled     bool
	attachImageErr        error
}

func (a *fakeAgent) ID() string              { return a.id }
func (a *fakeAgent) Name() string            { return a.name }
func (a *fakeAgent) GetMode() string         { return a.mode }
func (a *fakeAgent) GetTaskID() string       { return a.taskID }
func (a *fakeAgent) IsLearning() bool        { return a.learning }
func (a *fakeAgent) SetHookMessage(m string) { a.hookMsg = m; a.setHookMessageCalled = true }

// PinCLISessionID mirrors AgentState.PinCLISessionID's first-write-wins semantics.
func (a *fakeAgent) PinCLISessionID(sessionID string) bool {
	if sessionID == "" {
		return true
	}
	if a.pinnedSessionID == "" {
		a.pinnedSessionID = sessionID
		return true
	}
	return a.pinnedSessionID == sessionID
}

func (a *fakeAgent) SetTUIBlocked(blocked bool) { a.tuiBlocked = blocked }

func (a *fakeAgent) Complete(_ *config.Config, _ string, _ string) {
	a.completeCalled = true
}
func (a *fakeAgent) StopAndPause(_ *config.Config, _, _ string) {
	a.stopAndPauseCalled = true
}
func (a *fakeAgent) SetWaitingInput(_ *config.Config, _, _ string) {
	a.setWaitingInputCalled = true
}
func (a *fakeAgent) EndPipeTurn(m, _ string)                                { a.hookMsg = m; a.endPipeTurnCalled = true }
func (a *fakeAgent) PushIntermediateResponse(_ *config.Config, _, _ string) {}
func (a *fakeAgent) AdvanceCloseStep(_ *config.Config)                      {}
func (a *fakeAgent) GetLastTmuxCapture() string                             { return "" }
func (a *fakeAgent) SessionID() string                                      { return "" }
func (a *fakeAgent) AttachImage(_ *config.Config, _, _ string) error {
	a.attachImageCalled = true
	return a.attachImageErr
}

// ── findAndDispatch ───────────────────────────────────────────────────────────

func TestFindAndDispatch_MatchByAgentID(t *testing.T) {
	a1 := &fakeAgent{id: "agent-1", taskID: "task-1"}
	a2 := &fakeAgent{id: "agent-2", taskID: "task-2"}
	agents := []Agent{a1, a2}

	called := false
	found := findAndDispatch(agents, "agent-2", "", func(a Agent) {
		called = true
		if a.ID() != "agent-2" {
			t.Errorf("dispatched to wrong agent: %s", a.ID())
		}
	})

	if !found {
		t.Error("expected found=true")
	}
	if !called {
		t.Error("dispatch fn not called")
	}
}

func TestFindAndDispatch_MatchByTaskID(t *testing.T) {
	a := &fakeAgent{id: "agent-1", taskID: "task-xyz"}
	called := false
	found := findAndDispatch([]Agent{a}, "", "task-xyz", func(_ Agent) { called = true })

	if !found || !called {
		t.Error("expected match on task ID")
	}
}

func TestFindAndDispatch_StaleTaskIDSkipped(t *testing.T) {
	a := &fakeAgent{id: "agent-1", taskID: "current-task"}
	called := false
	found := findAndDispatch([]Agent{a}, "agent-1", "old-task", func(_ Agent) { called = true })

	if found {
		t.Error("stale task_id should not be dispatched")
	}
	if called {
		t.Error("fn should not be called for stale hook")
	}
}

func TestFindAndDispatch_NoAgentsReturnsFalse(t *testing.T) {
	found := findAndDispatch([]Agent{}, "", "", func(_ Agent) {})
	if found {
		t.Error("expected false for empty agent list")
	}
}

func TestFindAndDispatch_AttachImageCalled(t *testing.T) {
	// Mirrors how handleAttach dispatches: resolve the agent by task_id, then
	// call AttachImage on it. Exercised here at the findAndDispatch level
	// rather than through a full HTTP round trip, matching this file's
	// existing test boundary.
	a := &fakeAgent{id: "agent-1", taskID: "task-attach"}
	found := findAndDispatch([]Agent{a}, "", "task-attach", func(ag Agent) {
		_ = ag.AttachImage(nil, "/tmp/screenshot.png", "here's the result")
	})

	if !found {
		t.Error("expected found=true")
	}
	if !a.attachImageCalled {
		t.Error("expected AttachImage to be called")
	}
}

func TestFindAndDispatch_WildcardAgentID(t *testing.T) {
	// empty agentID matches the first agent regardless of its ID
	a := &fakeAgent{id: "any-id", taskID: ""}
	called := false
	found := findAndDispatch([]Agent{a}, "", "", func(_ Agent) { called = true })
	if !found || !called {
		t.Error("empty agentID should match first agent")
	}
}

// ── getAgentModes ─────────────────────────────────────────────────────────────

func TestGetAgentModes_Format(t *testing.T) {
	agents := []Agent{
		&fakeAgent{name: "alpha", mode: "idle"},
		&fakeAgent{name: "beta", mode: "running"},
	}
	got := getAgentModes(agents)
	if !strings.Contains(got, "alpha:idle") {
		t.Errorf("missing alpha:idle in %q", got)
	}
	if !strings.Contains(got, "beta:running") {
		t.Errorf("missing beta:running in %q", got)
	}
}

func TestGetAgentModes_Empty(t *testing.T) {
	got := getAgentModes(nil)
	if got != "" {
		t.Errorf("empty agents should give empty string, got %q", got)
	}
}

// ── writeJSON ─────────────────────────────────────────────────────────────────

func TestWriteJSON_SetsContentType(t *testing.T) {
	w := httptest.NewRecorder()
	writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})

	if ct := w.Header().Get("Content-Type"); ct != "application/json" {
		t.Errorf("Content-Type = %q, want application/json", ct)
	}
}

func TestWriteJSON_StatusCode(t *testing.T) {
	w := httptest.NewRecorder()
	writeJSON(w, http.StatusBadRequest, map[string]string{"error": "bad"})
	if w.Code != http.StatusBadRequest {
		t.Errorf("status = %d, want 400", w.Code)
	}
}

func TestWriteJSON_ValidBody(t *testing.T) {
	w := httptest.NewRecorder()
	writeJSON(w, http.StatusOK, map[string]string{"key": "value"})

	var got map[string]string
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil {
		t.Fatalf("invalid JSON: %v — body: %s", err, w.Body.String())
	}
	if got["key"] != "value" {
		t.Errorf("got %v", got)
	}
}

// PI fires agent_end with no assistant text when the model call fails. The hook
// must not complete the task as "closed" — the pipe-exit path decides from the
// exit code (non-zero → crashed).
func TestStopHook_PiEmptyMessageDefersToProcessExit(t *testing.T) {
	a := &fakeAgent{id: "a", name: "pi", taskID: "t", mode: "running"}
	h := NewHandler(&config.Config{}, []Agent{a}, nil, nil, "test-hook-token")
	body := `{"stop_reason":"idle","message":"","transcript_path":""}`
	w := httptest.NewRecorder()
	h.ServeHTTP(w, nativeHookRequest("POST", "/hooks/stop?agent=a&task_id=t&provider=pi", strings.NewReader(body)))
	if w.Code != http.StatusOK {
		t.Fatal(w.Code, w.Body.String())
	}
	if a.completeCalled || a.stopAndPauseCalled || a.setHookMessageCalled {
		t.Fatalf("empty PI stop must defer to process exit: complete=%v pause=%v", a.completeCalled, a.stopAndPauseCalled)
	}
}

// When PI's model call fails, its extension reports stop_reason "error" with the
// provider's error text; that text must become the task's final reply.
func TestStopHook_PiErrorCarriesMessage(t *testing.T) {
	a := &fakeAgent{id: "a", name: "pi", taskID: "t", mode: "running"}
	h := NewHandler(&config.Config{}, []Agent{a}, nil, nil, "test-hook-token")
	body := `{"stop_reason":"error","message":"Pi model call failed (google/gemini): API key not valid.","transcript_path":""}`
	w := httptest.NewRecorder()
	h.ServeHTTP(w, nativeHookRequest("POST", "/hooks/stop?agent=a&task_id=t&provider=pi", strings.NewReader(body)))
	if w.Code != http.StatusOK {
		t.Fatal(w.Code, w.Body.String())
	}
	if a.hookMsg != "Pi model call failed (google/gemini): API key not valid." {
		t.Fatalf("hook message = %q, want the PI error text", a.hookMsg)
	}
}

// agy also stops for subagents and while background work runs; neither ends the task's turn.
func TestStopHook_AgyOnlyMainTurnEnds(t *testing.T) {
	for body, want := range map[string]bool{
		`{"terminationReason":"NO_TOOL_CALL","fullyIdle":true,"conversationId":"c","rootConversationId":"c"}`:  true,
		`{"terminationReason":"NO_TOOL_CALL","fullyIdle":false,"conversationId":"c","rootConversationId":"c"}`: false,
		`{"terminationReason":"NO_TOOL_CALL","fullyIdle":true,"conversationId":"s","rootConversationId":"c"}`:  false,
	} {
		a := &fakeAgent{id: "a", name: "agy", taskID: "t", mode: "running"}
		h := NewHandler(&config.Config{}, []Agent{a}, nil, nil, "test-hook-token")
		w := httptest.NewRecorder()
		h.ServeHTTP(w, nativeHookRequest("POST", "/hooks/stop?agent=a&task_id=t&provider=agy", strings.NewReader(body)))
		time.Sleep(50 * time.Millisecond) // StopAndPause runs in a goroutine
		if w.Code != http.StatusOK || a.completeCalled || a.stopAndPauseCalled != want || (a.pinnedSessionID != "") != want {
			t.Errorf("%s: code=%d complete=%v pause=%v pinned=%q", body, w.Code, a.completeCalled, a.stopAndPauseCalled, a.pinnedSessionID)
		}
	}
}

// agy's conversation ID is recorded for resuming but never gates its hooks.
func TestStrictSessionPin(t *testing.T) {
	for provider, want := range map[string]bool{"": true, "claude-code": true, "codex": true, "opencode": true, "agy": false} {
		if got := strictSessionPin(provider); got != want {
			t.Errorf("strictSessionPin(%q) = %v, want %v", provider, got, want)
		}
	}
}

// A PI turn with text is recorded synchronously (before the response lets PI
// exit) and never completes the task: the exit path pauses and detaches it.
func TestStopHook_PiTurnEndsWithoutCompleting(t *testing.T) {
	a := &fakeAgent{id: "a", name: "pi", taskID: "t", mode: "running"}
	h := NewHandler(&config.Config{}, []Agent{a}, nil, nil, "test-hook-token")
	body := `{"stop_reason":"idle","message":"answer","transcript_path":"/s/2026_01a1807b-d4cf-732f-a57d-cc9414b962bd.jsonl"}`
	w := httptest.NewRecorder()
	h.ServeHTTP(w, nativeHookRequest("POST", "/hooks/stop?agent=a&task_id=t&provider=pi", strings.NewReader(body)))
	if w.Code != http.StatusOK {
		t.Fatal(w.Code, w.Body.String())
	}
	if !a.endPipeTurnCalled || a.hookMsg != "answer" || a.completeCalled {
		t.Fatalf("end=%v msg=%q complete=%v", a.endPipeTurnCalled, a.hookMsg, a.completeCalled)
	}
	if a.pinnedSessionID != "01a1807b-d4cf-732f-a57d-cc9414b962bd" {
		t.Fatalf("PI session not pinned: %q", a.pinnedSessionID)
	}
}
