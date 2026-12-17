package adapter_test

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/tasksquad/daemon/adapter"
)

// ── helpers ──────────────────────────────────────────────────────────────────

func writeTempFile(t *testing.T, name, content string) string {
	t.Helper()
	p := filepath.Join(t.TempDir(), name)
	if err := os.WriteFile(p, []byte(content), 0644); err != nil {
		t.Fatalf("write file: %v", err)
	}
	return p
}

// ── For() registry ───────────────────────────────────────────────────────────

func TestFor_KnownProviders(t *testing.T) {
	cases := []struct {
		name     string
		wantType string
	}{
		{"claude-code", "adapter.ClaudeAdapter"},
		{"claude", "adapter.ClaudeAdapter"},
		{"agy", "adapter.AgyAdapter"},
		{"codex", "adapter.CodexAdapter"},
		{"opencode", "adapter.OpenCodeAdapter"},
		{"stdout", "adapter.StdoutAdapter"},
		{"", "adapter.ClaudeAdapter"},          // unknown → Claude default
		{"unknown-xyz", "adapter.ClaudeAdapter"}, // unknown → Claude default
	}
	for _, tc := range cases {
		a := adapter.For(tc.name)
		if a == nil {
			t.Errorf("For(%q) returned nil", tc.name)
		}
	}
}

// ── ClaudeAdapter ─────────────────────────────────────────────────────────────

const claudeTranscript = `{"type":"user","message":{"role":"user","content":[{"type":"text","text":"ping"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"First turn"}]}}
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"again"}]}}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Last turn"}]}}
{"type":"result","result":"success","total_cost_usd":0.001}
`

func TestClaudeAdapter_ParseStop_Normal(t *testing.T) {
	body := []byte(`{"stop_reason":"end_turn","transcript_path":"/tmp/t.jsonl"}`)
	ev, err := adapter.ClaudeAdapter{}.ParseStop(body, false)
	if err != nil {
		t.Fatal(err)
	}
	if ev.Reason != "end_turn" {
		t.Errorf("Reason = %q, want end_turn", ev.Reason)
	}
	if ev.TranscriptPath != "/tmp/t.jsonl" {
		t.Errorf("TranscriptPath = %q", ev.TranscriptPath)
	}
	if ev.IsFailure {
		t.Error("IsFailure should be false for end_turn")
	}
}

func TestClaudeAdapter_ParseStop_ErrorReason(t *testing.T) {
	body := []byte(`{"stop_reason":"error","transcript_path":""}`)
	ev, err := adapter.ClaudeAdapter{}.ParseStop(body, false)
	if err != nil {
		t.Fatal(err)
	}
	if !ev.IsFailure {
		t.Error("IsFailure should be true when stop_reason=error")
	}
}

func TestClaudeAdapter_ParseStop_Failure(t *testing.T) {
	body := []byte(`{"error_type":"crash","transcript_path":"/tmp/t.jsonl"}`)
	ev, err := adapter.ClaudeAdapter{}.ParseStop(body, true)
	if err != nil {
		t.Fatal(err)
	}
	if !ev.IsFailure {
		t.Error("IsFailure should be true when isFailure=true")
	}
	if ev.Reason != "crash" {
		t.Errorf("Reason = %q, want crash", ev.Reason)
	}
}

func TestClaudeAdapter_ParseNotification(t *testing.T) {
	body := []byte(`{"message":"need input","transcript_path":"/tmp/t.jsonl"}`)
	ev, err := adapter.ClaudeAdapter{}.ParseNotification(body)
	if err != nil {
		t.Fatal(err)
	}
	if ev.Message != "need input" {
		t.Errorf("Message = %q", ev.Message)
	}
}

func TestClaudeAdapter_ParseAfterAgent_Noop(t *testing.T) {
	ev, err := adapter.ClaudeAdapter{}.ParseAfterAgent([]byte(`{}`))
	if err != nil {
		t.Fatal(err)
	}
	if ev.PromptResponse != "" || ev.TranscriptPath != "" {
		t.Error("expected zero AfterAgentEvent for Claude")
	}
}

func TestClaudeAdapter_ExtractTranscript_LastTurn(t *testing.T) {
	path := writeTempFile(t, "t.jsonl", claudeTranscript)
	got := adapter.ClaudeAdapter{}.ExtractTranscript(path)
	if got != "Last turn" {
		t.Errorf("got %q, want %q", got, "Last turn")
	}
}

