import Foundation
import TaskSquadCore
import TaskSquadMacPlatform

/// A Lima VM and the agents it runs. `id`, `name` and `provider` are the first agent's, as saved before a sandbox
/// could have several; read `members` for the agents it has now.
struct SandboxMachine: Codable, Identifiable, Equatable, Sendable {
    struct Member: Codable, Identifiable, Equatable, Sendable {
        let id: String
        let name: String
        let provider: String
        /// The agent's name in the daemon's configuration and logs.
        let configName: String
        var takeover = false
        /// Whether the sandbox's daemon runs it. False until its setup finishes.
        var connected = false

        var cli: SandboxProvider { SandboxProvider(rawValue: provider) ?? .claude }
    }

    let id: String
    let team: String
    let server: String
    let name: String
    let provider: String
    let folder: String
    let port: Int
    let device: UUID
    var configured = false
    var takeoverApproved = false
    /// Canonical path of a folder the user chose to share. Nil uses a managed folder under `root`.
    var mount: String?
    /// Whether programs in the VM may use the Mac's SSH agent. The keys themselves stay on the Mac.
    var sshKeys: Bool?
    var cpus: Int?
    var memory: Int?
    var disk: Int?
    /// Optional tools to install, by `SandboxDependency.id`.
    var extras: [String]?
    /// Nil in a sandbox that never had more than its first agent.
    var agents: [Member]?

    var members: [Member] {
        get { agents ?? [Member(id: id, name: name, provider: provider, configName: folder, takeover: takeoverApproved, connected: configured)] }
        set { agents = newValue }
    }
    var connected: [Member] { members.filter(\.connected) }
    /// The optional checks that count: tools the user chose, and what these agents' providers need.
    func tools(for members: [Member]) -> Set<String> {
        Set(extras ?? []).union(SandboxDependency.required(by: Set(members.map(\.cli))))
    }
    /// An unused name for an agent in the daemon's configuration.
    func configName(for name: String) -> String {
        let slug = Self.slug(name)
        let used = Set(members.map(\.configName))
        return ([slug] + (2...99).map { "\(slug)-\($0)" }).first { !used.contains($0) } ?? UUID().uuidString.lowercased()
    }

    static let guestAgent = "/var/tmp/tsq-ssh-agent.sock"
    /// Created by sandbox-browser on first start. The noVNC viewer asks for it.
    static let viewerPassword = "/root/.config/sandbox-vnc.pass"

    var vm: String { "tsq-" + device.uuidString.prefix(12).lowercased() }
    static var root: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tsq/sandbox") }
    var workspace: URL { mount.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.root.appendingPathComponent(folder) }
    func path(_ member: Member) -> [String] { ["teams", team, "sandboxes", member.id] }

    static func slug(_ name: String) -> String {
        let clean = name.lowercased().split { !$0.isASCII || (!$0.isLetter && !$0.isNumber) }.joined(separator: "-")
        return clean.isEmpty ? "agent" : String(clean.prefix(48))
    }

    /// Returns the canonical path of a folder that is safe to share with a VM whose agent runs unattended as root.
    static func shareable(_ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> String {
        func canonical(_ url: URL) throws -> String? { try url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath }
        guard let path = try? canonical(url), let home = try canonical(home),
              try URL(fileURLWithPath: path).resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw ConfigurationError("The folder \(url.path) is missing. Reconnect its disk or restore it, then retry.")
        }
        guard FileManager.default.isWritableFile(atPath: path) else {
            throw ConfigurationError("You don't have permission to write to \(path).")
        }
        guard !path.contains("{{"), !path.contains(where: \.isNewline) else {
            throw ConfigurationError("Choose a folder without template expressions or line breaks in its path.")
        }
        let managed = home + "/.tsq/sandbox/"
        let allowed: Bool
        if path.hasPrefix(home + "/") {
            // Hidden folders and Library hold this Mac's credentials and app data.
            let top = path.dropFirst(home.count + 1).prefix { $0 != "/" }
            allowed = path.hasPrefix(managed) || !(top.hasPrefix(".") || top == "Library")
        } else {
            allowed = path.hasPrefix("/Volumes/") && !overlaps(path, home)
        }
        guard allowed else {
            throw ConfigurationError("Choose a project folder inside your home folder or on an external disk. Your whole home folder, hidden folders, Library and system folders can't be shared.")
        }
        return path
    }

