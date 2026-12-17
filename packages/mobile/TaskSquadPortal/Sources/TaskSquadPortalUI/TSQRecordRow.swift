import SwiftUI
import TaskSquadPortal
import TaskSquadDesign

/// One record in a list: title, status, who or what it belongs to, and when.
/// The same row on macOS, iPadOS and iOS; the system list supplies selection,
/// separators and disclosure indicators.
public struct TSQRecordRow: View {
    let title: String
    let status: String
    let paused: Bool
    let detail: String?
    let summary: String?
    let tags: [String]
    let date: Date?
    public init(title: String, status: String = "", paused: Bool = false, detail: String? = nil, summary: String? = nil, tags: [String] = [], date: Date? = nil) {
        self.title = title; self.status = status; self.paused = paused; self.detail = detail; self.summary = summary; self.tags = tags; self.date = date
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(TSQTheme.body.weight(.semibold))
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
            if !status.isEmpty || paused || date != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        badges.fixedSize()
                        Spacer(minLength: 4)
                        timestamp.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        badges
                        timestamp
                    }
                }
            }
            if let detail, !detail.isEmpty {
                Text(detail).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
            }
            if let summary, !summary.isEmpty { Text(summary).font(TSQTheme.callout).foregroundStyle(.secondary).lineLimit(2) }
            if !tags.isEmpty { Text(tags.map { "#" + $0 }.joined(separator: " ")).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var badges: some View {
        if !status.isEmpty { TSQBadge(status: status) }
        if paused { TSQBadge("Paused", variant: .warning) }
    }

    @ViewBuilder private var timestamp: some View {
        if let date {
            Text(date, format: .relative(presentation: .named))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}
