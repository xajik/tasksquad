import Foundation
import TaskSquadCore

/// `tsq update [--check]` (Go: cmd/update).
enum UpdateCommand {
    static func run(_ arguments: [String], _ c: CLIContext) async -> Int32 {
        let flags = GoFlagSet("tsq update", output: c.stderr)
        flags.bool("check", false, "only report whether an update is available")
        do { try flags.parse(arguments) } catch GoFlagSet.ParseError.help { return 0 } catch { return 2 }
        do { try await update(checkOnly: flags[bool: "check"], c); return 0 } catch {
            c.printError("error: \(error.localizedDescription)")
            return 1
        }
    }

    private static func update(checkOnly: Bool, _ c: CLIContext) async throws {
        guard let updater = c.updater(c.version) else {
            throw UpdateError("this tsq (\(c.version)) is a development build or not part of the TaskSquad app, so it can't update itself")
        }
        guard let release = try await updater.check(includePreviews: ReleaseVersion(updater.currentVersion)?.isPreview == true) else {
            c.print("tsq \(updater.currentVersion) is up to date.")
            return
        }
        c.print("tsq \(release.version) is available (installed: \(updater.currentVersion)).")
        if let page = release.pageURL { c.print(page.absoluteString) }
        if checkOnly { c.print("Run: tsq update"); return }
        if await updater.isAppRunning() {
            throw UpdateError("TaskSquad is open; update it from the app, or quit it and run this again")
        }
        c.print("Downloading and verifying...")
        let staged = try await updater.stage(release)
        defer { staged.discard() }
        try staged.install()
        c.print("Updated to tsq \(release.version). Restart the daemon if it is running.")
    }
}