func TestClaudeAdapter_ExtractTranscript_Missing(t *testing.T) {
	got := adapter.ClaudeAdapter{}.ExtractTranscript("/nonexistent/path.jsonl")
	if got != "" {
		t.Errorf("expected empty string for missing file, got %q", got)
	}
}

// ── AgyAdapter ────────────────────────────────────────────────────────────────

func TestAgyAdapter_ParseStop(t *testing.T) {
	for name, tc := range map[string]struct {
		body string
		want adapter.StopEvent
	}{
		"turn ended": {`{"terminationReason":"NO_TOOL_CALL","error":"","fullyIdle":true,"transcriptPath":"/t.jsonl","conversationId":"c","rootConversationId":"c"}`,
			adapter.StopEvent{Reason: "NO_TOOL_CALL", TranscriptPath: "/t.jsonl", SessionID: "c"}},
		"background work": {`{"terminationReason":"NO_TOOL_CALL","fullyIdle":false,"conversationId":"c","rootConversationId":"c"}`,
			adapter.StopEvent{Reason: "NO_TOOL_CALL", SessionID: "c", Ignore: true}},
		"subagent": {`{"terminationReason":"NO_TOOL_CALL","fullyIdle":true,"conversationId":"s","rootConversationId":"c"}`,
			adapter.StopEvent{Reason: "NO_TOOL_CALL", SessionID: "s", Ignore: true}},
		"failed": {`{"terminationReason":"ERROR","error":"quota","fullyIdle":false,"conversationId":"c","rootConversationId":"c"}`,
			adapter.StopEvent{Reason: "ERROR", SessionID: "c", HookMessage: "quota", IsFailure: true}},
	} {
		if got, err := (adapter.AgyAdapter{}).ParseStop([]byte(tc.body), false); err != nil || got != tc.want {
			t.Errorf("%s: got %+v, %v", name, got, err)
		}
	}
}

func TestAgyAdapter_ExtractTranscript(t *testing.T) {
	first := `{"type":"USER_INPUT","content":"hi"}
{"type":"PLANNER_RESPONSE","content":"Let me look.","tool_calls":[{"name":"read_file","args":{}}]}
{"type":"GENERIC","content":"file text"}
{"type":"PLANNER_RESPONSE","content":" Reply\n"}
{"type":"SYSTEM_MESSAGE","content":"note"}
`
	if got := (adapter.AgyAdapter{}).ExtractTranscript(writeTempFile(t, "t.jsonl", first)); got != "Reply" {
		t.Errorf("got %q", got)
	}
	// A turn without text must not repeat the previous turn's reply.
	silent := first + `{"type":"USER_INPUT","content":"again"}` + "\n" + `{"type":"PLANNER_RESPONSE","thinking":"hm"}`
	if got := (adapter.AgyAdapter{}).ExtractTranscript(writeTempFile(t, "t.jsonl", silent)); got != "" {
		t.Errorf("got %q, want nothing", got)
	}
}

// ── OpenCodeAdapter ───────────────────────────────────────────────────────────

func TestOpenCodeAdapter_ParseStop_HookMessage(t *testing.T) {
	body := []byte(`{"stop_reason":"end_turn","message":"Clean response","transcript_path":"/tmp/oc.json"}`)
	ev, err := adapter.OpenCodeAdapter{}.ParseStop(body, false)
	if err != nil {
		t.Fatal(err)
	}
	if ev.HookMessage != "Clean response" {
		t.Errorf("HookMessage = %q, want %q", ev.HookMessage, "Clean response")
	}
	if ev.IsFailure {
		t.Error("IsFailure should be false")
	}
}

func TestOpenCodeAdapter_ParseAfterAgent_Noop(t *testing.T) {
	ev, err := adapter.OpenCodeAdapter{}.ParseAfterAgent([]byte(`{}`))
	if err != nil {
		t.Fatal(err)
	}
	if ev.PromptResponse != "" {
		t.Error("expected zero AfterAgentEvent for OpenCode")
	}
}

