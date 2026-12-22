import Darwin
import Foundation
import SwiftUI
import TaskSquadCore

/// Logins and tokens for a sandbox's agents. They live in `secrets.env` at the root of the shared folder, which
/// the VM sees as /root/workspace/secrets.env. The folder's `.gitignore` keeps the file out of git.
enum SandboxSecrets {
    static let file = "secrets.env"
    static let guestPath = "/root/workspace/" + file
    static let header = [
        "# Logins and tokens for the agents in this sandbox. Agents read every credential from this file.",
        "# One KEY='value' per line. Git ignores this file: never commit, print or share it."
    ]

    struct Entry: Identifiable, Equatable {
        let id = UUID()
        var key = ""
        var value = ""
    }

    /// Shell names, so agents can load the file with `set -a; . secrets.env; set +a`.
    static func isValid(_ key: String) -> Bool { key.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]{0,}/) != nil }

    /// The entries to write, without blank rows, or an error that names the first problem.
    static func validated(_ entries: [Entry]) throws -> [(key: String, value: String)] {
        var seen = Set<String>()
        var pairs = [(key: String, value: String)]()
        for entry in entries {
            let key = entry.key.trimmingCharacters(in: .whitespaces)
            if key.isEmpty && entry.value.isEmpty { continue }
            guard isValid(key) else {
                throw ConfigurationError("Name each secret with letters, digits and underscores, not starting with a digit, like MAIL_PASSWORD. \(key.isEmpty ? "One has no name." : "\"\(key)\" doesn't fit.")")
            }
            guard !entry.value.contains(where: \.isNewline) else { throw ConfigurationError("The value of \(key) has a line break. Each secret must fit on one line.") }
            guard seen.insert(key).inserted else { throw ConfigurationError("\(key) is listed twice.") }
            pairs.append((key, entry.value))
        }
        return pairs
    }

    /// `KEY='value'`: single quotes keep spaces, `#` and `$` literal when the file is sourced.
    static func line(_ key: String, _ value: String) -> String {
        key + "='" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func assignment(_ line: String) -> (key: String, value: String)? {
        var text = Substring(line.trimmingCharacters(in: .whitespaces))
        if text.hasPrefix("export ") { text = text.dropFirst("export ".count) }
        guard let equals = text.firstIndex(of: "="), isValid(String(text[..<equals])) else { return nil }
        var value = String(text[text.index(after: equals)...])
        if value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") {
            value = String(value.dropFirst().dropLast()).replacingOccurrences(of: "'\\''", with: "'")
        } else if value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") {
            value = String(value.dropFirst().dropLast())
        }
        return (String(text[..<equals]), value)
    }

    private static func url(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(file)
        // Never read through a link the agent could have left in the file's place.
        if (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeSymbolicLink {
            throw ConfigurationError("\(url.path) is a link. Remove it, then save the secrets again.")
        }
        return url
    }

    /// The secrets saved in the folder, in file order.
    static func load(from folder: URL) throws -> [Entry] {
        let url = try url(in: folder)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.components(separatedBy: .newlines).compactMap(assignment).map { Entry(key: $0.key, value: $0.value) }
    }

    /// Writes the secrets and makes sure git ignores them. Other lines, such as comments, are kept. With
    /// `replacing`, secrets missing from `pairs` are removed; otherwise they are kept.
    static func save(_ pairs: [(key: String, value: String)], in folder: URL, replacing: Bool = false) throws {
        let url = try url(in: folder)
        var lines = (try? String(contentsOf: url, encoding: .utf8))?.components(separatedBy: "\n") ?? header
        while lines.last?.isEmpty == true { lines.removeLast() }
        let keys = Set(pairs.map(\.key))
        if replacing { lines.removeAll { assignment($0).map { !keys.contains($0.key) } ?? false } }
        for (key, value) in pairs {
            if let i = lines.firstIndex(where: { assignment($0)?.key == key }) { lines[i] = line(key, value) }
            else { lines.append(line(key, value)) }
        }
        // The file is only ever readable by this user, even for a moment: write a private copy, then swap it in.
        let temp = folder.appendingPathComponent(".\(file).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temp.path, contents: Data((lines.joined(separator: "\n") + "\n").utf8),
                                             attributes: [.posixPermissions: 0o600]) else {
            throw ConfigurationError("Couldn't write \(url.path).")
        }
        guard rename(temp.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temp)
            throw ConfigurationError("Couldn't write \(url.path).")
        }
        try ignore(in: folder)
    }

    /// Adds `/secrets.env` to the `.gitignore` at the folder's root, creating it when needed.
    static func ignore(in folder: URL) throws {
        let url = folder.appendingPathComponent(".gitignore")
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let rules = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard !rules.contains(where: { $0 == file || $0 == "/" + file }) else { return }
        let start = text.isEmpty || text.hasSuffix("\n") ? text : text + "\n"
        try Data((start + "# TaskSquad sandbox secrets\n/\(file)\n").utf8).write(to: url, options: .atomic)
    }
}

/// Name and value rows for the agents' secrets. Values are masked.
struct SandboxSecretsEditor: View {
    @Binding var entries: [SandboxSecrets.Entry]

    var body: some View {
        ForEach($entries) { $entry in
            HStack {
                TextField("NAME", text: $entry.key, prompt: Text("MAIL_ADDRESS"))
                    .labelsHidden().font(.system(.body, design: .monospaced)).frame(maxWidth: 200)
                    .autocorrectionDisabled()
                SecureField("Value", text: $entry.value, prompt: Text("Value")).labelsHidden()
                Button { entries.removeAll { $0.id == entry.id } } label: { Image(systemName: "minus.circle") }
                    .buttonStyle(.borderless).help("Remove this secret")
            }
        }
        Button("Add Secret") { entries.append(.init()) }.accessibilityIdentifier("sandbox-add-secret")
    }
}

/// Edits the secrets of a sandbox that already exists.
struct SandboxSecretsSheet: View {
    let box: SandboxMachine
    @Bindable var manager: SandboxManager
    @Environment(\.dismiss) private var dismiss
    @State private var entries = [SandboxSecrets.Entry]()
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    SandboxSecretsEditor(entries: $entries)
                } header: { Text("Secrets") } footer: {
                    Text("Saved to \(SandboxSecrets.file) in the shared folder, which git ignores. The agents read every login and token from it at \(SandboxSecrets.guestPath).")
                        .foregroundStyle(.secondary)
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    do { try manager.saveSecrets(entries, for: box); dismiss() }
                    catch { self.error = error.localizedDescription }
                }.keyboardShortcut(.defaultAction)
            }.padding(16)
        }
        .frame(width: 560, height: 420)
        .task {
            do { entries = try SandboxSecrets.load(from: box.workspace) } catch { self.error = error.localizedDescription }
            if entries.isEmpty { entries = [.init()] }
        }
    }
}
