package provider

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
)

func TestDetect_ByBinaryName(t *testing.T) {
	cases := []struct {
		command  string
		wantName string
	}{
		{"claude", "claude-code"},
		{"/usr/local/bin/claude", "claude-code"},
		{"agy", "agy"},
		{"/home/user/.local/bin/agy", "agy"},
		{"gemini", "agy"}, // retired: RetiredCommand stops it before it runs
		{"opencode", "opencode"},
		{"codex", "codex"},
		{"stdout", "stdout"},
	}
	for _, tc := range cases {
		p := Detect(tc.command, "")
		if p.Name() != tc.wantName {
			t.Errorf("Detect(%q, \"\").Name() = %q, want %q", tc.command, p.Name(), tc.wantName)
		}
	}
}

func TestDetect_OverrideWins(t *testing.T) {
	// Even if the binary is "claude", override forces agy.
	p := Detect("claude", "agy")
	if p.Name() != "agy" {
		t.Errorf("override ignored: got %q, want agy", p.Name())
	}
}

func TestDetect_OverrideCaseInsensitive(t *testing.T) {
	p := Detect("anything", "Antigravity")
	if p.Name() != "agy" {
		t.Errorf("override case-sensitivity: got %q, want agy", p.Name())
	}
}

func TestDetect_UnknownDefaultsClaude(t *testing.T) {
	p := Detect("some-unknown-tool", "")
	if p.Name() != "claude-code" {
		t.Errorf("unknown binary should default to claude-code, got %q", p.Name())
	}
}

func TestDetect_UnknownOverrideDefaultsClaude(t *testing.T) {
	p := Detect("claude", "totally-unknown-override")
	// unknown override falls through to binary detection
	if p.Name() != "claude-code" {
		t.Errorf("unknown override should fall back to binary detection, got %q", p.Name())
	}
}

func TestDetect_CommandWithArguments(t *testing.T) {
	// "claude --dangerously-skip-permissions" → binary is "claude"
	p := Detect("claude --dangerously-skip-permissions", "")
	if p.Name() != "claude-code" {
		t.Errorf("got %q, want claude-code", p.Name())
	}
}

func TestProvider_ClaudeCode_Basics(t *testing.T) {
	p := &ClaudeCode{}
	if p.Name() != "claude-code" {
		t.Errorf("Name() = %q", p.Name())
	}
	if !p.UsesHooks() {
		t.Error("ClaudeCode should use hooks")
	}
	// stdin-based: empty prompt passes via stdin
	stdin := p.Stdin("hello")
	if stdin == "" {
		t.Error("ClaudeCode.Stdin should return non-empty (stdin-based provider)")
	}
}

func TestProvider_ClaudeCode_SetupIsNoop(t *testing.T) {
	// Setup must not write into the shared, workDir-scoped settings file
	// anymore — that's what let an unrelated `claude` process in the same
	// directory inherit and fire another task's hooks.
	tmpDir := t.TempDir()
	p := &ClaudeCode{}
	if err := p.Setup(tmpDir, 7374, "agent-123", "task-456"); err != nil {
		t.Fatalf("Setup failed: %v", err)
	}
	if _, err := os.Stat(tmpDir + "/.claude/settings.json"); !os.IsNotExist(err) {
		t.Fatalf("Setup should not write %s/.claude/settings.json, got err=%v", tmpDir, err)
	}
}

func TestProvider_ClaudeCode_SetupArgsScopesHooksToInvocation(t *testing.T) {
	p := &ClaudeCode{}
	args := p.SetupArgs(7374, "agent-123", "task-456")
	if len(args) != 2 || args[0] != "--settings" {
		t.Fatalf("SetupArgs() = %v, want [--settings <path>]", args)
	}
	settingsPath := args[1]
	defer os.Remove(settingsPath)

	data, err := os.ReadFile(settingsPath)
	if err != nil {
		t.Fatalf("Failed to read %s: %v", settingsPath, err)
	}
	var settings map[string]any
	if err := json.Unmarshal(data, &settings); err != nil {
		t.Fatalf("Failed to parse %s: %v", settingsPath, err)
	}
	hooks, ok := settings["hooks"].(map[string]any)
	if !ok {
		t.Fatal("settings missing 'hooks' key")
	}
	if _, ok := hooks["Stop"]; !ok {
		t.Error("settings missing 'Stop' hook")
	}
	if _, ok := hooks["StopFailure"]; !ok {
		t.Error("settings missing 'StopFailure' hook")
	}
	if !strings.Contains(string(data), "agent=agent-123") || !strings.Contains(string(data), "task_id=task-456") {
		t.Errorf("settings hooks missing expected agent/task_id query params: %s", data)
	}
	if _, ok := hooks["PreToolUse"]; !ok {
		t.Error("settings missing 'PreToolUse' hook")
	}
	if _, ok := hooks["PostToolUse"]; !ok {
		t.Error("settings missing 'PostToolUse' hook")
	}
}

