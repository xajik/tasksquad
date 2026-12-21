package provider

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"

	"github.com/tasksquad/daemon/logger"
)

// ClaudeCode is the provider for Anthropic's Claude Code CLI.
//
// Completion is signalled via a Stop hook → POST /hooks/stop (task finished).
// The hook config is passed per-invocation via SetupArgs' --settings flag
// (not written to <workDir>/.claude/settings.json — see Setup below).
//
// The daemon hook server (hooks/server.go) receives these and calls
// agent.Complete() accordingly.
type ClaudeCode struct{}

func (p *ClaudeCode) Name() string       { return "claude-code" }
func (p *ClaudeCode) CLIName() string    { return "claude" }
func (p *ClaudeCode) UsesHooks() bool    { return true }
func (p *ClaudeCode) Env(_ int) []string { return nil }

// Stdin pipes the prompt via stdin so account-login users (no API credits)
// can run non-interactively without the -p flag.
func (p *ClaudeCode) Stdin(prompt string) string { return prompt }

func (p *ClaudeCode) ExtraArgs() []string { return nil }

// Setup is a no-op for ClaudeCode: hook config is delivered per-invocation
// via SetupArgs instead of being written here. Writing hooks into
// <workDir>/.claude/settings.json used to mean ANY `claude` process launched
// in workDir — including one a user starts manually in a terminal — would
// inherit and fire this task's Stop hook, letting an unrelated session's
// transcript get misattributed to this task. See SetupArgs.
func (p *ClaudeCode) Setup(_ string, _ int, _ string, _ string) error {
	return nil
}

// tuiBlockMatchers lists the built-in tools that present a blocking,
// interactive TUI menu in the raw terminal (arrow-key navigation, no chat
// message involved) — confirmed via direct observation that no other hook
// fires while one of these is on screen. Extend this list if another such
// tool is confirmed (e.g. ExitPlanMode's approve/reject prompt looks like a
// similar case, but isn't confirmed yet).
var tuiBlockMatchers = []string{"AskUserQuestion"}

// lifecycleEvents are the Claude Code hooks forwarded to /hooks/event for
// session analytics (metrics.Lifecycle): tool latency and failures,
// permission denials, subagent runs, compactions, turn timing and why the
// session ended. Claude Code ignores event names it doesn't know, so an
// older CLI just reports less. SessionStart doesn't deliver to http hooks
// (verified against 2.1.296), so it goes through a curl command hook instead.
var lifecycleEvents = []string{
	"SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
	"PermissionDenied", "Notification", "SubagentStart", "SubagentStop", "PreCompact",
	"PostModelSwitch", "Stop", "StopFailure", "SessionEnd",
}

// lifecycleHookTimeout (seconds) caps each analytics hook. PreToolUse and
// UserPromptSubmit block until answered, so a wedged daemon must never stall
// the session for the 600s default.
const lifecycleHookTimeout = 5

