import Foundation
import TaskSquadCore
import TaskSquadMacPlatform

struct SandboxMachine: Codable, Identifiable, Equatable, Sendable {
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

    var vm: String { "tsq-" + device.uuidString.prefix(12).lowercased() }
    static var root: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".tsq/sandbox") }
    var workspace: URL { Self.root.appendingPathComponent(folder) }
    var path: [String] { ["teams", team, "sandboxes", id] }

    static func slug(_ name: String) -> String {
        let clean = name.lowercased().split { !$0.isASCII || (!$0.isLetter && !$0.isNumber) }.joined(separator: "-")
        return clean.isEmpty ? "agent" : String(clean.prefix(48))
    }

    func prepareWorkspace() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard Self.slug(folder) == folder || folder.hasPrefix(Self.slug(name) + "-"),
              !folder.contains("/"), workspace.resolvingSymlinksInPath().path == workspace.path,
              !workspace.path.contains("{{") else {
            throw ConfigurationError("Use a local sandbox folder without symbolic links or template expressions.")
        }
    }

    func yaml() throws -> String {
        let location = String(decoding: try JSONEncoder().encode(workspace.path), as: UTF8.self)
        return """
        vmType: vz
        cpus: 4
        memory: 8GiB
        disk: 50GiB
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
          - guestPortRange: [1, 65535]
            ignore: true
        """
    }

    var loginCheck: String { provider == "codex" ? "codex login status" : "claude auth status" }
    var login: [String] { provider == "codex" ? ["codex", "login", "--device-auth"] : ["claude", "auth", "login"] }

    static let setup = """
    install -d -m 700 /root/.tasksquad /root/.claude /root/.codex /root/.ssh
    mkdir -p /root/worktrees /etc/systemd/system/tsq.service.d
    test -e /root/.claude/settings.json || echo '{"skipDangerousModePermissionPrompt":true}' > /root/.claude/settings.json
    grep -qF '[projects."/root/workspace"]' /root/.codex/config.toml 2>/dev/null ||
      printf '\\n[projects."/root/workspace"]\\ntrust_level = "trusted"\\n' >> /root/.codex/config.toml
    getent group agentmem || groupadd agentmem
    install -d -m 2775 -g agentmem /var/lib/agent-memory
    memory info
    cd /root/workspace
    if ! test -e AGENTS.md && ! test -L AGENTS.md; then
      sed -e 's/<Project>/TaskSquad/g;s/<machine>/sandbox/g;s|http://<machine-host>:6080/vnc.html|the TaskSquad Browser button|g' \
          -e 's/<repo>/project/g;s/<owner>/your-account/g;s/both logged in/selected provider signed in/g' /opt/AGENTS.md > AGENTS.md
    fi
    test -e CLAUDE.md || test -L CLAUDE.md || ln -s AGENTS.md CLAUDE.md
    if ! test -e SANDBOX.md && ! test -L SANDBOX.md; then
      echo 'Ubuntu sandbox provisioned by TaskSquad. Manage or remove this VM from Agents on the Mac. Workspace files are shared.' > SANDBOX.md
      memory add "TaskSquad sandbox provisioned" --kind work --tags setup
    fi
    cat > /etc/systemd/system/tsq.service.d/sandbox.conf <<'UNIT'
    [Unit]
    RequiresMountsFor=/root/workspace
    [Service]
    ExecStartPre=/usr/bin/mountpoint -q /root/workspace
    EnvironmentFile=-/etc/environment
    Environment=TSQ_SANDBOX_TOKEN_FILE=/root/.tasksquad/sandbox-token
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
    systemctl daemon-reload
    systemctl enable tsq-browser
    systemctl restart tsq-browser
    curl --retry 10 --retry-connrefused --retry-delay 1 -fsS localhost:9222/json/version | jq -e .Browser
    """

    func configure(token: String) throws -> String {
        guard token.hasPrefix("tsq_box_"), token.allSatisfy({ $0.isLetter || $0.isNumber || "_-".contains($0) }),
              id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }),
              let url = URL(string: server), url.scheme == "https", url.host != nil,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              !server.contains(where: { "\"\\\r\n".contains($0) }) else {
            throw ConfigurationError("Invalid sandbox credentials or HTTPS server address.")
        }
        let command = provider == "codex" ? "codex --yolo" : "claude --dangerously-skip-permissions"
        return """
        umask 077
        cd /root/.tasksquad
        printf '%s' '\(token)' > sandbox-token.new
        chmod 600 sandbox-token.new
        mv sandbox-token.new sandbox-token
        echo '\(device.uuidString)' > device-id
        cat > config.toml <<'TOML'
        [server]
        url = "\(server)"
        [[agents]]
        id = "\(id)"
        name = "\(folder)"
        command = "\(command)"
        work_dir = "/root/workspace"
        TOML
        chmod 600 config.toml
        systemctl enable tsq tsq-autoupdate.timer
        systemctl restart tsq tsq-autoupdate.timer
        systemctl is-active --quiet tsq
        systemctl is-active --quiet tsq-autoupdate.timer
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
        let prefix = "export HOME=/root PATH=/root/.local/bin:$PATH DEBIAN_FRONTEND=noninteractive PLAYWRIGHT_BROWSERS_PATH=/opt/pw\n"
        return try await run(["limactl", "shell", "--workdir=/", box.vm, "sudo", "-H", "bash", "-se", "-o", "pipefail"],
                             input: prefix + script + "\n")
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
        let state = try await status(box)
        if state == "Missing" {
            guard create else { throw ConfigurationError("VM missing. Resume setup to recreate it.") }
            try await lima(["create", "--name=" + box.vm, "--tty=false", "-"], input: box.yaml())
        }
        if state != "Running" { try await lima(["start", "--tty=false", box.vm]) }
    }
}