    static func overlaps(_ a: String, _ b: String) -> Bool { (a + "/").hasPrefix(b + "/") || (b + "/").hasPrefix(a + "/") }

    func prepareWorkspace() throws {
        if let mount {
            // Never create a chosen folder, and refuse one since replaced by a link to somewhere else.
            guard try Self.shareable(workspace) == mount else {
                throw ConfigurationError("The shared folder \(mount) now points to a different location. Restore it, then retry.")
            }
            return
        }
        let fm = FileManager.default
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard Self.slug(folder) == folder || folder.hasPrefix(Self.slug(name) + "-"),
              !folder.contains("/"), workspace.resolvingSymlinksInPath().path == workspace.path,
              !workspace.path.contains("{{") else {
            throw ConfigurationError("Use a local sandbox folder without symbolic links or template expressions.")
        }
    }

    func yaml() throws -> String {
        func quoted(_ path: String) throws -> String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .withoutEscapingSlashes
            return String(decoding: try encoder.encode(path), as: UTF8.self)
        }
        let location = try quoted(workspace.path)
        return """
        vmType: vz
        cpus: \(cpus ?? 4)
        memory: \(memory ?? 8)GiB
        disk: \(disk ?? 50)GiB
        images:
          - location: https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-arm64.img
            arch: aarch64
          - location: https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img
            arch: x86_64
        mountType: virtiofs
        mounts:
          - location: \(location)
            mountPoint: /root/workspace
            writable: true
        ssh:
          forwardAgent: false
          loadDotSSHPubKeys: false
        propagateProxyEnv: false
        containerd:
          system: false
          user: false
        portForwards:
          - guestPort: 6080
            hostIP: "127.0.0.1"
            hostPort: \(port)
          - guestSocket: \(Self.guestAgent)
            hostSocket: \(try quoted(SandboxRunner.agentLinks.appendingPathComponent(vm + ".sock").path))
            reverse: true
          - guestPortRange: [1, 65535]
            ignore: true
        """
    }

    /// Writes the machine guide. A managed folder gets it as workspace files; a chosen folder is
    /// the user's own project, so its guide stays inside the VM.
    var guide: String {
        let fill = "s/<Project>/TaskSquad/g;s/<machine>/sandbox/g;s|`http://<machine-host>:6080/vnc.html` with a password|the TaskSquad Browser button (password protected)|g;s|unit `sandbox-browser`|unit `tsq-browser`|g;" +
            "s|http://<machine-host>:6080/vnc.html|the TaskSquad Browser button|g;" +
            "s/<repo>/project/g;s/<owner>/your-account/g;s/both logged in/selected provider signed in/g"
        // A managed folder starts empty: tasks clone what they need, so there is no fixed project repo.
        let managedRepo = "s|`/root/workspace/<repo>` (clone of github.com/<owner>/<repo>)|the repository the task names, cloned under `/root/workspace`|g;" +
            "s|`<repo>/AGENTS.md` first|its `AGENTS.md` first, if it has one|g"
        // Guides written by earlier versions: rewrite only their stale sentences, keeping any edits.
        let stale = "s|`/root/workspace/project` (clone of github.com/your-account/project)|the repository the task names, cloned under `/root/workspace`|g;" +
            "s|`project/AGENTS.md` first|its `AGENTS.md` first, if it has one|g;" +
            "s|Output-compressing proxy; hooks rewrite shell commands to `rtk <cmd>` automatically.|" +
            "Output-compressing proxy. In Claude Code a hook rewrites shell commands to `rtk <cmd>` automatically; " +
            "in Codex there is no hook, so prefix long-output commands (`rtk git log`, `rtk ls`) yourself.|g"
        let isStale = SandboxDependency.staleGuide
        guard mount == nil else {
            return """
            for f in /root/.codex/AGENTS.md /root/.claude/CLAUDE.md; do
              if test -f "$f" && ! test -L "$f" && \(isStale) "$f"; then sed -i -e '\(stale)' "$f"; fi
            done
            if ! test -e /root/.tasksquad/provisioned; then
              sed -e 's| (clone of github.com/<owner>/<repo>)||g;s|/root/workspace/<repo>|/root/workspace|g;s|<repo>/AGENTS.md|/root/workspace/AGENTS.md|g' \\
                  -e '\(fill)' /opt/AGENTS.md > /root/.codex/AGENTS.md
              cp /root/.codex/AGENTS.md /root/.claude/CLAUDE.md
              memory add "TaskSquad sandbox provisioned" --kind work --tags setup
              touch /root/.tasksquad/provisioned
            fi
            # OpenCode reads Claude Code's guide; Pi has its own place for one.
            if test -d /root/.pi/agent && ! test -e /root/.pi/agent/AGENTS.md; then cp /root/.codex/AGENTS.md /root/.pi/agent/AGENTS.md; fi
            """
        }
        return """
        cd /root/workspace
        if ! test -e AGENTS.md && ! test -L AGENTS.md; then
          sed -e '\(managedRepo)' -e '\(fill)' /opt/AGENTS.md > AGENTS.md
        elif test -f AGENTS.md && ! test -L AGENTS.md && \(isStale) AGENTS.md; then
          sed -i -e '\(stale)' AGENTS.md
        fi
        test -e CLAUDE.md || test -L CLAUDE.md || ln -s AGENTS.md CLAUDE.md
        if ! test -e SANDBOX.md && ! test -L SANDBOX.md; then
          echo 'Ubuntu sandbox provisioned by TaskSquad. Manage or remove this VM from Agents on the Mac. Workspace files are shared.' > SANDBOX.md
          memory add "TaskSquad sandbox provisioned" --kind work --tags setup
        fi
        """
    }

    /// Keeps the daemon running once the sandbox is configured: enabled, started when it is down
    /// (systemd's own Restart= stops at a disabled or stopped unit), and restarted when it has been
    /// up for a while without polling (`~/.tasksquad/alive`, which an older tsq doesn't write).
    static let keepalive = """
    cat > /usr/local/bin/tsq-keepalive <<'SCRIPT'
    #!/bin/bash
    # Keeps the TaskSquad daemon running: started when down, restarted when it hangs.
    STALE=${STALE:-1200}
    log() { logger -t tsq-keepalive "$*"; }
    [ -f /root/.tasksquad/config.toml ] || exit 0  # not configured yet
    systemctl is-enabled -q tsq || { systemctl enable -q tsq; log "enabled tsq again"; }
    state=$(systemctl show tsq -p ActiveState --value)
    case "$state" in
      active) ;;
      activating|reloading) exit 0 ;;  # restarting by itself
      *) systemctl reset-failed tsq 2>/dev/null
         if systemctl start tsq; then log "started tsq (it was $state)"; else log "could not start tsq (it was $state)"; fi
         exit 0 ;;
    esac
    alive=/root/.tasksquad/alive
    [ -f "$alive" ] || exit 0
    since=$(systemctl show tsq -p ActiveEnterTimestampMonotonic --value)
    up=$(( $(cut -d. -f1 /proc/uptime) - since / 1000000 ))
    age=$(( $(date +%s) - $(stat -c %Y "$alive") ))
    if [ "$up" -gt "$STALE" ] && [ "$age" -gt "$STALE" ]; then
      log "tsq has not polled for ${age}s; restarting it"
      systemctl restart tsq
    fi
    SCRIPT
    chmod 755 /usr/local/bin/tsq-keepalive
    cat > /etc/systemd/system/tsq-keepalive.service <<'UNIT'
    [Unit]
    Description=Keep the TaskSquad daemon running
    [Service]
    Type=oneshot
    ExecStart=/usr/local/bin/tsq-keepalive
    UNIT
    cat > /etc/systemd/system/tsq-keepalive.timer <<'UNIT'
    [Unit]
    Description=Check the TaskSquad daemon every minute
    [Timer]
    OnBootSec=2min
    OnUnitActiveSec=1min
    AccuracySec=10s
    [Install]
    WantedBy=timers.target
    UNIT
    """
    private var keepalive: String { Self.keepalive }

    var setup: String { """
    install -d -m 700 /root/.tasksquad /root/.claude /root/.codex /root/.ssh
    mkdir -p /root/worktrees /etc/systemd/system/tsq.service.d
    getent group agentmem || groupadd agentmem
    install -d -m 2775 -g agentmem /var/lib/agent-memory
    memory info
    # Shared files keep the Mac user's owner ID, which git run by root would otherwise reject.
    git config --system --replace-all safe.directory '*'
    # Used while the Mac shares its SSH agent. Otherwise the socket refuses connections and ssh moves on.
    mkdir -p /etc/ssh/ssh_config.d
    printf 'Host *\\n  IdentityAgent \(Self.guestAgent)\\n  StrictHostKeyChecking accept-new\\n' > /etc/ssh/ssh_config.d/tasksquad.conf
    echo 'export SSH_AUTH_SOCK=\(Self.guestAgent)' > /etc/profile.d/tasksquad-ssh.sh
    \(guide)
    cat > /etc/systemd/system/tsq.service.d/sandbox.conf <<'UNIT'
    [Unit]
    RequiresMountsFor=/root/workspace
    # Never stop restarting it; tsq-keepalive covers what Restart= can't.
    StartLimitIntervalSec=0
    [Service]
    ExecStartPre=/usr/bin/mountpoint -q /root/workspace
    EnvironmentFile=-/etc/environment
    Environment=TSQ_SANDBOX_TOKEN_FILE=/root/.tasksquad/sandbox-token
    Environment=SSH_AUTH_SOCK=\(Self.guestAgent)
    UNIT
    cat > /etc/systemd/system/tsq-browser.service <<'UNIT'
    [Unit]
    After=network-online.target
    [Service]
    Type=oneshot
    RemainAfterExit=yes
    Environment=HOME=/root
    ExecStart=/usr/local/bin/sandbox-browser
    [Install]
    WantedBy=multi-user.target
    UNIT
    \(keepalive)
    # Keeps /run/user/0, which the keyring needs, at boot and after root logs out.
    loginctl enable-linger root
    systemctl daemon-reload
    systemctl enable tsq-browser
    systemctl enable --now tsq-keepalive.timer
    # Stop a viewer started by an older, passwordless version of sandbox-browser.
    pkill -x x11vnc || true
    pkill -f websockify || true
    systemctl restart tsq-browser
    curl --retry 10 --retry-connrefused --retry-delay 1 -fsS localhost:9222/json/version | jq -e .Browser
    """ }

    /// Run as root in the selected VM. A failed download must leave the running service alone.
    /// Older guests lack the update subcommand, so use setup's checksum-verified installer there.
    static func forceUpdateScript() throws -> String {
        guard let install = SandboxDependency.guest.first(where: { $0.id == "TaskSquad daemon" })?.install else {
            throw ConfigurationError("The sandbox daemon installer is unavailable.")
        }
        return """
        bin=/usr/local/bin/tsq
        if "$bin" --sandbox-support | grep -x self-update-v1 >/dev/null; then
          "$bin" update >/dev/null
        else
          (
          \(install)
          ) >/dev/null
        fi
        "$bin" --sandbox-support | grep -x agent-token-v1 >/dev/null
        version=$("$bin" --version)
        echo restart
        systemctl restart tsq
        # The unit's MainPID is dbus-run-session. Look for the actual daemon in its cgroup.
        for i in {1..15}; do
          group=$(systemctl show tsq -p ControlGroup --value)
          if [[ -n "$group" && -r "/sys/fs/cgroup$group/cgroup.procs" ]]; then
            while read -r pid; do
              [[ /proc/$pid/exe -ef "$bin" ]] || continue
              sleep 2
              if systemctl is-active --quiet tsq && [[ /proc/$pid/exe -ef "$bin" ]]; then
                echo "$version"
                exit 0
              fi
            done < "/sys/fs/cgroup$group/cgroup.procs"
          fi
          sleep 1
        done
        exit 1
        """
    }

    static let enableDaemon = "systemctl enable --now tsq && systemctl enable --now tsq-keepalive.timer"

    static let supportsSeveralAgents = "tsq --sandbox-support | grep -x multi-agent-v1 >/dev/null"

    /// Points the daemon at these agents (by default, all of them) and restarts it. Without a token it keeps the one it has.
    func configure(token: String?, for agents: [Member]? = nil) throws -> String {
        let agents = agents ?? members
        let plain = { (text: String) in !text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-".contains($0)) } }
        guard token.map({ $0.hasPrefix("tsq_box_") && plain($0) }) ?? true,
              !agents.isEmpty, agents.allSatisfy({ plain($0.id) && plain($0.configName) }),
              let url = URL(string: server), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              !server.contains(where: { "\"\\\r\n".contains($0) }) else {
            throw ConfigurationError("Invalid sandbox credentials or HTTPS server address.")
        }
        let credential = token.map { """
        printf '%s' '\($0)' > sandbox-token.new
        chmod 600 sandbox-token.new
        mv sandbox-token.new sandbox-token
        """ } ?? "test -s sandbox-token"
        let list = agents.map { """
        [[agents]]
        id = "\($0.id)"
        name = "\($0.configName)"
        command = "\($0.cli.command)"
        work_dir = "/root/workspace"
        """ }.joined(separator: "\n")
        return """
        umask 077
        cd /root/.tasksquad
        \(credential)
        echo '\(device.uuidString)' > device-id
        cat > config.toml <<'TOML'
        [server]
        url = "\(server)"
        \(list)
        [update]
        auto = true
        TOML
        chmod 600 config.toml
        # A tsq that updates itself (and rolls back a version that can't reach
        # the server) replaces the hourly script; an older one keeps it.
        if tsq --sandbox-support | grep -x self-update-v1 >/dev/null; then
          systemctl disable --now tsq-autoupdate.timer || true
          systemctl enable tsq
          systemctl restart tsq
        else
          systemctl enable tsq tsq-autoupdate.timer
          systemctl restart tsq tsq-autoupdate.timer
          systemctl is-active --quiet tsq-autoupdate.timer
        fi
        systemctl is-active --quiet tsq
        systemctl enable --now tsq-keepalive.timer || true  # a kill switch turns it off
        """
    }
}

