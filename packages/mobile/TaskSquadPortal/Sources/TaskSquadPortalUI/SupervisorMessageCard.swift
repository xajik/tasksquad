import SwiftUI
import TaskSquadPortal
import TaskSquadDesign

/// A supervisor report in a conversation: a folded card showing its summary, with the
/// full report and any attachments on demand (web: MessageBubble `isSupervisor`).
public struct SupervisorMessageCard<Attachments: View>: View {
    let message: CustomerRecord
    let attachments: Attachments
    @State private var expanded: Bool
    @State private var showsAttachments = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    public init(message: CustomerRecord, expanded: Bool = false, @ViewBuilder attachments: () -> Attachments) {
        self.message = message; _expanded = State(initialValue: expanded); self.attachments = attachments()
    }
    public var body: some View {
        let summary = message.supervisorSummary, count = message.records("attachments").count
        VStack(alignment: .leading, spacing: 0) {
            Button { toggle($expanded) } label: {
                HStack(spacing: 8) {
                    TSQIcon("shield-alert", size: 14)
                    Text("SUPERVISOR").font(.caption.weight(.semibold)).kerning(0.5).fixedSize()
                    Spacer(minLength: 8)
                    if !expanded, !summary.isEmpty {
                        Text(summary).font(.caption).foregroundStyle(TSQTheme.foreground.opacity(0.8)).lineLimit(1).truncationMode(.tail)
                    }
                    Text(expanded ? "Hide" : "Show").font(.caption).fixedSize()
                }
                .foregroundStyle(TSQTheme.warning)
                .padding(.horizontal, 12).padding(.vertical, 8).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore).accessibilityAddTraits(.isButton)
            .accessibilityLabel(summary.isEmpty ? "Supervisor report" : "Supervisor: " + summary)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityIdentifier("supervisor-message")
            if expanded {
                Divider()
                Text(message.text("body")).font(.system(.caption, design: .monospaced)).foregroundStyle(TSQTheme.foreground.opacity(0.8))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 8)
            }
            if count > 0 {
                Divider()
                VStack(alignment: .leading, spacing: 8) {
                    Button { toggle($showsAttachments) } label: {
                        Label((showsAttachments ? "Hide " : "Show \(count) ") + (count == 1 ? "attachment" : "attachments"), systemImage: "photo")
                            .font(.caption).foregroundStyle(TSQTheme.mutedForeground).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    // Built only when shown, so a folded report downloads nothing.
                    if showsAttachments { attachments }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
        .background(TSQTheme.muted, in: shape).clipShape(shape).overlay(shape.strokeBorder(TSQTheme.border))
        .frame(maxWidth: 672).frame(maxWidth: .infinity)
    }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: TSQTheme.radius, style: .continuous) }
    private func toggle(_ value: Binding<Bool>) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: TSQTheme.motionBase)) { value.wrappedValue.toggle() }
    }
}
