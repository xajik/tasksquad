import TaskSquadPortalUI
import TaskSquadDesign
import SwiftUI

typealias Badge = TSQBadge
typealias Card = TSQCard
typealias EmptyState = TSQEmptyState
typealias StatusDot = TSQStatusDot

/// macOS call sites name icons with `LucideIcon`; the shared views take the file name.
extension TSQEmptyState {
    init(icon: LucideIcon, title: String, message: String, @ViewBuilder actions: () -> Actions) {
        self.init(icon: icon.rawValue, title: title, message: message, actions: actions)
    }
}
extension TSQEmptyState where Actions == EmptyView {
    init(icon: LucideIcon, title: String, message: String) { self.init(icon: icon.rawValue, title: title, message: message) }
}

/// Shared destructive callout, inset like the macOS panes expect.
struct ErrorBanner: View {
    let message: String
    var dismiss: (() -> Void)?
    var body: some View { TSQErrorBanner(message, dismiss: dismiss).padding(.horizontal, 16).padding(.vertical, 10) }
}

/// An error floating over a window's content. The surface is opaque so the
/// message stays readable whatever is underneath.
struct ErrorToast: View {
    let message: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.destructive).accessibilityHidden(true)
            Text(message).font(Theme.body.weight(.medium)).foregroundStyle(.primary).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true).accessibilityIdentifier("error-toast")
            Button(action: dismiss) { Image(systemName: "xmark").frame(minWidth: 28, minHeight: 28).contentShape(Rectangle()) }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Dismiss").accessibilityLabel("Dismiss")
        }
        .padding(.leading, 14).padding(.trailing, 8).padding(.vertical, 8)
        .background(Theme.destructive.opacity(0.14), in: shape)
        .background(Color(nsColor: .windowBackgroundColor), in: shape)
        .overlay(shape.strokeBorder(Theme.destructive.opacity(0.6)))
        .shadow(color: .black.opacity(0.3), radius: 16, y: 6)
        .frame(maxWidth: 560).padding(.horizontal, 16).padding(.top, 10)
        .onAppear { AccessibilityNotification.Announcement(message).post() }
        .onChange(of: message) { AccessibilityNotification.Announcement(message).post() }
    }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 12, style: .continuous) }
}
