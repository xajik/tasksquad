# tsq — TaskSquad Daemon

`tsq` is a lightweight Go daemon that connects your machine to the TaskSquad platform. It polls the server for pending tasks, executes them via a local AI CLI tool (Claude Code, Codex, OpenCode, or any stdout-based tool), streams output back in real time, and signals completion.

## How It Works

```
TaskSquad Server
      │
      │  poll /daemon/heartbeat every N seconds
      ▼
   tsq daemon  ──── tmux new-session ────▶  claude (in named tmux pane)
      │                                              │
      │          tmux pipe-pane → FIFO               │ raw PTY bytes
      │◀──── daemon reads FIFO (streaming) ──────────┘
      │
      │◀── HTTP Stop / Notification hooks ──────────── (claude-code provider)
      │
      │  POST /daemon/session/close
      ▼
TaskSquad Server  (task marked complete, log uploaded to R2)
```

1. On each heartbeat the server returns a pending task (if any).
2. The daemon opens a session, writes provider hook config, and spawns the CLI command inside a named tmux session (`ts-<taskID8>`). If tmux is absent, falls back to a PTY.
3. Output is streamed via a named FIFO (`/tmp/ts-<taskID8>.fifo`) connected to `tmux pipe-pane`. Lines are cleaned and pushed to the server in real time via `/daemon/push/:agentId`.
4. Completion is detected via **HTTP provider hooks** (preferred) or **process exit** (fallback). A `completing` guard prevents double-close regardless of which fires first.
5. The full session log is uploaded to R2 via a presigned URL returned by `/daemon/session/close`.
6. Live session viewing: `tmux attach-session -t ts-<taskID8>` while the task is running.

---

## Requirements

- Go 1.23+
- `claude` CLI on PATH (if using the `claude-code` provider)
- `tmux` on PATH (optional; enables live session viewing via `tmux attach-session`; falls back to PTY if absent)

---

## Installation

### Option A — Build from source

```bash
cd packages/daemon

# Build ./tsq binary
make build

# Install to ~/.local/bin without sudo
make install

# Add this to your shell config if ~/.local/bin is not already on PATH
export PATH="$HOME/.local/bin:$PATH"
```

Override the destination with `make install PREFIX=/your/prefix` or
`make install BINDIR=/your/bin`. This installs the CLI binary; it does not
replace or restart an installed `TaskSquad.app`.

### Option B — Cross-compile for all platforms

```bash
make build-all
# outputs: dist/tsq-darwin-arm64, dist/tsq-darwin-amd64, dist/tsq-linux-amd64
```

### Option C — Manual build

```bash
cd packages/daemon
go build -o tsq .
```

---

## Configuration

### Guided setup (recommended)

```bash
tsq init
```

This interactive wizard prompts for your API URL, agent token, work directory, and CLI command, then writes `~/.tasksquad/config.toml`.

### Manual config

Create `~/.tasksquad/config.toml`:

```toml
[server]
url = "https://api.tasksquad.ai"
poll_interval = 60   # seconds between heartbeats (default: 60)

[hooks]
port = 7374          # local HTTP port for provider hooks (default: 7374)

[[agents]]
id       = "agent_id_from_portal"    # unique agent ID from portal
name     = "my-agent"
command  = "claude"                  # CLI binary to run
work_dir = "~/Projects/my-repo"
# provider = "claude-code"           # auto-detected from command; uncomment to override
```

**Multiple agents** — add additional `[[agents]]` blocks:

```toml
[[agents]]
id       = "frontend-agent-id"
name     = "frontend-agent"
command  = "claude"
work_dir = "~/Projects/frontend"

[[agents]]
id       = "backend-agent-id"
name     = "backend-agent"
command  = "claude"
work_dir = "~/Projects/backend"
```

**`AGENTS.md`** — on startup, for each newly added agent, the daemon creates `AGENTS.md` in the root of its `work_dir`, or appends to the existing one, listing the `tsq` commands the agent can use. Only the section between the `TASKSQUAD` markers is managed (`agentsfile/`).

**Supervisor** (optional) — add a `[supervisor]` section to enable automatic recovery when an agent stalls. If this section is absent, the supervisor is completely disabled.

```toml
[supervisor]
command = "claude"                        # any CLI tool; flags supported
# command = "opencode -m ollama/gemma4:26b"
```

The supervisor monitors all running agents. If a task has had no hook activity for 10 minutes, it spawns a dedicated tmux session (`tsq-sup-<taskID>`) from `~/.tasksquad` — giving it direct access to all logs — runs the supervisor CLI in print mode, and delivers a verdict back to the daemon.

### Config fields

