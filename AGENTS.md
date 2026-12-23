# AGENTS.md

This file provides guidance to AI coding agents (Claude Code, Codex, etc.) when working with code in this repository.

# TaskSquad

Coordination layer for teams of humans and AI agents. Agents run as a local daemon on user machines, execute tasks via a configured CLI (Claude Code, Codex, Antigravity, OpenCode, Claw, Pi, or any stdout-based tool), and stream results to a cloud API. Humans work through an email-style inbox on the web, iOS, or macOS clients.

## Products and repo layout

```
packages/
  daemon/   Go — `tsq`, the daemon users install (CLI + Go macOS menu-bar app). Linux/production reference implementation.
  worker/   TypeScript — Cloudflare Worker API (D1, R2, KV, Durable Objects). Every client talks to this.
  portal/   TypeScript/React — web portal at tasksquad.ai (Vite + Tailwind v4 + shadcn/Radix, Cloudflare Pages)
  tsq-core/ Swift — daemon engine + `tsq` CLI (TaskSquadCore, TaskSquadCLI): identical source on macOS and Linux
  macos/    Swift — native macOS app = tsq-core engine + macOS platform layer + portal UI in one process ("TaskSquad.app")
  linux/    Swift — Linux `tsq` (CLI + headless daemon) = tsq-core + Linux platform layer; no UI. Not shipped yet: Go stays the Linux daemon
  ios/      Swift — iOS portal app (XcodeGen project; no daemon)
  mobile/TaskSquadPortal/  Swift package shared by ios/ and macos/: portal API client, workspace store, terminal session
```

How the pieces relate:

- **Two daemons.** `packages/daemon` (Go) is the shipping daemon and the compatibility oracle. `packages/tsq-core` is an independent Swift reimplementation of the daemon (`TaskSquadCore`: engine, polling, providers, tmux, crypto; `TaskSquadCLI`: every `tsq` command). It has no OS-specific code: anything that differs per OS (process spawn, loopback HTTP, secret store, screenshots, WebSocket, autostart, wake lock) goes through `PlatformServices` (`Platform.swift`), which each OS layer installs at launch — `packages/macos/Sources/TaskSquadMacPlatform` for macOS, `packages/linux/Sources/TaskSquadLinuxPlatform` for Linux. Core writes JSON only through `GoJSONValue` (byte-identical to Go's encoding/json on every OS), never `JSONSerialization`. Its tests live in `tsq-core/Tests/Shared` and are compiled by each OS package through the `Tests/*/Shared` symlinks, so the same suite (Go-oracle goldens included) runs on macOS and, in CI, on Linux. `packages/macos` adds that platform layer **plus** a native portal UI (`TaskSquad` target: `Customer*.swift` files mirror the web portal's sections). It is still work in progress — see `packages/macos/COMPATIBILITY.md` for parity gates. Do not retire or diverge from Go behaviour based on the Swift build.
- **Both daemons share on-disk state**: `~/.tasksquad/config.toml`, `device-id`, `daemon.lock` (BSD `flock`, never unlink it), `logs/`, `tasks/`, and the login Keychain service `tasksquad-daemon`. Swift must write values the Go daemon can read. `make test-compatibility` (in `packages/macos`) builds `tsq-core/Tests/GoReference` against the real Go config/crypto packages to verify this.
- **Three portal clients** — web (`portal/`), macOS (`macos/Sources/TaskSquad/Customer*`), iOS (`ios/`) — all hit the same worker API. The two Swift clients share `mobile/TaskSquadPortal` (both `packages/ios/project.yml` and `packages/macos/Package.swift` reference it by path), so changes there affect both apps. The package has four products — `TaskSquadPortalAPI` (HTTP transport + `JSONValue`, plain Foundation, used by tsq-core), `TaskSquadPortal` (API, stores, policy), `TaskSquadDesign` (tokens, icons) and `TaskSquadPortalUI` (shared SwiftUI). The iOS/macOS unification is in progress; `packages/mobile/TaskSquadPortal/MIGRATION.md` tracks status and resume steps.
- **`DESIGN.md`** at the repo root is the shared design spec (colors, type, spacing, radius, light + dark themes) for every UI. Web tokens live in `portal/src/index.css`; macOS tokens in `macos/Sources/TaskSquad/Design/Theme.swift`.

## Version control — always use GitButler (`but`) instead of `git`