private actor SandboxOutput {
    var data = Data()
    func append(_ chunk: Data) { data = (data + chunk).suffix(8192) }
    var text: String { String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) }
}

struct SandboxRunner: Sendable {
    var execute: @Sendable (ProcessSpecification) async throws -> (Int32, String) = { spec in
        let output = SandboxOutput()
        let result = try await MacPlatform().runProcess(spec, output: { channel, chunk in
            if channel == .stdout { await output.append(chunk) }
        }, started: { _ in })
        try Task.checkCancellation()
        return (result.code, await output.text)
    }

    /// Lima forwards a fixed link per VM to the guest. The agent's real socket moves at every login,
    /// so the link is repointed on launch, and removed to stop sharing without restarting the VM.
    static let agentLinks = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tsq/ssh-agent")
    var links = agentLinks

    /// Applies the sandbox's SSH key setting. Returns the Mac agent's socket while sharing.
    @discardableResult func linkAgent(_ box: SandboxMachine) async throws -> String? {
        let fm = FileManager.default
        let link = links.appendingPathComponent(box.vm + ".sock")
        func unlink() throws {
            if (try? fm.attributesOfItem(atPath: link.path)) != nil { try fm.removeItem(at: link) }
        }
        guard box.sshKeys == true else { try unlink(); return nil }
        // ssh_config can name another agent, such as 1Password's.
        let config = try await run(["/usr/bin/ssh", "-G", "github.com"]).1
        let named = config.split(separator: "\n").first { $0.hasPrefix("identityagent ") }
            .map { $0.dropFirst("identityagent ".count).trimmingCharacters(in: CharacterSet(charactersIn: " \"")) }
        let login = ProcessInfo.processInfo.environment["SSH_AUTH_SOCK"]
        let socket = named.map { ($0 as NSString).expandingTildeInPath }.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? login
        guard let socket, named != "none", fm.fileExists(atPath: socket) else {
            try unlink()
            throw ConfigurationError("No SSH agent is running on this Mac. Start one, then share your SSH keys again.")
        }
        if (try? fm.destinationOfSymbolicLink(atPath: link.path)) != socket {
            try fm.createDirectory(at: links, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try unlink()
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: socket)
        }
        return socket
    }