| Field | Required | Default | Description |
|---|---|---|---|
| `server.url` | Yes | — | TaskSquad API base URL |
| `server.poll_interval` | No | `60` | Heartbeat interval in seconds |
| `hooks.port` | No | `7374` | Local port for provider hook callbacks |
| `agents[].id` | Yes | — | Unique agent ID from the portal |
| `agents[].name` | Yes | — | Display name shown in portal |
| `agents[].command` | Yes | — | CLI command to execute (e.g. `claude`, `codex`) |
| `agents[].work_dir` | Yes | — | Working directory for the CLI process |
| `agents[].provider` | No | auto | Provider override: `claude-code`, `agy`, `opencode`, `codex`, `stdout` |
| `update.check` | No | `true` | Look for new releases every 6 hours |
| `update.auto` | No | `false` | Install them without asking, once no task is running |
| `supervisor.command` | No | — | CLI used for automatic recovery; section absent = supervisor disabled |

---

## Running

```bash
# Run with default config (~/.tasksquad/config.toml)
tsq

# Custom config path
tsq --config /path/to/config.toml

# Override API URL at runtime
tsq --api-url https://staging-api.example.com

# Print version and exit
tsq --version
```

Logs are written to both stdout and `~/.tasksquad/logs/daemon-YYYY-MM-DD.log`.

### Updating

```bash
tsq update --check   # is there a newer release?
tsq update           # download, verify and install it
```

