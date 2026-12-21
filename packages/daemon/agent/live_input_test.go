package agent

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/tasksquad/daemon/config"
)

func hook(t *testing.T, payload map[string]any) statusHook {
	t.Helper()
	raw, _ := json.Marshal(payload)
	var in statusHook
	if err := json.Unmarshal(raw, &in); err != nil {
		t.Fatal(err)
	}
	return in
}

func TestDescribeHook(t *testing.T) {
	cases := []struct {
		name    string
		payload map[string]any
		want    string
		ok      bool
	}{
		{"edit names the file only", map[string]any{"hook_event_name": "PreToolUse", "tool_name": "Edit", "tool_input": map[string]any{"file_path": "/Users/me/repo/src/api.ts"}}, "Editing api.ts", true},
		{"read", map[string]any{"hook_event_name": "PreToolUse", "tool_name": "Read", "tool_input": map[string]any{"file_path": "/a/b/README.md"}}, "Reading README.md", true},
		{"bash prefers its description", map[string]any{"hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": map[string]any{"command": "npm test", "description": "Run the unit tests"}}, "Run the unit tests", true},
		{"bash without description shows the program, not its arguments", map[string]any{"hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": map[string]any{"command": "API_KEY=sk-secret /usr/bin/curl -H 'Authorization: x' https://x"}}, "Running curl", true},
		{"subagent", map[string]any{"hook_event_name": "PreToolUse", "tool_name": "Task", "tool_input": map[string]any{"subagent_type": "Explore"}}, "Running subagent Explore", true},
		{"mcp tool", map[string]any{"hook_event_name": "PreToolUse", "tool_name": "mcp__github__create_issue"}, "Using create_issue (github)", true},
		{"unknown tool", map[string]any{"hook_event_name": "PreToolUse", "tool_name": "Frobnicate"}, "Using Frobnicate", true},
		{"tool finished", map[string]any{"hook_event_name": "PostToolUse", "tool_name": "Edit"}, "Thinking…", true},
		{"prompt starts", map[string]any{"hook_event_name": "UserPromptSubmit"}, "Thinking…", true},
		{"permission prompt", map[string]any{"hook_event_name": "Notification", "notification_type": "permission_prompt"}, "Waiting for permission", true},
		{"idle notification leaves the line alone", map[string]any{"hook_event_name": "Notification", "notification_type": "idle_prompt"}, "", false},
		{"turn end clears the line", map[string]any{"hook_event_name": "Stop"}, "", true},
		{"unrelated event", map[string]any{"hook_event_name": "SessionStart"}, "", false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			got, ok := describeHook(hook(t, c.payload))
			if got != c.want || ok != c.ok {
				t.Fatalf("describeHook = (%q, %v), want (%q, %v)", got, ok, c.want, c.ok)
			}
		})
	}
}

func TestDescribeHookTruncatesLongLines(t *testing.T) {
	got, _ := describeHook(hook(t, map[string]any{"hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": map[string]any{"description": strings.Repeat("word ", 100)}}))
	if n := len([]rune(got)); n != statusMaxChars || !strings.HasSuffix(got, "…") {
		t.Fatalf("len=%d %q", n, got)
	}
}

func TestClaimRepliesSkipsTypedIDsPerTask(t *testing.T) {
	a := New(config.AgentConfig{ID: "agent", Name: "live", Command: "claude"})
	a.st.taskID = "task-1"
	replies := []liveReply{{ID: "m1", Body: "one"}, {ID: "m2", Body: "two"}}
	if got := a.claimReplies(replies); len(got) != 2 {
		t.Fatalf("first claim = %d, want 2", len(got))
	}
	// The relay push and a heartbeat can both offer m2 before its ack lands.
	if got := a.claimReplies([]liveReply{{ID: "m2", Body: "two"}, {ID: "m3", Body: "three"}}); len(got) != 1 || got[0].ID != "m3" {
		t.Fatalf("second claim = %+v, want only m3", got)
	}
	a.unclaimReplies([]liveReply{{ID: "m3"}})
	if got := a.claimReplies([]liveReply{{ID: "m3"}}); len(got) != 1 {
		t.Fatal("an unclaimed reply must be deliverable again")
	}
	// A new task starts with a clean slate.
	a.st.taskID = "task-2"
	if got := a.claimReplies(replies); len(got) != 2 {
		t.Fatalf("new task claim = %d, want 2", len(got))
	}
}

