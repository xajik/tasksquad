# TaskSquad native macOS app

An independent Swift implementation of the TaskSquad daemon, with its engine and native control panel in one macOS process. Go remains the Linux implementation and the compatibility reference. Requires macOS 26, the latest Xcode (Swift 6.2), and Go for reference tests. No third-party Swift packages or embedded browser runtime.

**Work in progress: this is not yet a fully compatible daemon.** The app reads agent/supervisor configuration, watches configuration changes, supports browser sign-in, edits TOML, and displays existing logs/task journals. Its embedded engine runs every provider the Go daemon detects (Claude Code, Codex, Antigravity, OpenCode, Claw in tmux with provider hooks; Pi and `stdout` on a pipe), including polling, hook-driven pause/reply/close steps, session completion and encrypted log uploads. Not yet ported: the live browser terminal relay, inbound image attachments, supervisor, skills/memory sync and portals. The session workspace can attach to existing tmux sessions (including Go-created sessions), accept input, resize, show history, detach, and close sessions. Background integrations are still being implemented. Do not retire the Go daemon based on this build. See [COMPATIBILITY.md](COMPATIBILITY.md) for the completion gates.

## Build and test

Run from `packages/macos`:

```sh
make build                  # local debug executable
make test                   # isolated Swift tests
make test-compatibility     # Go reference + Swift tests, including cross-process locking/crypto
make test-keychain          # isolated temporary Keychain entries, native <-> Go read/write
make test-ui                # native view/input tests and rendered UI artifacts
make workflow-check         # lint both native GitHub workflows
make app-check              # universal arm64/x86_64 .app, ad-hoc signature, bundle checks
make install                # install ~/Applications/TaskSquad.app
make smoke                  # launch installed app using the checked-in fixture configuration
make package                # DMG and SHA-256 for the already-built app
```

The standalone binary accepts `--version`, `--check-config [path]`, `login`, and `logout`. `--config <path>` selects the configuration used by the window. The complete Go CLI remains a required deliverable.

The development app uses bundle identifier `ai.tasksquad.native` and installs as `TaskSquad.app`. It does not replace the installed Go app, CLI, or login registration. Start Engine currently requires all agents to explicitly select `provider = 'stdout'` and acquires the shared daemon lock before any polling. Closing the window keeps the engine running; quitting drains the engine. Automatic activation and login-item migration remain pending full parity.

## Existing storage

- Configuration: `~/.tasksquad/config.toml`, including all current fields and defaults.
- Device identity: `~/.tasksquad/device-id` (preserved).
- Lock: `~/.tasksquad/daemon.lock` using the same BSD `flock` protocol; never unlink it.
- Daemon/task output: `~/.tasksquad/logs/`; lifecycle journals: `~/.tasksquad/tasks/`.
- Credentials: the login Keychain's `tasksquad-daemon` service and the six existing account names. Swift decodes historical hex and current base64 representations and writes Go-readable values. Existing Keychain entries may require macOS to authorize the new executable. Native creation retains access for Apple's `security` tool, which Go's keyring library uses.

Changes saved in the configuration editor are changes to the same file that Go uses. Unknown fields and comments are preserved because the original text is edited and validated rather than regenerated.

## Source layout

- `TaskSquad`: SwiftUI window, menu bar, app lifecycle, command dispatch.
- `TaskSquadCore`, `TaskSquadCLI` (in `../tsq-core`): actor-isolated engine/state/polling, configuration, crypto (`swift-crypto`, which is CryptoKit on Apple platforms), URLSession transport/authentication/uploads and every `tsq` command. The same source builds for Linux; OS services come through `PlatformServices`.
- `TaskSquadMacPlatform`: the macOS `PlatformServices` — posix_spawn subprocesses with exact Unicode argv and cancellation, Network.framework loopback HTTP/login callback server, Keychain through `/usr/bin/security`, CoreText screenshots, URLSession WebSockets, the LaunchAgent, `caffeinate`, and the config file watcher. Executables call `Platform.install(MacPlatform())` first.
- `Tests/TaskSquadCoreTests`, `Tests/TaskSquadCLITests`: macOS-only tests plus `Shared/`, a link to `../tsq-core/Tests/Shared` (the suite every OS build runs).
- `../tsq-core/Tests/GoReference`: test-only oracle linked to the real `packages/daemon` configuration and crypto packages. No Go executable is bundled in the application.