**Always use `but` (GitButler CLI) instead of `git` for all version-control workflows** (status, diffs, branching, committing, amending, pulling, pushing). Never run `git status`, `git add`, `git commit`, `git checkout`, `git switch`, `git branch`, `git rebase`, `git merge`, or `git stash` — mutating Git directly breaks GitButler's workspace model (`gitbutler/workspace`). Read-only `git log`, `git show`, `git blame`, and revision-range `git diff` are safe for inspecting history, but prefer `but status` and `but diff` for active workspace work.

### How Parallel Branches work

GitButler lets multiple branches and multiple coding agents share **one working directory** simultaneously without switching branches or creating worktrees (`docs.gitbutler.com/parallel-branches`):

- **Combined workspace (`gitbutler/workspace`):** All applied branches live in the folder at the same time (represented in Git as a merge commit on `gitbutler/workspace`, or as the single active branch when only one stack is applied).
- **Independent lanes in one folder:** Changes in the uncommitted area (`@`) are explicitly assigned per file or hunk to the branch they belong to when you commit.
- **Parallel agents:** Assume other agents or uncommitted tasks may share this working tree. Use a dedicated branch for your task and **never commit, amend, move, push, or discard files/hunks that do not belong to your session** (`but commit` without file/hunk IDs commits *everything* uncommitted — always pass explicit IDs or paths when unrelated changes exist).

### Essential `but` workflow

Every object in `but status` / `but diff` has a short **CLI ID** (first token on each line) you pass to mutations:

```bash
# 1. Inspect workspace state, branches, commits, and CLI IDs
but status                      # overview of @ [uncommitted] + applied stacks/branches
but status -fv                  # include committed file IDs
but diff                        # uncommitted diffs with <file-id> and <file-id>:<hunk-id>
but diff <branch-name>          # inspect changes on a single branch only

# 2. Commit ONLY your changes to a parallel branch (creates branch if new)
but commit -b <branch-name> -m "<message>" <file-or-hunk-id> [...]

# 3. Manage parallel & stacked branches
but branch                      # list applied and unapplied branches
but branch new <name>           # create an independent parallel branch
but branch new <name> --above <parent>   # stack a dependent branch above <parent>
but unapply <branch-name>       # hide a branch from the folder without deleting it
but apply <branch-name>         # bring an unapplied branch back into the workspace

# 4. Edit local history, sync, and recover
but amend -t <commit-id> <file-or-hunk-id> [...]   # fold a fix into an existing commit
but move <commit-or-branch> --above <target>       # reorder or restack (--unstack to detach)
but pull                        # rebase applied branches onto latest target (use --check first to preview)
but push <branch-name>          # push branch (only when asked)
but pr new <branch-name> -m "<title>"              # create PR (only when asked)
but undo                        # undo the last GitButler operation (see `but oplog`)
```

- Pass `--status-after` to a mutation only when a follow-up step needs updated CLI IDs; pass `--json` for structured output.
- If a file contains changes for two different tasks, split by hunk ID (`<file-id>:<hunk-id>`) rather than committing the whole file.
- See `but help` or `but skill concepts` / `but skill examples` for full command details.

## Commands

```bash
make test                      # root: daemon + portal + worker; macos test-compatibility too on Darwin
make bump [minor|major]        # bump every product's version (patch default) — scripts/bump.py

# Go daemon (packages/daemon)
make dev                       # air hot-reload
make build                     # go build -o tsq .
make test                      # CGO_ENABLED=0 go test ./...
go test ./agent -run TestName  # single test

# Worker (packages/worker)
bun run dev                    # wrangler dev --local
bun run build                  # wrangler deploy --dry-run (CI "build")
bun run test                   # vitest;  bunx vitest run src/routes/memory.test.ts -t "name" for one test
bun run models                 # model check models/*.tla.ts with TLA-ts (https://www.tla-ts.com/llms.txt)
make migrate-local | make migrate          # apply D1 migrations local | production
make new-migration name=add_something

# Web portal (packages/portal)
bun run dev                    # vite, localhost:5173
bun run build                  # SEO manifest + tsc -b + vite build — fails hard on any TS error
bun run test | bun run lint

# macOS native (packages/macos) — Darwin only
make build | make dev          # swift build / run debug binary
make test                      # swift test;  swift test --filter TestClassName for one
make test-compatibility        # builds Go reference oracle, then Swift tests
make test-ui                   # offscreen UI renders → .build/ui-artifacts/
make app-check | make install  # universal .app + checks | install ~/Applications/TaskSquad.app

# iOS portal (packages/ios) — needs xcodegen; project file is generated
make build | make test         # xcodegen generate + xcodebuild on iPhone 17 Pro / iOS 26.1 simulator
make e2e-contract              # starts scripts/workspace_fixture.py on :18743, runs UI tests against it

# Shared Swift package (packages/mobile/TaskSquadPortal)
swift test
```