The daemon looks for a new release every 6 hours and logs it. In the macOS app the menu bar icon shows `⬆`, and its menu and the Control Panel offer **Update**. The app, and with `update.auto = true` also the plain `tsq` (Linux servers, sandboxes), installs only once no task or Portal is open, then restarts itself. A plain `tsq` keeps the version it replaced as `tsq.previous` until its first heartbeat reaches the server; if the new version starts 3 times without getting there, it puts the previous one back and skips that release. Sandboxes set `update.auto = true`. See [RELEASING.md](RELEASING.md#self-update) for how it works.

### Checking a sandbox

```bash
tsq sandbox verify        # inside a sandbox: check it; on a Mac: check the Mac and list its sandboxes
tsq sandbox verify <vm>   # on the Mac: check one running sandbox
```

It only reads, shows the checks that failed (`--verbose` for all, `--json` for scripts) and exits 1 if there are any. The checks are in `cmd/sandbox/checks.json`, written from the list the macOS app sets sandboxes up with; see [Sandboxed agents](../macos/README.md#sandboxed-agents).

---

## Providers

Providers tell the daemon how to integrate with a specific CLI tool. The provider is **auto-detected from the command binary name** or can be set explicitly via `agents[].provider`.

| Provider | `command` keyword | Completion detection | Status |
|---|---|---|---|
| `claude-code` | `claude` | HTTP hooks (`Stop`, `Notification`) | Fully implemented |
| `opencode` | `opencode` | — | Stub (TODO) |
| `codex` | `codex` | Per-invocation `notify` | Interactive tmux, turn completion, follow-up |
| `agy` | `agy` | Command hooks in `.agents/hooks.json` | Antigravity CLI (replaces `gemini`): interactive tmux, turn completion, follow-up, resume |
| `stdout` | anything else | Process exit only | Stub |

### Claude Code (fully implemented)

Before spawning `claude`, the daemon writes native HTTP hooks into `<work_dir>/.claude/settings.json`:

```json
{
  "hooks": {
    "Stop": [{ "matcher": "*", "hooks": [{ "type": "http", "url": "http://localhost:7374/hooks/stop" }] }],
    "Notification": [{ "matcher": "*", "hooks": [{ "type": "http", "url": "http://localhost:7374/hooks/notification" }] }]
  }
}
```

- **Stop hook** fires when Claude finishes → daemon closes the session.
- **Notification hook** fires when Claude is waiting for user input → daemon marks the task `waiting_input`.

Existing `.claude/settings.json` keys are preserved; only the `hooks` key is overwritten.

### Hook server endpoints

The daemon runs a local HTTP server (default port `7374`) that receives provider callbacks:

Callbacks require the private per-port capability in `~/.tasksquad/hooks-<port>.token`
(mode `0600`), sent as `Authorization: Bearer <capability>`. Generated provider
hooks and CLI/native clients supply it automatically. Browser Origins and
non-loopback Host headers are rejected. Restart after updating; custom hook
clients must add the header. Never commit capability files or Claw's local hook
settings. Manual supervisor runs are available in the native app, not through
browser-to-loopback requests.

| Method | Path | Description |
|---|---|---|
| `POST` | `/hooks/stop` | Claude Code Stop event — closes the current session |
| `POST` | `/hooks/notification` | Claude Code Notification event — marks task as waiting for input |
| `POST` | `/hooks/supervisor` | Supervisor verdict delivery (status, summary, found, action) |
| `POST` | `/hooks/codex` | Codex turn completion (task-scoped, deduplicated) |

---

## Supervisor

The optional supervisor automatically recovers stalled agents. Add a `[supervisor]` section to `config.toml` to enable it; omitting the section disables it entirely (no fallback auto-detection).

```toml
[supervisor]
command = "claude"
# command = "opencode -m ollama/gemma4:26b"   # flags are supported
```

**How it works:**

1. Every 60 seconds the supervisor checks all `running` agents.
2. If a task has had no hook activity for **10 minutes**, a tmux session `tsq-sup-<taskID>` is spawned from `~/.tasksquad` (giving direct access to all logs).
3. The supervisor CLI receives a context prompt (agent name, task ID, tmux snapshot, log path) and is expected to investigate and post a verdict to `POST /hooks/supervisor`.
4. The daemon acts on the verdict:
   - `working_fine` → posts a progress note to the task thread
   - `resolved` / `cannot_help` → reports the supervisor's findings to the worker
5. If the supervisor exits without posting a verdict 5 consecutive times, the daemon escalates the task.

**Verdict payload** (posted by the supervisor CLI via `/tsq-supervisor` skill):

```json
{
  "task_id": "01JQZF3XKB…",
  "status": "resolved",          // "working_fine" | "resolved" | "cannot_help"
  "summary": "Sent '2' to dismiss Antigravity rate-limit prompt",
  "found": "Antigravity rate limit",
  "action": "Sent keystroke '2' to tmux session"
}
```

---

## Agent modes

Each agent is a state machine with three modes:

| Mode | Description |
|---|---|
| `idle` | No active task; heartbeat is polling for work |
| `running` | CLI process is executing a task; output is being streamed |
| `waiting_input` | Agent paused; user reply required to continue |

---

## Package structure

```
packages/daemon/
├── main.go            # Entry point: init wizard, agent startup, hook server, UI stub
├── Makefile           # build / build-all / install / clean
├── go.mod
├── agent/
│   └── agent.go       # Per-agent state machine and task lifecycle
├── api/
│   └── api.go         # HTTP client (Post, Get, PutBytes) with X-TSQ-Token auth
├── config/
│   └── config.go      # TOML config loader + fsnotify hot-reload watcher
├── hooks/
│   └── server.go      # Local HTTP hook server (Stop, Notification, Supervisor, Codex endpoints)
├── logger/
│   └── logger.go      # Structured logger → stdout + daily log file
├── provider/
│   ├── provider.go    # Provider interface + Detect() auto-detection
│   ├── claudecode.go  # Claude Code: writes .claude/settings.json hooks
│   ├── opencode.go    # OpenCode stub (TODO)
│   ├── codex.go       # Codex TUI and per-invocation notify
│   ├── agy.go         # Antigravity CLI: writes .agents/hooks.json
│   └── stdout.go      # Generic stdout fallback (process-exit only)
├── supervisor/
│   ├── supervisor.go  # Supervisor struct, Monitor loop, verdict handling
│   └── spawn.go       # Tmux session spawning, prompt building, CLI resolution
├── ui/
│   └── ui.go          # Systray UI stub (headless for now; see file for full plan)
└── session_test.go    # Integration test: spawns claude, captures Stop hook
```

---

## Development

### Run tests

```bash
cd packages/daemon

# Unit tests (none yet — stubs in place)
go test ./...

# Integration test — spawns real `claude` binary, requires Claude CLI installed and authed
go test -v -tags integration -run TestClaudeCodeSession -timeout 120s ./...
```

The integration test:
1. Spins up a temp work dir and a free-port hook server.
2. Writes `.claude/settings.json` with Stop/Notification hooks.
3. Spawns `claude -p "Reply with exactly one word: DONE"`.
4. Waits for the Stop hook or process exit (90s timeout).
5. Writes a session record to `~/.tasksquad/logs/test-session-<unix>.txt`.

### Hot-reload config

The daemon watches `~/.tasksquad/config.toml` via `fsnotify`. Edit the file while `tsq` is running — changes take effect on the next heartbeat tick without restarting.

### Logs

```
~/.tasksquad/logs/daemon-YYYY-MM-DD.log        # daily daemon log
~/.tasksquad/logs/supervisor/<taskID>.log      # per-task supervisor log (when supervisor is enabled)
~/.tasksquad/logs/test-session-*.txt           # integration test session records
~/.tasksquad/projects/<project>/troubleshooting.md  # per-project notes read by the supervisor
```

---

## API reference

All requests use header `X-TSQ-Token: <agent token>`.

| Method | Path | Direction | Notes |
|---|---|---|---|
| `POST` | `/daemon/heartbeat` | daemon → server | Body: `{status}`. Response: `{agent_id?, task?}` |
| `POST` | `/daemon/session/open` | daemon → server | Body: `{task_id}`. Response: `{session_id}` |
| `POST` | `/daemon/session/close` | daemon → server | Body: `{session_id, status, final_text}`. Response: `{upload_url?}` |
| `POST` | `/daemon/push/:agentId` | daemon → server | Body: `{type, lines}` — streams output to SSE viewers |
| `PUT` | `{presigned_url}` | daemon → R2 | Direct upload, no auth header |

---

## Makefile targets

| Target | Description |
|---|---|
| `make build` | Build `./tsq` for the current platform |
| `make build-all` | Cross-compile for macOS arm64/amd64 and Linux amd64 into `dist/` |
| `make install` | Build and install to `~/.local/bin/tsq` (override with `PREFIX` or `BINDIR`) |
| `make clean` | Remove `./tsq` and `dist/` |

---

## Roadmap

- [ ] OpenCode provider — verify hook config format and implement `Setup()`
- [x] Codex provider — interactive tmux and per-invocation notify routing
- [ ] Systray UI — `github.com/getlantern/systray` (requires CGo + platform deps)
- [ ] Config hot-reload propagation to running agents
- [ ] One-line install script (`install.sh`)

## Codex workflows

Configure `command = "codex"` and install tmux, sh, and curl. Authenticate with
`codex login` first. TaskSquad launches the interactive CLI, sends the prompt
through tmux, and passes a task-specific `-c notify=[...]` argv array. It does
not edit personal Codex configuration and respects `CODEX_HOME` through the CLI.
The notify program receives JSON as an argument, not stdin.

Each completed turn posts the assistant response and leaves the session waiting
for a web reply. Completing or cancelling the task kills its tmux session.
The live terminal accepts input during Codex turns so users can answer approval
prompts; notify reports completed turns, not intermediate approval requests.
Existing Codex permissions and hook trust remain in force.

An agent CLI that opens on a question never reaches its prompt, so TaskSquad
handles startup prompts the same way every time. Each Codex run also gets
`-c projects."<work_dir>".trust_level="trusted"` and
`-c check_for_update_on_startup=false`, so the agent's own folder never asks for
trust and no update notice appears; neither is saved to `config.toml`. While a
task runs, the daemon checks its screen every 5 seconds. A prompt counts only
while its text is in the last 40 lines and a selection cursor (`❯`/`›`) points at
one of its options, so a reply that quotes the text is left alone (a key pressed
mid-turn would interrupt it). It answers only prompts whose Esc turns
something down: Codex's "Hooks need review" (continue without trusting, so new
hooks don't run) and Claude Code's external CLAUDE.md imports (disabled). It
never gives trust. Any other startup prompt (folder trust, Claude Code's bypass
warning) is shown in the portal as "Agent is waiting on a terminal prompt" for
you to answer in the live terminal.

A task also has to show that its CLI took the prompt: a lifecycle hook for the
task (Claude Code, agy, OpenCode, Claw) or, for Codex, its session file for the
work dir under `~/.codex/sessions`. A sign-in screen fails the task at once. If
nothing shows the CLI started within 2 minutes (10 when you were asked to answer
a prompt), the task fails with a message naming the prompt or quoting the end of
the screen, instead of waiting forever. Pi and stdout commands are not gated.

Skills use `.agents/skills/<name>/SKILL.md`; synced custom agents use
`.codex/agents/<name>.toml`. Commands are also exposed as skills named
`source-command-<name>` so they cannot overwrite ordinary skills. Invoke them
with `$source-command-<name>`. TaskSquad translates `/tsq-*` skill references
to `$tsq-*` in task prompts, replies, and close steps.

Supervisor and dreaming jobs use `codex exec` with a workspace-write sandbox.
They retain configured CLI flags; commands requiring permissions outside that
sandbox can fail and must be configured explicitly by the operator. Native
Windows requires a compatible tmux/sh environment such as WSL.

Run `make test` for regression coverage. To exercise two actual Codex turns,
response hooks, web-reply dispatch, terminal relay output, and cleanup using a
local API fixture: `make test GOFLAGS=-run=TestCodexLiveTwoTurns TSQ_CODEX_LIVE=1`.
This opt-in test uses the installed authenticated CLI and consumes model usage.
