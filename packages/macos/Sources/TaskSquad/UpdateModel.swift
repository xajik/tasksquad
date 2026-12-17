import AppKit
import SwiftUI
import TaskSquadCore
import TaskSquadDesign
import TaskSquadMacPlatform
import UserNotifications

/// Checks for new versions of the app and installs them when asked (or by
/// itself, when the user turned that on). Running tasks are never stopped: a
/// downloaded update waits until the local daemon is idle.
@MainActor final class UpdateModel: ObservableObject {
    enum Phase: Equatable { case idle, checking, downloading, waiting, installing, failed(String) }

    /// How an update interacts with the rest of the app.
    struct Host {
        /// Stops new tasks from starting, or returns false while one is running.
        var hold: @MainActor () async -> Bool
        /// Undoes `hold` after a failed installation.
        var release: @MainActor () async -> Void
        /// Quits; the new version is opened once this process is gone.
        var reopen: @MainActor () throws -> Void
    }

    static let notificationID = "ai.tasksquad.update"
    private enum Key { static let check = "update.check", install = "update.install", previews = "update.previews", dismissed = "update.dismissed", notified = "update.notified" }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var available: AvailableUpdate?
    /// Result of the last check, shown in Settings.
    @Published private(set) var checkResult: String?
    @Published private var dismissedVersion: String?
    @Published var checksAutomatically: Bool { didSet { defaults.set(checksAutomatically, forKey: Key.check) } }
    @Published var installsAutomatically: Bool { didSet { defaults.set(installsAutomatically, forKey: Key.install) } }
    @Published var includesPreviews: Bool {
        didSet { defaults.set(includesPreviews, forKey: Key.previews); Task { await check() } }
    }

    let currentVersion: String
    var host: Host?
    private let updater: (any SoftwareUpdater)?
    private let defaults: UserDefaults
    private let idlePoll: Duration
    private var installation: Task<Void, Never>?
    private var checking: Task<Void, Never>?

    init(version: String = Bundle.main.object(forInfoDictionaryKey: "TSQVersion") as? String ?? "dev",
         updater: (any SoftwareUpdater)? = nil, defaults: UserDefaults = .standard, idlePoll: Duration = .seconds(3)) {
        currentVersion = version; self.defaults = defaults; self.idlePoll = idlePoll
        self.updater = updater ?? MacAppUpdater(version: version)
        checksAutomatically = defaults.object(forKey: Key.check) as? Bool ?? true
        installsAutomatically = defaults.bool(forKey: Key.install)
        includesPreviews = defaults.object(forKey: Key.previews) as? Bool ?? (ReleaseVersion(version)?.isPreview == true)
        dismissedVersion = defaults.string(forKey: Key.dismissed)
    }

    /// False for development builds, which have no version to compare.
    var supported: Bool { updater != nil }
    var isInstalling: Bool { installation != nil }
    var canInstall: Bool { available != nil && !isInstalling && phase != .checking }
    /// "Later" hides the banner for that version; the menus keep offering it.
    var showsBanner: Bool { available != nil && (isInstalling || isFailed || available?.version != dismissedVersion) }
    private var isFailed: Bool { if case .failed = phase { true } else { false } }

    var message: String {
        guard let version = available?.version else { return "" }
        return switch phase {
        case .idle, .checking: "TaskSquad \(version) is available. You have \(currentVersion)."
        case .downloading: "Downloading TaskSquad \(version)…"
        case .waiting: "TaskSquad \(version) is ready. It installs when running tasks and Portals finish."
        case .installing: "Installing TaskSquad \(version)…"
        case .failed(let reason): "TaskSquad \(version) was not installed. \(reason)"
        }
    }

    /// Checks shortly after launch and then every six hours, whether or not a window is open.
    func start() {
        guard supported, checking == nil else { return }
        checking = Task { await run() }
    }
    private func run() async {
        do {
            try await Task.sleep(for: .seconds(10))
            while true {
                if checksAutomatically {
                    await check()
                    if available != nil { if installsAutomatically { install() } else { await notify() } }
                }
                try await Task.sleep(for: .seconds(6 * 3600))
            }
        } catch {} // cancelled
    }

    func check() async {
        guard let updater, !isInstalling, phase != .checking else { return }
        phase = .checking
        do {
            available = try await updater.check(includePreviews: includesPreviews)
            checkResult = available.map { "Version \($0.version) is available." } ?? "TaskSquad is up to date."
        } catch {
            checkResult = "Could not check for updates. \(error.localizedDescription)"
            Log.warn("[update] check failed: \(error.localizedDescription)")
        }
        phase = .idle
    }

    func dismiss() {
        dismissedVersion = available?.version
        defaults.set(dismissedVersion, forKey: Key.dismissed)
        if isFailed { phase = .idle }
    }