## Release tooling

`make app-signed` builds, validates, signs with Developer ID, submits to Apple's notarization service, verifies acceptance, and staples the ticket. Set `SIGNING_IDENTITY` and `NOTARY_PROFILE`; optionally set `NOTARY_KEYCHAIN` for a CI keychain. Then run `make package`. These commands need real signing credentials; passing ad-hoc checks is not proof of notarization.

`.github/workflows/macos-native.yml` runs reference tests, builds both architectures, checks installation, and uploads development DMGs. `.github/workflows/macos-native-preview.yml` accepts only `X.Y.Z-preview.N`; it publishes a separate development preview, signed when Apple credentials are configured and visibly marked if unsigned. `.github/workflows/macos-native-stable.yml` accepts only `X.Y.Z`, requires Developer ID and notarization credentials, verifies stapling and Gatekeeper, then publishes a separate `macos-v*` release. Neither workflow changes Go `v*` releases or the Homebrew cask. The stable workflow is prepared; production-provider compatibility and a signed artifact have not yet been qualified. See [COMPATIBILITY.md](COMPATIBILITY.md) for evidence and remaining gates.

Local tests use temporary configuration, synthetic credentials and loopback requests. They do not sign into a real account, claim production tasks, or replace the running Go process. The optional Keychain test creates and removes a unique test service in the login Keychain; it does not access the real TaskSquad service.

## Native workspace

Agents uses a live sidebar and activity feed, with Logs and Details tabs. While the Swift engine runs, its state drives the UI; when it is stopped, the app can observe a running Go daemon through its loopback status endpoint. Unavailable observations are cleared rather than displayed as current. Start/stop controls apply to the native engine. Stop Task cancels a native stdout run and closes its remote session.

Sessions discovers every pane on the selected tmux server. Select a pane to attach, type directly, use arrow/control keys, paste, and interact with mouse-enabled TUIs. Detach leaves the session running. For a managed task on the default tmux server, keyboard input and Close Session go through the Go daemon: submitting a reply updates task state, and closing marks the task complete before ending its processes. Other sessions use direct tmux control after an in-app confirmation. History shows up to 2,000 lines. Fit lets this client participate in tmux window sizing; the existing tmux window-size setting remains authoritative. The socket button selects a non-default server. The renderer uses tmux's screen and SGR attributes through a separate control client; it never replaces pipe-pane, embeds a browser, or changes tmux global options. Requires tmux with control-client flags (validated locally with 3.6a). Managed controls require a Go daemon containing the new `/hooks/terminal/input` and `/hooks/terminal/close` endpoints; older daemons can still be observed, but input/close fails with an update message instead of bypassing task bookkeeping. Custom sockets are treated as independent tmux servers.

Logs and task journals open in a built-in preview. Markdown includes headings, inline formatting, fenced code, quotes, lists, task lists and tables. JSON uses a searchable, collapsible tree with exact number lexemes and a source toggle. Logs support search, severity colors, selection/copy, and automatic refresh. Previews read at most 2 MiB and show a truncation notice; log/journal tails begin on a record boundary. File previews poll modification time once a second; sessions capture the visible screen about 16 times a second while open.