// hooksJSON builds the Stop/StopFailure/PreToolUse/PostToolUse hook config,
// plus the analytics hooks in lifecycleEvents,
// pointing at the daemon's local hook server, with agentID/taskID embedded
// as query params so the hook server can route to the correct agent and
// reject stale events. PreToolUse/PostToolUse are scoped to
// tuiBlockMatchers and flip the "blocked on an interactive TUI prompt" flag
// shown in the inbox, which holds follow-ups back from the menu (see
// hooks/handlers.go handleTUIBlocked) — distinct from Stop/StopFailure,
// which report task completion.
func hooksJSON(hooksPort int, agentID, taskID string) ([]byte, error) {
	var preToolUse, postToolUse []any
	for _, matcher := range tuiBlockMatchers {
		preToolUse = append(preToolUse, map[string]any{
			"matcher": matcher,
			"hooks": []any{
				map[string]any{
					"type": "http",
					"url":  fmt.Sprintf("http://localhost:%d/hooks/tui-blocked?agent=%s&task_id=%s&state=on", hooksPort, agentID, taskID),
				},
			},
		})
		postToolUse = append(postToolUse, map[string]any{
			"matcher": matcher,
			"hooks": []any{
				map[string]any{
					"type": "http",
					"url":  fmt.Sprintf("http://localhost:%d/hooks/tui-blocked?agent=%s&task_id=%s&state=off", hooksPort, agentID, taskID),
				},
			},
		})
	}
	hooks := map[string]any{
		"Stop": []any{
			map[string]any{
				"matcher": "*",
				"hooks": []any{
					map[string]any{
						"type": "http",
						"url":  fmt.Sprintf("http://localhost:%d/hooks/stop?agent=%s&task_id=%s", hooksPort, agentID, taskID),
					},
				},
			},
		},
		"StopFailure": []any{
			map[string]any{
				"matcher": "*",
				"hooks": []any{
					map[string]any{
						"type": "http",
						"url":  fmt.Sprintf("http://localhost:%d/hooks/stop?agent=%s&task_id=%s&failure=true", hooksPort, agentID, taskID),
					},
				},
			},
		},
		"PreToolUse":  preToolUse,
		"PostToolUse": postToolUse,
	}
	eventURL := fmt.Sprintf("http://localhost:%d/hooks/event?agent=%s&task_id=%s", hooksPort, agentID, taskID)
	for _, event := range lifecycleEvents {
		hook := map[string]any{"type": "http", "url": eventURL, "timeout": lifecycleHookTimeout}
		if event == "SessionStart" {
			// A SessionStart command hook's stdout is injected into the model's
			// context, so curl's output must go nowhere.
			hook = map[string]any{"type": "command", "timeout": lifecycleHookTimeout, "command": fmt.Sprintf(
				"curl -s -m %d -X POST -H 'Content-Type: application/json' -H \"Authorization: Bearer $TSQ_HOOK_TOKEN\" --data-binary @- '%s' >/dev/null 2>&1 || true",
				lifecycleHookTimeout, eventURL)}
		}
		group := map[string]any{"matcher": "*", "hooks": []any{hook}}
		existing, _ := hooks[event].([]any)
		hooks[event] = append(existing, group)
	}
	for _, value := range hooks {
		for _, group := range value.([]any) {
			for _, entry := range group.(map[string]any)["hooks"].([]any) {
				h := entry.(map[string]any)
				if h["type"] == "http" {
					h["headers"] = map[string]string{"Authorization": "Bearer $TSQ_HOOK_TOKEN"}
					h["allowedEnvVars"] = []string{"TSQ_HOOK_TOKEN"}
				}
			}
		}
	}
	return json.Marshal(map[string]any{"hooks": hooks})
}

// SetupArgs writes this task's Stop/StopFailure/PreToolUse/PostToolUse hook
// config to a temp file scoped to this exact invocation (named after
// agentID+taskID, outside workDir) and returns the --settings flag pointing
// at it. Claude Code loads --settings in addition to any project/user
// settings, so this task's hooks never touch the shared
// <workDir>/.claude/settings.json a manually-run `claude` process in the
// same directory would also read.
func (p *ClaudeCode) SetupArgs(hooksPort int, agentID string, taskID string) []string {
	data, err := hooksJSON(hooksPort, agentID, taskID)
	if err != nil {
		logger.Error(fmt.Sprintf("[provider/claude-code] marshal hooks: %v", err))
		return nil
	}
	settingsPath := filepath.Join(os.TempDir(), fmt.Sprintf("tsq-settings-%s-%s.json", agentID, taskID))
	if err := os.WriteFile(settingsPath, data, 0644); err != nil {
		logger.Error(fmt.Sprintf("[provider/claude-code] write settings temp file: %v", err))
		return nil
	}
	logger.Debug(fmt.Sprintf("[provider/claude-code] Wrote per-task hooks to %s (port %d)", settingsPath, hooksPort))
	return []string{"--settings", settingsPath}
}
