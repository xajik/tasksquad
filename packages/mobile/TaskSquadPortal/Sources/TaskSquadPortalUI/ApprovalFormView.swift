import SwiftUI
import TaskSquadPortal
import TaskSquadDesign

/// An agent's `needs_input` request (radio, checkbox, text), sent back as a YAML
/// `approval_response` reply (web: components/ApprovalForm.tsx).
public struct ApprovalFormView: View {
    let request: ApprovalRequest
    let maxReplyLength: Int?
    let onSubmit: (String) async throws -> Void
    let onFreeText: () -> Void
    @State private var answers: [String: ApprovalAnswer] = [:]
    @State private var error = ""
    @State private var busy = false

    public init(request: ApprovalRequest, maxReplyLength: Int? = nil, onSubmit: @escaping (String) async throws -> Void, onFreeText: @escaping () -> Void) {
        self.request = request; self.maxReplyLength = maxReplyLength; self.onSubmit = onSubmit; self.onFreeText = onFreeText
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Needs your approval").font(TSQTheme.caption.weight(.semibold)).textCase(.uppercase).foregroundStyle(TSQTheme.amber)
                Text(request.title).font(TSQTheme.headline)
                if let reason = request.reason, !reason.isEmpty { Text(reason).font(TSQTheme.callout).foregroundStyle(TSQTheme.mutedForeground) }
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { ForEach(request.fields) { field($0) } }
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize).frame(maxHeight: 320).fixedSize(horizontal: false, vertical: true)
            if !error.isEmpty {
                Text(error).font(TSQTheme.callout).foregroundStyle(TSQTheme.destructive).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("approval-error")
            }
            HStack(spacing: 12) {
                Button { Task { await submit() } } label: {
                    HStack(spacing: 6) { if busy { ProgressView().controlSize(.mini) }; Text("Send Answers") }
                }
                .buttonStyle(.glassProminent).disabled(busy).accessibilityIdentifier("approval-submit")
                Button("Reply with Text Instead", action: onFreeText).buttonStyle(.borderless).font(TSQTheme.callout)
                    .accessibilityIdentifier("approval-free-text")
                Spacer(minLength: 0)
            }
        }
        .padding(14).tsqGlass(tint: TSQTheme.amber.opacity(0.3), radius: 18)
        .accessibilityElement(children: .contain).accessibilityIdentifier("approval-form")
    }

    @ViewBuilder private func field(_ f: ApprovalField) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            (Text(f.label) + (f.required ? Text(" *").foregroundColor(TSQTheme.destructive) : Text(""))).font(TSQTheme.callout.weight(.medium))
            switch f.type {
            case .text:
                TextField("", text: text(f), axis: .vertical).lineLimit(2...6).textFieldStyle(.roundedBorder)
                    .accessibilityLabel(f.label)
            case .radio:
                ForEach(f.options) { o in
                    choice(o.label, selected: answers[f.id] == .one(o.id)) { answers[f.id] = .one(o.id) }
                }
            case .checkbox:
                ForEach(f.options) { o in
                    let current = selection(f)
                    Toggle(o.label, isOn: Binding(get: { current.contains(o.id) }, set: { on in
                        answers[f.id] = .many(on ? current + [o.id] : current.filter { $0 != o.id })
                    }))
                    #if os(macOS)
                    .toggleStyle(.checkbox)
                    #endif
                }
            }
        }
    }

    /// One radio option; a button so it reads the same on macOS and iOS.
    private func choice(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(label, systemImage: selected ? "largecircle.fill.circle" : "circle").foregroundStyle(TSQTheme.foreground)
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func selection(_ f: ApprovalField) -> [String] { if case .many(let ids)? = answers[f.id] { ids } else { [] } }
    private func text(_ f: ApprovalField) -> Binding<String> {
        Binding(get: { if case .one(let s)? = answers[f.id] { s } else { "" } },
                set: { answers[f.id] = .one(String($0.prefix(f.maxLength ?? 1000))) })
    }

    private func submit() async {
        if let problem = request.validate(answers, maxReplyLength: maxReplyLength) { error = problem; return }
        busy = true; error = ""; defer { busy = false }
        do { try await onSubmit(request.response(answers)) } catch { self.error = error.localizedDescription }
    }
}