    func install() {
        guard canInstall, let updater, let available else { return }
        phase = .downloading
        installation = Task {
            do { try await install(available, with: updater) }
            catch where Task.isCancelled || error is CancellationError { phase = .idle }
            catch {
                Log.error("[update] \(available.version) was not installed: \(error.localizedDescription)")
                phase = .failed(error.localizedDescription)
            }
            installation = nil
        }
    }

    /// Possible until the app is being replaced.
    func cancel() { if phase == .downloading || phase == .waiting { installation?.cancel() } }

    private func install(_ update: AvailableUpdate, with updater: any SoftwareUpdater) async throws {
        Log.info("[update] downloading TaskSquad \(update.version)")
        let staged = try await updater.stage(update)
        defer { staged.discard() }
        try Task.checkCancellation()
        while let host, await !host.hold() {
            phase = .waiting
            try await Task.sleep(for: idlePoll)
        }
        phase = .installing
        do {
            try staged.install()
            Log.info("[update] installed TaskSquad \(update.version), reopening")
            try host?.reopen()
            available = nil // only the quit is left
        } catch { await host?.release(); throw error }
    }

    /// One notification per version, and only if the user already allows them.
    private func notify() async {
        guard let version = available?.version, version != dismissedVersion, defaults.string(forKey: Key.notified) != version,
              Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        guard await center.notificationSettings().authorizationStatus == .authorized else { return }
        let content = UNMutableNotificationContent()
        content.title = "TaskSquad \(version) is available"
        content.body = "Open TaskSquad to update."
        try? await center.add(UNNotificationRequest(identifier: Self.notificationID, content: content, trigger: nil))
        defaults.set(version, forKey: Key.notified)
    }
}

extension View {
    /// Goes on a window's detail column: an inset on the split view itself would cover the top of its columns.
    func updateBanner(_ updates: UpdateModel) -> some View {
        safeAreaInset(edge: .top, spacing: 0) { UpdateBanner(updates: updates) }
    }
}

/// Notice of a new version with the button that installs it.
struct UpdateBanner: View {
    @ObservedObject var updates: UpdateModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        if updates.showsBanner {
            HStack(spacing: 12) {
                if updates.isInstalling { ProgressView().controlSize(.small) } else { Icon(.download) }
                Text(updates.message).font(Theme.body).lineLimit(3).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("update-message")
                if updates.isInstalling {
                    if updates.phase != .installing { Button("Cancel") { updates.cancel() } }
                } else {
                    if let page = updates.available?.pageURL { Button("What's New") { openURL(page) } }
                    Button("Later") { updates.dismiss() }
                    Button(updates.phase.isFailure ? "Try Again" : "Update and Relaunch") { updates.install() }
                        .buttonStyle(.borderedProminent).disabled(!updates.canInstall).accessibilityIdentifier("update-install")
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(Theme.card)
            .overlay(alignment: .bottom) { Divider() }
        }
    }
}

extension UpdateModel.Phase {
    var isFailure: Bool { if case .failed = self { true } else { false } }
}

/// The update entry in the app menu and the menu bar extra.
struct UpdateMenuItem: View {
    @ObservedObject var updates: UpdateModel
    var body: some View {
        if updates.isInstalling { Button(updates.message) {}.disabled(true) }
        else if let version = updates.available?.version { Button("Update to \(version) and Relaunch") { updates.install() }.disabled(!updates.canInstall) }
        else { Button(updates.phase == .checking ? "Checking for Updates…" : "Check for Updates…") { Task { await updates.check() } }.disabled(!updates.supported || updates.phase == .checking) }
    }
}

/// Settings → General → Updates.
struct UpdateSettings: View {
    @ObservedObject var updates: UpdateModel
    var body: some View {
        Section {
            LabeledContent("Version \(updates.currentVersion)") {
                if updates.available != nil, !updates.isInstalling { Button("Update and Relaunch") { updates.install() }.disabled(!updates.canInstall) }
                else { Button("Check Now") { Task { await updates.check() } }.disabled(!updates.supported || updates.isInstalling || updates.phase == .checking) }
            }
            Toggle("Check for Updates Automatically", isOn: $updates.checksAutomatically)
            Toggle("Install Updates Automatically", isOn: $updates.installsAutomatically).disabled(!updates.checksAutomatically)
            Toggle("Include Preview Versions", isOn: $updates.includesPreviews)
        } header: { Text("Updates") } footer: {
            Text(!updates.supported ? "This development build can't update itself."
                 : updates.isInstalling || updates.phase.isFailure ? updates.message
                 : updates.checkResult ?? "Updates install once no local task is running, then TaskSquad reopens.")
        }
        .disabled(!updates.supported)
    }
}
