import Foundation

/// The check and the command shown for approval are the same ones executed by setup.
struct SandboxDependency: Identifiable, Sendable {
    let id: String
    let check: String
    var install: String?
    var optional: Bool
    var existing: String?
    enum State: String {
        case pending, checking, missing, incompatible, installing, verified, failed, skipped
    }
    var state: State = .pending

    init(_ name: String, _ check: String, _ install: String? = nil, optional: Bool = false, existing: String? = nil) {
        id = name
        self.check = check
        self.install = install
        self.optional = optional
        self.existing = existing
    }

    var needsInstall: Bool { state == .missing || state == .incompatible }

    static let host: [Self] = [
        .init("Hardware virtualization", "test \"$(/usr/sbin/sysctl -n kern.hv_support)\" = 1"),
        .init("SSH", "/usr/bin/ssh -V"),
        .init("Homebrew", "brew --version", optional: true),
        .init("Lima 2.2+", """
            limactl --version | awk '{split($NF,v,"."); exit !(v[1]+0>2 || (v[1]+0==2 && v[2]+0>=2))}'
            """, "brew install lima", existing: "command -v limactl")
    ]

    static let source = "https://raw.githubusercontent.com/xajik/tsq-sandbox-setup/4d54acd95b7ccd07332906af27775a2d25bd62ba"
    static let guest: [Self] = {
        var items: [Self] = [
            .init("Ubuntu 24.04", ". /etc/os-release && test \"$ID:$VERSION_ID\" = ubuntu:24.04"),
            .init("systemd", "test -d /run/systemd/system"),
            .init("Workspace", "mountpoint -q /root/workspace && test -w /root/workspace")
        ]
        let packages = """
        ca-certificates git openssh-client curl jq unzip tmux sudo build-essential sqlite3 python3 python3-venv python3-pip
        dbus-user-session gnome-keyring libsecret-tools xvfb openbox x11vnc novnc websockify xterm x11-utils xdotool
        xclip scrot fonts-liberation fonts-noto-color-emoji fonts-ipafont-gothic fonts-wqy-zenhei fonts-freefont-ttf
        """
        for package in packages.split(whereSeparator: \.isWhitespace) {
            items.append(.init(String(package), "dpkg-query -W -f='${Status}' \(package) | grep -qx 'install ok installed'",
                               "apt-get install -y \(package)"))
        }
        items += [
            .init("Node.js 22+", "node -e 'process.exit(Number(process.versions.node.split(\".\")[0]) < 22 ? 1 : 0)'",
                  "curl -fsSL https://deb.nodesource.com/setup_22.x | bash - && apt-get install -y nodejs",
                  existing: "command -v node"),
            .init("npm", "npm --version", "apt-get install -y npm")
        ]
        for (name, package) in [("claude","@anthropic-ai/claude-code"), ("codex","@openai/codex"),
                                ("playwright","playwright"), ("skills","skills"), ("wrangler","wrangler")] {
            items.append(.init(name, "\(name) --version", "npm install -g \(package)"))
        }
        items += [
            .init("Chromium", "chromium --version", """
                playwright install --with-deps chromium
                binary=$(find /opt/pw -type f -name chrome -print -quit)
                test -x "$binary"
                ln -sfn "$binary" /usr/local/bin/chromium
                """),
            .init("uv", "uv --version", "curl -LsSf https://astral.sh/uv/install.sh | sh"),
            .init("browser-harness", "command -v browser-harness", "uv tool install browser-harness"),
            .init("browser-use", "command -v browser-use", "uv tool install browser-use"),
            // Setup's own shell has /root/.local/bin on PATH, but an agent's shell may not: link the tools
            // where every shell finds them, as the setup repository does.
            .init("Tools on PATH", "env -i PATH=/usr/local/bin:/usr/bin:/bin sh -c 'command -v uv && command -v browser-harness && command -v browser-use' >/dev/null", """
                for tool in uv browser-harness browser-use; do ln -sf "/root/.local/bin/$tool" "/usr/local/bin/$tool"; done
                """),
            .init("Browser skill", "test -f /root/.agents/skills/browser-harness/SKILL.md", """
                skills add browser-use/browser-harness -g -y
                mkdir -p /root/.claude/skills
                ln -sfn /root/.agents/skills/browser-harness /root/.claude/skills/browser-harness
                """),
            .init("GitButler CLI", "but --version", """
                export GITBUTLER_NONINTERACTIVE=1
                curl -fsSL https://gitbutler.com/install.sh | sh
                ln -sf /root/.local/bin/but /usr/local/bin/but
                but config metrics disable
                """),
            .init("GitButler skill", "test -f /root/.agents/skills/but/SKILL.md", """
                but skill install --global --path '~/.agents/skills/but'
                mkdir -p /root/.claude/skills
                ln -sfn /root/.agents/skills/but /root/.claude/skills/but
                """),
            .init("rtk", "rtk --version", """
                curl -fsSL https://raw.githubusercontent.com/rtk-ai/rtk/refs/heads/master/install.sh | sh
                ln -sf /root/.local/bin/rtk /usr/local/bin/rtk
                """),
            // Claude Code only. Codex asks a person to trust every new hook before its first prompt, which
            // stalls an unattended task, and bypassing that trust would also run hooks a task writes itself.
            .init("rtk hooks", "grep -q 'rtk hook' /root/.claude/settings.json", """
                install -d -m 700 /root/.claude
                rtk init -g --agent claude --auto-patch
                """),
            .init("No Codex hook to trust", "! grep -qs 'rtk hook codex' /root/.codex/hooks.json", "rtk init -g --codex --uninstall"),
            // An agent CLI that opens on a question never reaches its first prompt, and the daemon can't answer for the
            // user: trust the workspace (and its subfolders) and skip first-run screens, for both providers, the same
            // way on every machine. The daemon also trusts Codex's folder per run, and skips Codex's hook review.
            .init("Agent starts without a prompt", """
                grep -A1 -xF '[projects."/root/workspace"]' /root/.codex/config.toml | grep -qx 'trust_level = "trusted"' &&
                  jq -e '.skipDangerousModePermissionPrompt == true' /root/.claude/settings.json &&
                  jq -e '.hasCompletedOnboarding == true and .projects["/root/workspace"].hasTrustDialogAccepted == true' /root/.claude.json
                """, """
                umask 077
                install -d -m 700 /root/.claude /root/.codex
                grep -qxF '[projects."/root/workspace"]' /root/.codex/config.toml 2>/dev/null ||
                  printf '\\n[projects."/root/workspace"]\\ntrust_level = "trusted"\\n' >> /root/.codex/config.toml
                # Merged, because the rtk install may already have written hooks here.
                f=/root/.claude/settings.json
                test -s "$f" || echo '{}' > "$f"
                jq '.skipDangerousModePermissionPrompt = true' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
                f=/root/.claude.json
                test -s "$f" || echo '{}' > "$f"
                jq '.hasCompletedOnboarding = true | .projects["/root/workspace"].hasTrustDialogAccepted = true' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
                """),
            .init("sqlite-vec", "/opt/agent-memory/venv/bin/python -c 'import sqlite_vec'", """
                python3 -m venv /opt/agent-memory/venv
                /opt/agent-memory/venv/bin/pip install sqlite-vec
                """),
            .init("OMLX on this Mac", "grep -qx 'OMLX_URL=http://host.lima.internal:8000/v1' /etc/environment", """
                curl --max-time 5 -fsS http://host.lima.internal:8000/v1/models | jq -e .data
                echo 'OMLX_URL=http://host.lima.internal:8000/v1' >> /etc/environment
                """, optional: true),
            .init("GitHub SSH key", "test -s /root/.ssh/id_ed25519_github.pub", """
                install -d -m 700 /root/.ssh
                test -f /root/.ssh/id_ed25519_github || ssh-keygen -q -t ed25519 -N '' -f /root/.ssh/id_ed25519_github
                printf '\\nHost github.com\\n  IdentityFile /root/.ssh/id_ed25519_github\\n  IdentitiesOnly yes\\n' >> /root/.ssh/config
                chmod 600 /root/.ssh/config
                """, optional: true),
            .init("TaskSquad daemon", "tsq --sandbox-support | grep -qx agent-token-v1", daemonInstall,
                  existing: "command -v tsq")
        ]
        for (path, hash) in [
            ("scripts/tsq-kr", "faabb9a22c79a81985869ef92cc8f07709f55fdf3a54ec8ce3343e90ea3b1142"),
            ("scripts/tsq-autoupdate", "f39883243149a83783cd766f4a877e1548057846fa17b58996b5292b28bf0a63"),
            ("scripts/sandbox-browser", "6ad686498eb00b309e72053c6110eddc5b36609fd8903defeb079e1c367645f1"),
            ("scripts/memory", "0ff5af79238349f60aede4671696f22c3d0bf753e41bfc8062747dac6c81a108"),
            ("systemd/tsq.service", "5427de4a4f2cb64fd4fd775bd8a0088f1da9b17e49d08abbc9f7c3d08bf29525"),
            ("systemd/tsq-autoupdate.service", "00bfc7699ce2d49727a00903b802f585f0c3d9bf852be575a38c1cf39839aed0"),
            ("systemd/tsq-autoupdate.timer", "f447dc4f6fb1fce537514e4929a6fd10d6c2cde804f18b3bdf633aa149692adb"),
            ("templates/AGENTS.md", "dc00b8b07d2482f69cd7fd88640718371a097ba86f835e3cd1e8947dfd9d0e9f")
        ] {
            let name = String(path.split(separator: "/").last!)
            let script = path.hasPrefix("scripts/")
            let dest = (script ? "/usr/local/bin/" : path.hasPrefix("systemd/") ? "/etc/systemd/system/" : "/opt/") + name
            items.append(.init(name, "echo '\(hash)  \(dest)' | sha256sum -c -", """
                temp=$(mktemp)
                trap 'rm -f "$temp"' EXIT
                curl -fsSL \(source)/\(path) -o "$temp"
                echo "\(hash)  $temp" | sha256sum -c -
                install -m \(script ? "755" : "644") "$temp" \(dest)
                """, existing: "test -e \(dest)"))
        }
        return items
    }()

    private static let daemonInstall = """
    case "$(uname -m)" in aarch64|arm64) arch=arm64 ;; x86_64) arch=x86_64 ;; *) exit 1 ;; esac
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    cd "$tmp"
    tag=$(curl -fsSL https://api.github.com/repos/xajik/tasksquad/releases/latest | jq -er .tag_name)
    asset="tsq_Linux_$arch.tar.gz"
    for file in "$asset" checksums.txt; do
      curl -fsSL "https://github.com/xajik/tasksquad/releases/download/$tag/$file" -o "$file"
    done
    awk -v file="$asset" '$2 == file' checksums.txt | sha256sum -c -
    tar -xzf "$asset" tsq
    ./tsq --sandbox-support | grep -qx agent-token-v1
    install -m 755 tsq /usr/local/bin/tsq
    """
}