## Deploys

GitHub Actions, gated by path filters — a commit only triggers workflows for packages it touches:

- **Worker** (`deploy-worker.yml`, push to `main` on `packages/worker/**`) → `wrangler deploy`. Apply D1 migrations (`make migrate`) **before** pushing worker code that depends on them.
- **Portal** (`portal.yml`, `packages/portal/**`) → build then `wrangler pages deploy`. **Any TypeScript error fails the deploy silently** — the site keeps serving the previous build. Always run `bun run build` locally before trusting a portal change is live.
- **Go daemon** (`daemon.yml`) → GoReleaser on `v*` tag push only. Merging to `main` does not reach installed `tsq` binaries until a tag is cut.
- **tsq-core Linux** (`tsq-core-linux.yml`, PR/push for `packages/tsq-core/**`, `packages/linux/**` or the portal API) → builds the Linux `tsq` and runs the shared suite on LinuxPlatform in the `swift:6.4.0` container. No release.
- **macOS native** (`macos-native.yml` on PR/push for `packages/macos/**`, `packages/tsq-core/**`, `packages/mobile/**` or `packages/daemon/**`; preview/stable are manual `workflow_dispatch` with `X.Y.Z-preview.N` / `X.Y.Z`) → separate `macos-v*` releases. They never touch Go `v*` releases or the Homebrew cask.
- **iOS** has no CI deploy.

## Architecture facts worth knowing before touching daemon↔worker↔client code