func TestDeliverRepliesLeavesUndeliverableRepliesUnclaimed(t *testing.T) {
	cfg := &config.Config{}
	replies := []liveReply{{ID: "m1", Body: "hello"}}

	idle := New(config.AgentConfig{ID: "agent", Name: "idle", Command: "claude"})
	idle.st.taskID = "task-1"
	idle.deliverReplies(cfg, replies)
	if idle.st.deliveredMsgs["m1"] {
		t.Fatal("an idle agent must not claim a follow-up")
	}

	// Mid-turn typing needs a provider that queues input: Codex waits for the turn to end.
	codex := New(config.AgentConfig{ID: "agent", Name: "codex", Command: "codex", Provider: "codex"})
	codex.st.taskID = "task-1"
	codex.st.mode = ModeRunning
	codex.st.tmuxSession = "tsq-x"
	codex.deliverReplies(cfg, replies)
	if codex.st.deliveredMsgs["m1"] {
		t.Fatal("a running codex task must not take a follow-up mid-turn")
	}

	// Claude Code queues typed input, but not while a TUI prompt (AskUserQuestion) is on screen.
	claude := New(config.AgentConfig{ID: "agent", Name: "claude", Command: "claude"})
	claude.st.taskID = "task-1"
	claude.st.mode = ModeRunning
	claude.st.tmuxSession = "tsq-x"
	claude.st.tuiBlocked = true
	claude.deliverReplies(cfg, replies)
	if claude.st.deliveredMsgs["m1"] {
		t.Fatal("a follow-up must not be typed into a blocked TUI prompt")
	}
}

func TestParseRepliesDropsMalformedEntries(t *testing.T) {
	got := parseReplies([]any{
		map[string]any{"id": "m1", "body": "hi", "attachments": []any{map[string]any{"id": "a1"}}},
		map[string]any{"id": "", "body": "no id"},
		map[string]any{"id": "m3"},
		"junk",
	})
	if len(got) != 1 || got[0].ID != "m1" || len(got[0].Attachments) != 1 {
		t.Fatalf("parseReplies = %+v", got)
	}
}

func TestOnLifecycleHookResumesWaitingTask(t *testing.T) {
	a := New(config.AgentConfig{ID: "agent", Name: "live", Command: "claude"})
	a.st.taskID = "task-1"
	a.st.mode = ModeWaitingInput
	a.st.notifyPosted = true
	a.OnLifecycleHook([]byte(`{"hook_event_name":"UserPromptSubmit"}`))
	if a.st.ModeValue() != ModeRunning || a.st.notifyPosted {
		t.Fatalf("mode=%s notifyPosted=%v, want running and a fresh turn", a.st.ModeValue(), a.st.notifyPosted)
	}
	if a.st.promptStartedAt.IsZero() {
		t.Fatal("prompt start time not recorded")
	}
}

// Claude Code runs a hidden subagent (its prompt suggestion) after Stop; its
// SubagentStop must not bring "Thinking…" back.
func TestStatusLineStaysClearedAfterTheTurn(t *testing.T) {
	a := New(config.AgentConfig{ID: "agent", Name: "live", Command: "claude"})
	steps := []struct {
		payload map[string]any
		want    string
		ok      bool
	}{
		{map[string]any{"hook_event_name": "SubagentStop", "agent_id": "s0"}, "Thinking…", true},
		{map[string]any{"hook_event_name": "Stop"}, "", true},
		{map[string]any{"hook_event_name": "SubagentStop", "agent_id": "s1"}, "", false},
		{map[string]any{"hook_event_name": "PreToolUse", "tool_name": "Read", "agent_id": "s1"}, "", false},
		{map[string]any{"hook_event_name": "PreToolUse", "tool_name": "Read"}, "Reading a file", true},
		{map[string]any{"hook_event_name": "PostToolUse", "tool_name": "Read"}, "Thinking…", true},
		{map[string]any{"hook_event_name": "StopFailure"}, "", true},
		{map[string]any{"hook_event_name": "PostModelSwitch"}, "", false},
		{map[string]any{"hook_event_name": "UserPromptSubmit"}, "Thinking…", true},
	}
	for i, s := range steps {
		if got, ok := a.statusLine(hook(t, s.payload)); got != s.want || ok != s.ok {
			t.Fatalf("step %d %v = (%q, %v), want (%q, %v)", i, s.payload, got, ok, s.want, s.ok)
		}
	}
	a.statusLine(hook(t, map[string]any{"hook_event_name": "Stop"}))
	a.resetStatus()
	if _, ok := a.statusLine(hook(t, map[string]any{"hook_event_name": "PostToolUse"})); !ok {
		t.Fatal("a new session must start with an open turn")
	}
}