func TestOpenCodeAdapter_ExtractTranscript(t *testing.T) {
	for content, want := range map[string]string{
		`{"messages":[{"type":"user","content":"ping"},{"type":"assistant","content":"DONE"}]}`:    "DONE",
		`{"messages":[{"type":"assistant","content":[{"text":"part1"},{"text":"part2"}]}]}`: "part1\npart2",
	} {
		if got := (adapter.OpenCodeAdapter{}).ExtractTranscript(writeTempFile(t, "t.json", content)); got != want {
			t.Errorf("got %q, want %q", got, want)
		}
	}
}

// ── CodexAdapter ──────────────────────────────────────────────────────────────

func TestCodexAdapter_ParseStop_Normal_Noop(t *testing.T) {
	// Codex normal completion goes via /hooks/codex, not /hooks/stop
	ev, err := adapter.CodexAdapter{}.ParseStop([]byte(`{}`), false)
	if err != nil {
		t.Fatal(err)
	}
	if ev.IsFailure || ev.Reason != "" || ev.TranscriptPath != "" {
		t.Errorf("expected zero StopEvent for Codex normal stop, got %+v", ev)
	}
}

func TestCodexAdapter_ParseStop_Failure(t *testing.T) {
	body := []byte(`{"error_type":"crash","transcript_path":""}`)
	ev, err := adapter.CodexAdapter{}.ParseStop(body, true)
	if err != nil {
		t.Fatal(err)
	}
	if !ev.IsFailure {
		t.Error("IsFailure should be true")
	}
	if ev.Reason != "crash" {
		t.Errorf("Reason = %q, want crash", ev.Reason)
	}
}

func TestCodexAdapter_ExtractTranscript_AlwaysEmpty(t *testing.T) {
	got := adapter.CodexAdapter{}.ExtractTranscript("/any/path")
	if got != "" {
		t.Errorf("Codex should never return transcript text, got %q", got)
	}
}

// ── StdoutAdapter ─────────────────────────────────────────────────────────────

func TestStdoutAdapter_AllNoops(t *testing.T) {
	a := adapter.StdoutAdapter{}
	if ev, _ := a.ParseStop(nil, false); ev != (adapter.StopEvent{}) {
		t.Error("StopEvent should be zero")
	}
	if ev, _ := a.ParseNotification(nil); ev != (adapter.NotificationEvent{}) {
		t.Error("NotificationEvent should be zero")
	}
	if ev, _ := a.ParseAfterAgent(nil); ev != (adapter.AfterAgentEvent{}) {
		t.Error("AfterAgentEvent should be zero")
	}
	if got := a.ExtractTranscript("/any"); got != "" {
		t.Errorf("ExtractTranscript should be empty, got %q", got)
	}
}

func TestClaudeNotificationSessionID(t *testing.T) {
	ev, err := adapter.ClaudeAdapter{}.ParseNotification([]byte(`{"message":"Claude needs your permission","transcript_path":"/t.jsonl","session_id":"6f75c202-a633-4804-8b23-5937aa47f17f"}`))
	if err != nil {
		t.Fatal(err)
	}
	if ev.SessionID != "6f75c202-a633-4804-8b23-5937aa47f17f" || ev.Message != "Claude needs your permission" {
		t.Fatalf("got %+v", ev)
	}
}

func TestOpenCodeReportsItsSession(t *testing.T) {
	ev, _ := adapter.OpenCodeAdapter{}.ParseStop([]byte(`{"stop_reason":"idle","message":"done","session_id":"ses_abc"}`), false)
	if ev.SessionID != "ses_abc" || ev.HookMessage != "done" {
		t.Fatalf("opencode stop: %+v", ev)
	}
}

func TestPiSessionIDFromTranscriptPath(t *testing.T) {
	const id = "01a1807b-d4cf-732f-a57d-cc9414b962bd"
	for path, want := range map[string]string{
		"/h/.pi/agent/sessions/--repo--/2026-10-12T04-10-46-928Z_" + id + ".jsonl": id,
		"": "", "/t": "", "/x/no-underscore.jsonl": "", "/x/a_b_c.jsonl": "",
	} {
		if got := adapter.PiSessionID(path); got != want {
			t.Errorf("PiSessionID(%q) = %q, want %q", path, got, want)
		}
	}
	ev, _ := adapter.PiAdapter{}.ParseStop([]byte(`{"stop_reason":"idle","message":"hi","transcript_path":"/s/2026_`+id+`.jsonl"}`), false)
	if ev.SessionID != id {
		t.Fatalf("got %+v", ev)
	}
}