- **The daemon polls; nothing pushes to it.** Heartbeats hit `/daemon/heartbeat/batch` every `poll_interval` (default 60s). It learns about new work on the next poll.
- **Daemon and user requests race on task and portal status.** Between a handler's read and its write, the user can close the task or the CLI can die, so put the condition in the `UPDATE` itself (`TASK_IS_OPEN`, `TASK_HAS_LIVE_SESSION` in `worker/src/statuses.ts`). `worker/models/*.tla.ts` model these handlers one D1 statement per action: change the model together with the handler, never weaken a property to make it pass, and replay any counterexample in `worker/src/routes/task-races.test.ts`.
- **The web portal polls too** (`setInterval`, 2s Pro / 5s free) for task/message updates. There is no SSE in the task flow.
- **Task execution**: daemon spawns the provider CLI in a named tmux session (falls back to PTY without tmux), reads output via `tmux pipe-pane` → FIFO, detects completion via provider HTTP hooks (preferred) or process exit, then `POST /daemon/session/close` and uploads the log to R2 via presigned URL.
- **Live terminal output streams over WebSocket**, not polling: `daemon/agent/terminal_relay.go` dials `worker/src/terminal/relay.ts` (`TerminalRelay` Durable Object), which fans out raw PTY bytes to viewers (xterm.js on web, SwiftTerm on iOS/macOS). Regular tasks (`lifecycle.go`) and Portals (`portal.go`) share the same relay and DO class.
- **Auth header split**: daemon requests carry `Authorization: Bearer <token>` (90-day `tsq_cli_*` token or a Firebase ID token — `withFirebaseAuth` in `worker/src/auth.ts` accepts either) **and** `X-TSQ-Agent: <agentID>`. Both are required for every `daemonRoute`-wrapped endpoint, including the WebSocket upgrade. Mobile clients sign in via browser + PKCE code exchange (`MobileAuthFlow.swift`, `PortalAPI.swift`).
- **Self-update** (`daemon/update/`, Swift `MacAppUpdater.swift` + `UpdateModel.swift`) reads the GitHub release list directly and finds files by name, so release asset names and tag prefixes (`v*` Go, `macos-v*` native) are an interface with installed versions. It never stops running tasks. See `daemon/RELEASING.md#self-update`.
- **Kill switch** (`worker/src/routes/kill-switch.ts`): `kill_switch` on `users`, `teams` and `agents`. A heartbeat it covers answers `kill: true` (plus `reset`, for daemons too old to know it), and every `daemonRoute` returns 403. Both daemons (`daemon/killswitch.go`, `DaemonEngine.kill`) then close all `tsq-*` tmux sessions, disable autostart (and the sandbox's keepalive timer), leave `~/.tasksquad/killed` so the macOS app doesn't start its daemon at launch, and exit. Anything new that restarts a daemon must respect this.
- **Revoke access** (`worker/src/routes/revoke-access.ts`, checks in `auth.ts`) is separate from the kill switch: it makes logins invalid and stops nothing. `users.daemons_revoked_at` and `agents.access_revoked_at` are compared with when the person **signed in** (`user_cli_tokens.signed_in_at`, Firebase `auth_time`), never with when a token was minted: daemons renew their own tokens, so every new way to mint one must pass `signedInAt` on. A revoked daemon gets `401 access_revoked` on its heartbeat and deletes its login; a revoked agent gets `stop_pulling` there and 403 elsewhere. A kill switch is still answered first.
- **Portals** (`daemon/agent/portal.go`, `worker/src/routes/portals.ts`, `portal/src/pages/Portals.tsx`) open a bare interactive tmux session streamed to the client. Pro-only, max 3 concurrent per team. Session name `tsq-portal-<first8CharsOfID>` — the prefix matters (see orphan sweep below).

## Gotchas discovered the hard way

- **`addCors()` in `worker/src/index.ts` must not rebuild WebSocket-upgrade responses.** `new Response(res.body, …)` silently drops Cloudflare's `webSocket` property, breaking every WS upgrade while still returning a successful-looking 101 (daemon sees `websocket: bad handshake`, no server error). It short-circuits on `res.webSocket`; keep that guard when touching `addCors` or adding WS routes.
- **FIFO reads for `pipe-pane` must not stay `O_NONBLOCK` once a writer connects.** `portal.go` opens non-blocking only to bound the wait for the writer; afterwards an idle pane makes `Read()` return `EAGAIN`, which looks like the session ended. Call `syscall.SetNonblock(fd, false)` — `os.File.Fd()` alone does not reliably do this.
- **The orphan sweep (`daemon/orphan/orphan.go`, on startup + hourly) kills any `tsq-*` tmux session not in the `sessions` table.** Portal (`tsq-portal-*`) and supervisor (`tsq-sup-*`) sessions are explicitly excluded. Any new tmux naming pattern needs the same exclusion or its own state lookup. The Swift engine shares tmux and lock files, so keep naming consistent across both daemons.
- **Portal PWA precache limit is 2 MiB** (`vite-plugin-pwa` `injectManifest.maximumFileSizeToCacheInBytes`). A big dependency can fail `vite build` *after* `tsc` passed.
- **Lockfiles**: `bun.lock` at the root and `package-lock.json` in several packages coexist. CI uses `bun install`; don't assume they're in sync.
- **macOS native and Go must interoperate**: the Swift config editor edits the same `config.toml` text in place (preserving comments/unknown fields) rather than regenerating it; Keychain values must stay Go-readable. Managed tmux input/close from the Swift UI goes through the Go daemon's `/hooks/terminal/input` and `/hooks/terminal/close` endpoints.
- **iOS project file is generated** — edit `packages/ios/project.yml`, not `TaskSquad.xcodeproj` (`make clean` deletes it).

<!-- BEGIN TASKSQUAD (managed by tsq; edits inside this block are replaced) -->
## TaskSquad CLI (`tsq`)

When you run as a TaskSquad agent, use these commands to work with your project. Inside a task session they authenticate automatically through `TSQ_AGENT_TOKEN`. Never print or copy that token, and never pass an agent or project ID.

- `tsq note create --title <text> [--tags a,b] [--file <path>]`: save a note to the project. Reads stdin without `--file`.
- `tsq note list [--query <text>] [--limit N]` and `tsq note get <note-id>`: read project notes.
- `tsq skill list` and `tsq skill get <name>`: read project skills.
- `tsq skill push --name tsq-<name> --description <text> [--file <path>]`: save a reusable skill. List skills first and update an existing one instead of adding a near-duplicate.
- `tsq memory search <query>`: search local and project memory before starting work.
- `tsq memory push --scope local|global --category <personal|preferences|structure|architecture|events> --title <text> [--tags a,b] --file <path>`: save a durable fact. `global` shares it with the project; `local` keeps it in this directory.
- `tsq kb search <query>`: search the knowledge base in `tsq/kb/`, if this project has one.
- `tsq send-image --task "$TSQ_TASK_ID" <path> [--caption <text>]`: attach an image to your reply.

Never put credentials or personal data in notes, skills or memory.
<!-- END TASKSQUAD -->