The app checks for updates every six hours (Settings → General → Updates) and installs them when you click **Update and Relaunch**; see [Self-update](../daemon/RELEASING.md#self-update). Stable builds see only `macos-vX.Y.Z` releases unless **Include Preview Versions** is on.

`make test-ui` writes offscreen AppKit/SwiftUI renders to `.build/ui-artifacts/`. These are component render checks, not proof of installed-app end-to-end usability. Computer Use has now exercised the installed file picker, previews, live refresh and terminal controls. Production configuration/status, existing logs and a two-turn Codex task were checked. On September 23, the updated Go app was installed locally with a backup and launched through Launch Services. A fresh Codex task verified native terminal submission, both replies in the hosted task and native journal, and Close Session finishing the task as done. The native app now uses the persistent `~/.tasksquad/config.toml`. These are local development builds; Swift provider execution and signed release validation remain incomplete. See the dated checkpoint in COMPATIBILITY.md for the exact scope and remaining issues.

## Sandboxed agents

**Sandboxes**, in the sidebar of the **This Mac** window (⇧⌘M), runs agents in Ubuntu VMs on this Mac, each VM with one or more agents. Owners and maintainers can use it, and it lists the sandboxes of the project selected in the main window.

Sandboxes need [Lima](https://lima-vm.io/docs/installation/) 2.2 or later. If it's missing or outdated, the page offers to install or update it with Homebrew and shows the command first. Without Homebrew, or if Lima was installed another way, it links to Lima's instructions. **Create Sandbox** stays disabled until Lima is ready.

1. Create an agent on the web, in the app's Agents section, or with **New Agent…** on the page. From an existing agent, choose **Set Up Sandbox…**. The list shows agents that have never checked in, or have been offline for five minutes with no active session. Moving an offline agent blocks its previous daemon while the sandbox owns it.
2. Choose Claude Code, Codex, OpenCode or Pi, the shared folder, SSH key access and the VM's CPUs, memory and disk. **Choose Folder…** mounts an existing folder, such as a project, at `/root/workspace`. Otherwise TaskSquad creates one under `~/.tsq/sandbox/`. The folder and VM size can't be changed later without deleting the sandbox. **Everything that will be installed** lists each install command.
3. Click **Create Sandbox**. TaskSquad creates the VM, mounts the folder, installs the tools, connects the agent and waits for its first heartbeat. It stops once, for you to sign in to the provider in Terminal, and continues by itself afterwards. OpenCode needs no sign-in: it uses its free hosted models until you sign in to another provider. Closing the window doesn't interrupt setup. **Resume Setup** continues after a pause, an error or quitting the app.
4. Assign a small task that writes a file under `/root/workspace`, then use **Show Folder** to see the result.

To add another agent to a running sandbox, choose **Add Agent…** on its page. It can use a different provider. Setup installs only what that agent needs, asks for a sign-in if its provider has none yet, then restarts the daemon. A restart ends open tasks and Portals, so it waits until the sandbox's other agents are idle. **Force Quit Tasks** skips the wait: running tasks start again after the restart, and Portals close. If the new agent doesn't come online, the daemon goes back to the agents it had, and **Resume** tries again. **Remove from Sandbox…** in an agent's menu takes it out and leaves the others running.

Agents in one sandbox are not isolated from each other. They share `/root/workspace`, the provider sign-ins, the browser and one sandbox credential, and can change the same files at the same time. Use separate sandboxes for agents that shouldn't see each other's work.

The VM has network access. Tools run unattended as root inside Ubuntu. The shared folder is writable from the VM, so keep host credentials outside it, and review scripts and git hooks the agent changed before running them on the Mac. Your whole home folder, hidden folders, `Library`, system folders and folders that overlap another sandbox can't be shared. Setup adds `AGENTS.md`, `CLAUDE.md` and `SANDBOX.md` only to folders it created. For a folder you chose, the machine guide stays inside the VM. A linked git worktree needs its main repository inside the shared folder too. Only trust tasks and project resources that should have access to the VM's signed-in accounts. **Stop** disables startup at Mac login. **Start** restores it. Deleting the VM revokes the sandbox credential and discards guest-only logins, browser data and memory. The default deletion action keeps workspace files and the portal agent. TaskSquad never deletes a folder you chose.

**Browser** opens the VM's agent browser in noVNC on this Mac only. The viewer asks for a password that is created inside the VM. **Copy Browser Password** reads it from the VM and copies it, marked so clipboard managers don't keep it. The VM also gets GitButler (`but`) and [rtk](https://github.com/rtk-ai/rtk) with its Claude Code hooks. Codex gets no rtk hook: Codex asks a person to trust each new hook before its first prompt, which would stall every unattended task.

While the page is open, TaskSquad checks each running sandbox against the same list setup uses, every 30 seconds. Setup also makes both agent CLIs open straight to their prompt: the workspace is trusted for Codex and Claude Code, Claude Code's first-run screens and bypass warning are turned off, and Codex gets no hook to review. If something has broken since setup, such as a tool missing from the agents' `PATH`, a provider that is signed out, a daemon that stopped, a startup question coming back, or an outdated machine guide, the sandbox shows **Needs repair** and names what failed. **Repair** fixes it and restarts the daemon, waiting for you to sign in again if needed. Inside the VM, `tsq-keepalive.timer` checks the daemon every minute: it enables and starts it again if it was disabled or stopped, and restarts it if it has been up for 20 minutes without polling the server (`journalctl -t tsq-keepalive` shows what it did). The daemon installs its own updates and goes back to the previous version if a new one can't reach the server. At runtime the daemon skips Codex's hook review without trusting the hooks. Any other prompt that stops a task shows in the portal as "Agent is waiting on a terminal prompt"; answer it in the task's live terminal.

**Verify** on a sandbox's page runs every check when you ask, and lists the result of each. It also asks the server whether it still accepts the sandbox, which the 30-second check doesn't. `tsq sandbox verify <vm>` does the same from the Mac's Terminal, with the **VM name** shown on the page, and `tsq sandbox verify` does it inside the VM. On the Mac, without a name, it checks that the Mac can run sandboxes and lists them. Verifying never changes anything; **Repair** does. From the command line, tools offered as optional during setup never count as failures; on the page, the ones you chose do.

The list of checks is in `tsq-core` (`SandboxDependencies.swift`). Go's `tsq` embeds a copy, `daemon/cmd/sandbox/checks.json`. After changing the list, run `TSQ_WRITE_SANDBOX_CHECKS=1 swift test --filter SandboxVerifierTests` to update it; the test fails while they differ.

Turn on **Use this Mac's SSH keys** during setup, or later on the sandbox's page, to let Git and SSH in the VM sign in with the keys in your Mac's SSH agent. Private keys never enter the VM, but anything in it can use them while sharing is on. Keys must be loaded in the agent (`ssh-add -l`). An `IdentityAgent` in `~/.ssh/config`, such as 1Password's, is used when set. Turning sharing off blocks new uses immediately; restart the sandbox to end connections that are already open. After you log in to the Mac, sharing resumes when TaskSquad opens.

### Release and verification

Apply Worker migrations `0066_agent_sandboxes.sql` and `0070_sandbox_agents.sql`, deploy the Worker, then publish the Go Linux release before distributing the Mac app. Setup checks the release checksum and requires `tsq --sandbox-support` to return `agent-token-v1`, and `multi-agent-v1` before it adds a second agent. The Mac app uses Lima directly. The setup scripts and systemd units come from the [pinned setup repository](https://github.com/xajik/tsq-sandbox-setup/tree/4d54acd95b7ccd07332906af27775a2d25bd62ba) and are verified by SHA-256.

Run `swift test --filter SandboxTests` for local checks. For release testing, create two disposable agents, verify their workspaces and browser ports are distinct, confirm neither VM mounts the Mac home directory, share SSH keys with one and confirm `ssh -T git@github.com` works only there, complete a task and a terminal connection on each, stop one, log out and back in, and confirm only the running VM resumes. Delete both VMs and verify credential revocation and workspace preservation.