    func agentHasKeys(_ socket: String) async throws -> Bool {
        try await run(["SSH_AUTH_SOCK=" + socket, "/usr/bin/ssh-add", "-l"]).0 == 0
    }

    static let path = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    private func run(_ args: [String], input: String? = nil) async throws -> (Int32, String) {
        try Task.checkCancellation()
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = Self.path
        env.removeValue(forKey: "LIMA_HOME")
        return try await execute(.init(executable: "/usr/bin/env", arguments: args, directory: "/",
                                       environment: env, input: input.map { Data($0.utf8) }))
    }

    func check(_ command: String, in box: SandboxMachine?) async throws -> Bool {
        if let box { return try await shell(box, command).0 == 0 }
        return try await run(["/bin/bash", "-o", "pipefail", "-c", command]).0 == 0
    }

    func shell(_ box: SandboxMachine, _ script: String) async throws -> (Int32, String) {
        // Guest scripts, including the one-time credential, travel over stdin only.
        return try await run(["limactl", "shell", "--workdir=/", box.vm, "sudo", "-H", "bash", "-se", "-o", "pipefail"],
                             input: SandboxVerifier.guestEnvironment + script + "\n")
    }

    func lima(_ args: [String], input: String? = nil) async throws {
        guard try await run(["limactl"] + args, input: input).0 == 0 else {
            throw ConfigurationError("Lima could not complete ‘limactl \(args.joined(separator: " "))’. Check Lima and retry.")
        }
    }

    func status(_ box: SandboxMachine) async throws -> String {
        let (code, list) = try await run(["limactl", "list", "--format", "{{.Name}} {{.Status}}"])
        guard code == 0 else { throw ConfigurationError("Cannot list Lima instances.") }
        let prefix = box.vm + " "
        return list.split(separator: "\n").first { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) } ?? "Missing"
    }

    func start(_ box: SandboxMachine, create: Bool) async throws {
        try box.prepareWorkspace()
        // Keys are optional, so a missing agent must not keep the sandbox from starting.
        do { try await linkAgent(box) } catch is ConfigurationError {}
        let state = try await status(box)
        if state == "Missing" {
            guard create else { throw ConfigurationError("VM missing. Resume setup to recreate it.") }
            try await lima(["create", "--name=" + box.vm, "--tty=false", "-"], input: box.yaml())
        }
        if state != "Running" { try await lima(["start", "--tty=false", box.vm]) }
    }
}
