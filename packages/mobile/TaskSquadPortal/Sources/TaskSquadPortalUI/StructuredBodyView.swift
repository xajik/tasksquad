import SwiftUI
import TaskSquadPortal
import TaskSquadDesign

/// A JSON or YAML agent reply as a headline over label/value rows (web: Dashboard `data-structured-body`).
public struct StructuredBodyView: View {
    let formatted: FormattedBody
    public init(_ formatted: FormattedBody) { self.formatted = formatted }
    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let headline = formatted.headline { Text(headline).font(TSQTheme.body).lineSpacing(4) }
            if !formatted.rows.isEmpty {
                Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
                    ForEach(Array(formatted.rows.enumerated()), id: \.offset) { _, row in
                        GridRow {
                            Text(row.label).foregroundStyle(TSQTheme.mutedForeground).frame(minWidth: 90, alignment: .leading)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(row.value).frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .font(TSQTheme.callout)
            }
        }
        .foregroundStyle(TSQTheme.foreground).textSelection(.enabled).accessibilityIdentifier("structured-body")
    }
}
