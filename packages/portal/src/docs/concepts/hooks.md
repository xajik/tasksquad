---
title: Lifecycle Hooks
description: Documentation for the daemon's internal HTTP hook server that receives lifecycle events from AI providers.
tags: [hooks, daemon, providers, architecture]
order: 4
---

# Lifecycle Hooks

The TaskSquad daemon implements a local HTTP hook server (default port 7374) that acts as a bridge between external AI CLI
tools and the TaskSquad platform. This server allows the daemon to receive real-time events like task completion, user input
requests, and turn-based responses.

## Overview

When an agent is launched, the daemon configures the underlying provider (e.g., Claude Code, Antigravity) to call specific HTTP
endpoints on the local hook server. These hooks enable the daemon to:
- **Pause or stop sessions** when the model finishes its task or crashes.
- **Update task state** to "Waiting for Input" when the model requires user interaction.
- **Stream intermediate responses** for long-running or multi-turn sessions.

## Supported Endpoints

### `POST /hooks/stop`
Signals that the session has finished or encountered a fatal error.
- **Parameters**: `agent`, `task_id`, `provider`, `failure` (boolean).
- **Effect**: Moves the agent from `running` to `completed` or `crashed`.

### `POST /hooks/notification`
Signals that the agent is waiting for user input.
- **Parameters**: `agent`, `task_id`, `provider`.
- **Effect**: Updates the task status to "Waiting for Input" in the portal.

### `POST /hooks/after_agent`
For providers that report single model turns. No bundled provider uses it.
- **Parameters**: `agent`, `task_id`, `provider`.
- **Effect**: Posts intermediate responses to the task thread without pausing the session.

### `POST /hooks/opencode`
Receives generic lifecycle events from the OpenCode plugin.
- **Payload**: `{"type": "..."}`.
- **Effect**: Currently log-only — event type and agent name are recorded to the daemon log.

### `POST /hooks/codex`
Specific endpoint for the Codex provider to report turn completion.
- **Payload**: `{"type": "agent-turn-complete", "thread-id": "...", "turn-id": "...", "last-assistant-message": "..."}`

## Provider Integrations

### Claude Code
Claude Code is configured via `.claude/settings.json` with HTTP hooks for `Stop` and `StopFailure` events.
```json
{
  "hooks": {
    "Stop": [{ "matcher": "*", "hooks": [{ "type": "http", "url": "http://localhost:7374/hooks/stop?..." }] }]
  }
}
```

### Antigravity CLI
Antigravity CLI (`agy`, the successor of Gemini CLI) uses command hooks in `.agents/hooks.json`. TaskSquad manages the
`tasksquad` entry and keeps every other hook in the file. The commands run `curl` and do nothing outside a TaskSquad task:
- `Stop` posts to `/hooks/stop`. The daemon ignores it for subagents and while background commands are still running,
  because `agy` continues by itself after those.
- `PreToolUse`/`PostToolUse` for `ask_question` post to `/hooks/tui-blocked`, so you can answer in the live terminal.
- All events also post to `/hooks/event` for session analytics.

The daemon trusts the agent's `work_dir` for that session only. Install `agy` and sign in by running it once, then set
`command = "agy --dangerously-skip-permissions"`. Skills live in `.agents/skills`. An agent whose command is still
`gemini` fails its tasks with a message that says how to switch.

### OpenCode
OpenCode uses a TypeScript plugin (`.opencode/plugins/tasksquad.ts`) that listens to internal events like `session.idle` and
`message.part.updated` to aggregate responses and POST them back to the daemon.

### Codex
TaskSquad passes an invocation-scoped `-c notify=[...]` argument to Codex.
The callback receives JSON as its final argument, posts to `/hooks/codex` with
`agent` and `task_id`, and leaves personal configuration unchanged. The daemon
pins the CLI thread, ignores stale or duplicate turn events, posts the response,
and pauses for a web reply. During session close, callbacks advance the close
steps instead.

Codex runs inside tmux. Users can answer approval prompts in the live terminal;
notify does not report intermediate approvals. Skills live in `.agents/skills`,
and custom agents are TOML files in `.codex/agents`.

## Internal Hooks

The daemon also exposes hooks for internal components to report progress:
- **`POST /hooks/supervisor`**: Used by the supervisor agent to report verdicts (e.g., `resolved`) back to the platform.
- **`POST /hooks/skill`**: Allows an agent to "push" a newly learned skill to the server from within a running session.
- **`POST /hooks/trigger-supervisor`**: Manually launches a supervisor session for a specific `task_id`, bypassing the normal 10-minute inactivity wait. Requires `[supervisor]` to be configured; returns `409` if supervision is already active for that task.

## References

- [OpenCode Plugins](https://opencode.ai/docs/plugins/)
- [Codex Hooks](https://developers.openai.com/codex/hooks)
- [Antigravity Hooks](https://antigravity.google/docs/hooks/)
- [Claude Code Hooks](https://code.claude.com/docs/en/hooks#notification)
- [OpenClaw Automation](https://docs.openclaw.ai/automation/hooks)


## Local hook authentication

Hook callbacks are native local requests. Both daemons reject browser Origins,
non-loopback Host headers and methods other than POST before dispatch. Every
callback also needs the per-port capability in `~/.tasksquad/hooks-<port>.token`
(owner-only, mode `0600`). The file is shared by the Go and Swift daemons.
Generated provider hooks and the native/CLI clients attach it automatically;
custom clients must send `Authorization: Bearer <capability>`. Never send a
Firebase or cloud CLI token to this local server.

Restart the daemon after updating so it creates the capability, then start new
provider sessions. The web portal cannot invoke local hooks; use the native app
for manual supervisor runs. Automatic supervision is unchanged.

Claude HTTP hooks resolve `TSQ_HOOK_TOKEN` from their process environment using
`headers` and `allowedEnvVars`. Shell and plugin callbacks use that same variable.
Claw's body-less callbacks use a query capability in its owner-only
`.agent/settings.local.toml`; never commit that local file or log its URLs.