func TestProvider_ClaudeCode_SetupArgsPreToolUseMatchesAskUserQuestion(t *testing.T) {
	p := &ClaudeCode{}
	args := p.SetupArgs(7374, "agent-123", "task-456")
	settingsPath := args[1]
	defer os.Remove(settingsPath)

	data, err := os.ReadFile(settingsPath)
	if err != nil {
		t.Fatalf("Failed to read %s: %v", settingsPath, err)
	}
	var settings struct {
		Hooks struct {
			PreToolUse []struct {
				Matcher string `json:"matcher"`
				Hooks   []struct {
					URL string `json:"url"`
				} `json:"hooks"`
			} `json:"PreToolUse"`
			PostToolUse []struct {
				Matcher string `json:"matcher"`
				Hooks   []struct {
					URL string `json:"url"`
				} `json:"hooks"`
			} `json:"PostToolUse"`
		} `json:"hooks"`
	}
	if err := json.Unmarshal(data, &settings); err != nil {
		t.Fatalf("Failed to parse %s: %v", settingsPath, err)
	}

	if len(settings.Hooks.PreToolUse) != 2 || settings.Hooks.PreToolUse[0].Matcher != "AskUserQuestion" {
		t.Fatalf("PreToolUse = %+v, want the AskUserQuestion entry then the analytics entry", settings.Hooks.PreToolUse)
	}
	if analytics := settings.Hooks.PreToolUse[1]; analytics.Matcher != "*" || !strings.Contains(analytics.Hooks[0].URL, "/hooks/event?agent=agent-123&task_id=task-456") {
		t.Errorf("PreToolUse[1] = %+v, want * → /hooks/event", analytics)
	}
	if !strings.Contains(settings.Hooks.PreToolUse[0].Hooks[0].URL, "/hooks/tui-blocked") ||
		!strings.Contains(settings.Hooks.PreToolUse[0].Hooks[0].URL, "state=on") {
		t.Errorf("PreToolUse URL = %q, want /hooks/tui-blocked?...state=on", settings.Hooks.PreToolUse[0].Hooks[0].URL)
	}

	if len(settings.Hooks.PostToolUse) != 2 || settings.Hooks.PostToolUse[0].Matcher != "AskUserQuestion" {
		t.Fatalf("PostToolUse = %+v, want the AskUserQuestion entry then the analytics entry", settings.Hooks.PostToolUse)
	}
	if analytics := settings.Hooks.PostToolUse[1]; analytics.Matcher != "*" || !strings.Contains(analytics.Hooks[0].URL, "/hooks/event?agent=agent-123&task_id=task-456") {
		t.Errorf("PostToolUse[1] = %+v, want * → /hooks/event", analytics)
	}
	if !strings.Contains(settings.Hooks.PostToolUse[0].Hooks[0].URL, "/hooks/tui-blocked") ||
		!strings.Contains(settings.Hooks.PostToolUse[0].Hooks[0].URL, "state=off") {
		t.Errorf("PostToolUse URL = %q, want /hooks/tui-blocked?...state=off", settings.Hooks.PostToolUse[0].Hooks[0].URL)
	}
}

func TestProvider_Codex_Basics(t *testing.T) {
	p := &Codex{}
	if p.Name() != "codex" {
		t.Errorf("Name() = %q", p.Name())
	}
	if !p.UsesHooks() {
		t.Error("Codex should use hooks")
	}
	// Codex uses an interactive tmux session.
	if p.Stdin("prompt") != "prompt" {
		t.Error("Codex should receive the prompt through tmux")
	}
}

func TestProvider_Stdout_Basics(t *testing.T) {
	p := &Stdout{}
	if p.Name() != "stdout" {
		t.Errorf("Name() = %q", p.Name())
	}
	if p.UsesHooks() {
		t.Error("Stdout should not use hooks")
	}
}
