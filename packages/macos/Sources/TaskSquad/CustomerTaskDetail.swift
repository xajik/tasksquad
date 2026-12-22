import AppKit
import SwiftUI
import TaskSquadCore
import TaskSquadPortal
import TaskSquadDesign
import TaskSquadPortalUI
import UniformTypeIdentifiers

struct CustomerTaskDetail: View {
    @ObservedObject var model: CustomerWorkspaceModel
    @ObservedObject var ui: WorkspaceUI
    let record: CustomerRecord
    var supervisorOnly = false
    @State private var reply = ""
    @State private var files: [CustomerUpload] = []
    @State private var scheduled = false
    @State private var scheduledDate = Date().addingTimeInterval(3600)
    /// Whether the conversation is scrolled to the end. New messages scroll into
    /// view only then, so reading older ones is never interrupted.
    @State private var atLatest = true
    @State private var hoveredMessage: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sending = false
    @State private var supervisorPort = "7374"
    @State private var dropTargeted = false
    @FocusState private var replyFocused: Bool
    /// The agent's live status line from its CLI hooks, streamed over the terminal relay.
    @State private var liveLine: PortalLiveStatus.Line?
    /// Structured agent replies shown as their raw JSON/YAML text (web: "Show raw").
    @State private var rawMessages: Set<String> = []
    /// The message whose approval form was swapped for the text reply field.
    @State private var freeTextFor: String?
    private var shownMessages: [CustomerRecord] { supervisorOnly ? model.messages.filter { $0.text("role") == "supervisor" } : model.messages }
    private var replyDraft: WorkspaceDraftScope { model.workspace.draftScope("reply." + record.id) }
    private var active: Bool { !["done", "failed"].contains(record.status) }
    /// Open for follow-ups; graph tasks keep their own reply rules (web: Dashboard taskOpen).
    private var liveStatusSession: String? {
        guard !supervisorOnly, ["pending", "running", "waiting_input"].contains(record.status),
              record.value["graph"]?.object == nil, !record.text("session_id").isEmpty else { return nil }
        return record.text("session_id")
    }
    /// The status bubble stands in for the reply the agent is still writing.
    private var showWorking: Bool {
        guard liveStatusSession != nil else { return false }
        return record.status == "running" || (liveLine?.live == true && liveLine?.text.isEmpty == false)
    }
    private var graphContext: GraphInboxContext? { GraphInboxContext(record.value["graph"]) }
    /// A blocked graph step's reply is a checked continuation: text only, sent now, at most 3999 characters.
    private var graphReply: Bool { graphContext?.canReply == true }
    private var pendingReply: CustomerRecord? {
        model.messages.first { $0.text("role") == "user" && $0.number("scheduled_at") > Date().timeIntervalSince1970 * 1000 && $0.text("sender_id") == model.profile?.id }
    }
    /// The newest agent message may ask for approval (`needs_input`); while the task waits
    /// for input and nothing newer was said, a form replaces the reply field (web: Dashboard approvalRequest).
    private var approvalRequest: (message: String, request: ApprovalRequest)? {
        guard record.status == "waiting_input" || graphContext?.canReply == true,
              let last = model.messages.last, last.text("role") == "agent",
              let request = ApprovalRequest.extract(from: last.text("body")) else { return nil }
        return (last.id, request)
    }
    private var permissionOptions: [String] {
        guard let request = model.messages.last(where: { $0.text("type") == "permission_request" && $0.text("interaction_status") == "pending" }),
              let data = request.text("json_payload").data(using: .utf8),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data) else { return [] }
        return json["options"]?.array?.compactMap(\.string) ?? []
    }
    var body: some View {
        ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if supervisorOnly { supervisorControls }
                        if !supervisorOnly, let graph = graphContext { CustomerGraphInbox(model: model, taskID: record.id, context: graph) }
                        if !record.text("session_id").isEmpty, active {
                            DisclosureGroup(record.flag("tui_blocked") ? "Live Terminal · agent is waiting for input" : "Live Terminal", isExpanded: $ui.terminalVisible) {
                                if ui.terminalVisible {
                                    CustomerRemoteTerminal(api: try? model.api(), sessionID: record.text("session_id")).frame(height: 360)
                                        .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
                                }
                            }
                        }
                        ForEach(shownMessages) { message in
                            messageView(message).transition(arrival)
                        }
                        if showWorking {
                            CustomerLiveStatusBubble(agentName: model.agentName(record.text("agent_id")), text: liveLine?.text ?? "").transition(arrival)
                        }
                        if shownMessages.isEmpty {
                            Text(supervisorOnly ? "No supervisor reports yet." : "No messages yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 40)
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(.horizontal, 20).padding(.vertical, 12).frame(maxWidth: 860).frame(maxWidth: .infinity)
                    .animation(reduceMotion ? nil : .easeOut(duration: Theme.motionBase), value: shownMessages.map(\.id))
                    .animation(reduceMotion ? nil : .easeOut(duration: Theme.motionBase), value: showWorking)
                }
                // Messages fade out under the header and the floating reply bar.
                .scrollEdgeEffectStyle(.soft, for: .vertical)
                // A conversation opens at its newest message, like Messages.
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.bottom, for: .sizeChanges)
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    // The offset counts from under the header, and the container
                    // excludes the header and reply bar, so this is the visible end.
                    geometry.contentOffset.y + geometry.contentInsets.top + geometry.containerSize.height >= geometry.contentSize.height - 48
                } action: { _, value in atLatest = value }
                .onChange(of: shownMessages.count) { if atLatest { scrollToLatest(reader) } }
                .onChange(of: showWorking) { if atLatest { scrollToLatest(reader) } }
                .safeAreaBar(edge: .top, spacing: 0) { header }
                .safeAreaBar(edge: .bottom, spacing: 0) { bottomBar(reader) }
        }
        .onChange(of: ui.replyFocus) { replyFocused = true }
        .task(id: liveStatusSession) { await followLiveStatus() }
    }
    private func followLiveStatus() async {
        liveLine = nil
        guard let session = liveStatusSession, let api = try? model.api() else { return }
        let status = api.liveStatus(sessionID: session)
        let follow = Task { for await line in status.$line.values { liveLine = line } }
        defer { follow.cancel() }
        await status.run()
    }
    /// DESIGN.md §10 fade-in: content arriving rises 8pt as it fades in.
    private var arrival: AnyTransition { reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8)) }
    private func scrollToLatest(_ reader: ScrollViewProxy) {
        withAnimation(reduceMotion ? nil : .smooth(duration: Theme.motionSlow)) { reader.scrollTo("bottom", anchor: .bottom) }
    }
    /// Shown while reading older messages: back to the newest one (⌘↓).
    @ViewBuilder private func jumpToLatest(_ reader: ScrollViewProxy) -> some View {
        if !atLatest, !shownMessages.isEmpty {
            Button { scrollToLatest(reader) } label: {
                Label("Jump to Latest", systemImage: "arrow.down").font(Theme.callout.weight(.medium))
                    .padding(.horizontal, 12).padding(.vertical, 6).contentShape(Capsule())
            }
            .buttonStyle(.plain).tsqGlass(interactive: true, radius: 20)
            .keyboardShortcut(.downArrow, modifiers: .command).help("Jump to the newest message (⌘↓)")
            .transition(.opacity.combined(with: .scale(scale: 0.9)))
            .accessibilityIdentifier("jump-to-latest")
        }
    }
    /// The controls layer: a permission prompt and the reply field float over the
    /// conversation as Liquid Glass, blending when they sit together.
    @ViewBuilder private func bottomBar(_ reader: ScrollViewProxy) -> some View {
        VStack(spacing: 8) {
            jumpToLatest(reader)
            controls
        }
        .tsqGlassContainer(spacing: 8).padding(10).frame(maxWidth: 860).frame(maxWidth: .infinity)
        .animation(reduceMotion ? nil : .smooth(duration: Theme.motionBase), value: atLatest)
        .animation(reduceMotion ? nil : .smooth(duration: Theme.motionBase), value: permissionOptions)
    }
    @ViewBuilder private var controls: some View {
        if let pendingReply {
            HStack {
                Label("Your reply is scheduled for " + Date(timeIntervalSince1970: pendingReply.number("scheduled_at") / 1000).formatted(date: .abbreviated, time: .shortened), systemImage: "clock")
                Spacer()
                Button("Edit…") { editMessage(pendingReply) }
                Button("Cancel Reply…") { deleteMessage(pendingReply) }
            }
            .padding(12).tsqGlass()
        } else if supervisorOnly {
            threadBar
        } else if record.acceptsReply {
            permissionBar
            if let approval = approvalRequest, freeTextFor != approval.message {
                ApprovalFormView(request: approval.request, maxReplyLength: graphReply ? 3999 : nil) { text in
                    try await sendApproval(text)
                } onFreeText: { freeTextFor = approval.message }
                .transition(.opacity)
            } else {
                composer
            }
        } else if graphContext == nil {
            closedBar
        }
    }
    /// The Supervisor section shows reports only; replies happen in the inbox thread
    /// (web: Supervisor "Open task thread").
    private var threadBar: some View {
        let waiting = record.status == "waiting_input" && record.acceptsReply
        return HStack(spacing: 10) {
            Label(waiting ? "This task is waiting for your reply." : "Showing supervisor reports only.", systemImage: waiting ? "arrowshape.turn.up.left" : "info.circle")
                .foregroundStyle(.secondary)
            Spacer()
            Button("Open Task Thread") { model.openTask(record.id) }
                .help("Show the full conversation in the inbox").accessibilityIdentifier("supervisor-open-thread")
        }
        .padding(12).tsqGlass()
    }
    /// Replaces the reply field once the task is closed. An unsent draft can still be copied out.
    private var closedBar: some View {
        HStack(spacing: 10) {
            Label(record.replyClosedNotice, systemImage: "lock").foregroundStyle(.secondary)
            Spacer()
            if let draft = model.drafts.load(replyDraft)?["body"]?.string, !draft.isEmpty {
                Button("Copy Draft") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(draft, forType: .string) }
                    .help("Copy your unsent reply")
            }
            if let forward = ui.actions(for: record).first(where: { $0.kind == .forward }) {
                Button(forward.title) { ui.perform(forward, on: record) }
            }
        }
        .padding(12).tsqGlass()
        .accessibilityElement(children: .contain).accessibilityIdentifier("reply-closed")
    }
    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(record.title).font(Theme.title).textSelection(.enabled)
            HStack(spacing: 8) {
                CustomerStatus(status: record.status)
                Label(model.agentName(record.text("agent_id")), icon: .bot).labelStyle(TSQLabelStyle(spacing: 4)).font(Theme.callout).foregroundStyle(.secondary)
                Spacer()
            }
            if record.number("scheduled_at") > Date().timeIntervalSince1970 * 1000 {
                Label("Scheduled: " + Date(timeIntervalSince1970: record.number("scheduled_at") / 1000).formatted(date: .abbreviated, time: .shortened), systemImage: "clock")
                    .font(Theme.callout).foregroundStyle(.secondary)
            }
            if record.status == "wrapping_up", !record.strings("close_steps").isEmpty {
                let current = Int(record.number("close_steps_active_idx"))
                ForEach(Array(record.strings("close_steps").enumerated()), id: \.offset) { index, step in
                    Label(step, systemImage: index < current ? "checkmark.circle.fill" : index == current ? "arrow.triangle.2.circlepath" : "circle").font(Theme.callout)
                }
            }
        }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 10).frame(maxWidth: .infinity, alignment: .leading)
    }
    private var supervisorControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { Task { await triggerSupervisor() } } label: { Label("Run Supervisor Locally", systemImage: "play") }.disabled(!active || model.busy)
            Text("Manual runs need a local daemon managing this task. Reports from any machine appear below.").font(Theme.caption).foregroundStyle(.secondary)
            DisclosureGroup("Advanced") {
                LabeledContent("Local hooks port") { TextField("Port", text: $supervisorPort).textFieldStyle(.roundedBorder).frame(width: 100).labelsHidden() }
            }.font(Theme.callout)
        }
    }
    @ViewBuilder private func messageView(_ message: CustomerRecord) -> some View {
        if message.text("role") == "supervisor" {
            SupervisorMessageCard(message: message, expanded: supervisorOnly) { attachments(message) }
                .contextMenu { messageActions(message) }
        } else { bubble(message) }
    }
    private func attachments(_ message: CustomerRecord) -> some View {
        ForEach(message.records("attachments")) { attachment in
            CustomerAttachment(api: try? model.api(), taskID: record.id, messageID: message.id, attachment: attachment)
        }
    }
    private func bubble(_ message: CustomerRecord) -> some View {
        let isUser = message.text("role") == "user"
        let name = isUser ? (message.text("sender_id") == model.profile?.id ? "You" : "User")
            : message.text("role") == "agent" ? model.agentName(record.text("agent_id")) : message.text("role").capitalized
        let task = record.id
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Icon(isUser ? .user : message.text("role") == "agent" ? .bot : .info, size: 14)
                    .foregroundStyle(isUser ? Theme.tint : .secondary)
                    .frame(width: 26, height: 26).background(isUser ? Theme.tint.opacity(0.12) : Theme.muted, in: Circle())
                Text(name.isEmpty ? "Agent" : name).font(Theme.body.weight(.semibold))
                if !message.text("type").isEmpty, !["message", "final"].contains(message.text("type")) {
                    Badge(StatusPresentation(message.text("type")).label, variant: .outline)
                }
                if message.number("scheduled_at") > Date().timeIntervalSince1970 * 1000 {
                    Badge("Scheduled · " + Date(timeIntervalSince1970: message.number("scheduled_at") / 1000).formatted(date: .abbreviated, time: .shortened), variant: .warning)
                }
                Spacer()
                // Copy and rating appear on hover, as in Mail; a rating once given stays.
                HStack(spacing: 8) {
                    Button { copyText(message.text("body")) } label: { Image(systemName: "doc.on.doc") }.help("Copy message").accessibilityLabel("Copy message")
                    if message.text("role") == "agent" {
                        gradeIcon("hand.thumbsup", label: "Mark helpful", record: message, grade: 1) { .gradeMessage(task: task, message: message.id, $0) }
                        gradeIcon("hand.thumbsdown", label: "Mark unhelpful", record: message, grade: 0) { .gradeMessage(task: task, message: message.id, $0) }
                    }
                }
                .opacity(hoveredMessage == message.id || message.value["grade"]?.number != nil ? 1 : 0)
                .animation(.easeOut(duration: Theme.motionFast), value: hoveredMessage == message.id)
                Text(message.date.formatted(date: .abbreviated, time: .shortened)).font(Theme.caption).foregroundStyle(.secondary)
            }.buttonStyle(.borderless)
            if message.text("type") == "thinking" || message.text("type") == "tool_use" {
                DisclosureGroup("Details") { CustomerMarkdown(text: message.text("body")) }.font(Theme.callout)
            } else { messageBody(message) }
            if message.text("interaction_status") == "resolved" {
                Label("Response: " + message.text("interaction_response"), systemImage: "checkmark.circle").font(Theme.callout).foregroundStyle(Theme.green)
            }
            attachments(message)
        }
        .padding(14)
        // Content stays on plain surfaces under the glass layer: a soft fill and
        // no outline, your own messages tinted with the accent.
        .background(isUser ? AnyShapeStyle(Theme.tint.opacity(0.1)) : AnyShapeStyle(.fill.quaternary), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .onHover { inside in
            if inside { hoveredMessage = message.id } else if hoveredMessage == message.id { hoveredMessage = nil }
        }
        .contextMenu { messageActions(message) }
        .accessibilityElement(children: .contain)
    }
    /// A wholly JSON/YAML agent reply reads as a headline and rows, with its raw text one click away.
    @ViewBuilder private func messageBody(_ message: CustomerRecord) -> some View {
        let body = message.text("body")
        let formatted = message.text("role") == "agent" ? StructuredBody.format(body) : nil
        if let formatted, !rawMessages.contains(message.id) { StructuredBodyView(formatted) } else { CustomerMarkdown(text: body) }
        if formatted != nil {
            Button(rawMessages.contains(message.id) ? "Show Formatted" : "Show Raw") { toggleRaw(message.id) }
                .buttonStyle(.link).font(Theme.caption).accessibilityIdentifier("toggle-raw-" + message.id)
        }
    }
    private func toggleRaw(_ id: String) {
        if rawMessages.contains(id) { rawMessages.remove(id) } else { rawMessages.insert(id) }
    }
    /// Selecting the current grade again clears it.
    private func gradeIcon(_ symbol: String, label: String, record: CustomerRecord, grade: Double, operation: @escaping (Double?) -> WorkspaceOperation) -> some View {
        let selected = record.value["grade"]?.number == grade
        return Button { Task { await model.run(operation(selected ? nil : grade)) } } label: {
            Image(systemName: selected ? symbol + ".fill" : symbol).foregroundStyle(selected ? (grade == 1 ? Theme.green : Theme.red) : .secondary)
        }
        .help(label).accessibilityLabel(label).accessibilityAddTraits(selected ? .isSelected : []).disabled(model.busy)
    }
    @ViewBuilder private func messageActions(_ message: CustomerRecord) -> some View {
        Button("Copy Message") { copyText(message.text("body")) }
        if message.text("role") == "agent", StructuredBody.format(message.text("body")) != nil {
            Button(rawMessages.contains(message.id) ? "Show Formatted" : "Show Raw") { toggleRaw(message.id) }
        }
        if !message.text("transcript_key").isEmpty {
            Button("View Transcript") {
                let path = ["tasks", record.id, "messages", message.id, "transcript"]
                Task {
                    do {
                        let data = try await model.api().data(path)
                        ui.presentedText = CustomerText(title: "Transcript", text: String(decoding: data, as: UTF8.self))
                    } catch { model.error = error.localizedDescription }
                }
            }
        }
        if message.text("role") == "user", message.text("sender_id") == model.profile?.id,
           message.number("scheduled_at") > Date().timeIntervalSince1970 * 1000 {
            Button("Edit Scheduled Reply…") { editMessage(message) }
            Button("Delete Scheduled Reply…", role: .destructive) { deleteMessage(message) }
        }
    }
    private func editMessage(_ message: CustomerRecord) {
        let task = record.id
        ui.editor = CustomerEditorRequest(title: "Edit Scheduled Reply", fields: [.init("body", "Message", .multiline, required: true, initial: .string(message.text("body"))), .init("scheduled_at", "Schedule reply", .date, initial: message.value["scheduled_at"] ?? .null)]) { body, _ in
            guard await model.perform(.editMessage(task: task, message: message.id, values: body)) != nil else { return false }
            await model.refresh(); return true
        }
    }
    private func deleteMessage(_ message: CustomerRecord) {
        let operation = WorkspaceOperation.deleteMessage(task: record.id, message: message.id)
        ui.confirmation = CustomerConfirmation(title: "Cancel scheduled reply?", message: "This message will not be sent.", action: "Delete Reply") { await model.run(operation) }
    }
    /// Shown above the reply field so a pending request cannot scroll out of view.
    @ViewBuilder private var permissionBar: some View {
        if !permissionOptions.isEmpty {
            HStack(spacing: 8) {
                Label("Permission requested", systemImage: "exclamationmark.shield").font(Theme.body.weight(.semibold)).foregroundStyle(Theme.amber)
                Spacer()
                ForEach(permissionOptions, id: \.self) { option in Button(option) { Task { await send(option) } }.disabled(model.busy || sending) }
            }
            .padding(10).tsqGlass(tint: Theme.amber.opacity(0.3), radius: 14)
            .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            .accessibilityIdentifier("permission-bar")
        }
    }
    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextEditor(text: $reply).font(Theme.body).scrollContentBackground(.hidden).scrollIndicators(.never).focused($replyFocused)
                .onAppear { reply = model.drafts.load(replyDraft)?["body"]?.string ?? reply }
                .onChange(of: reply) { _, text in
                    if graphReply, text.count > 3999 { reply = String(text.prefix(3999)); return }
                    if text.isEmpty { model.drafts.remove(replyDraft) } else { model.drafts.save(["body": .string(text)], scope: replyDraft) } }
                .frame(minHeight: 44, maxHeight: 140).fixedSize(horizontal: false, vertical: true)
                .overlay(alignment: .topLeading) {
                    if reply.isEmpty { Text("Reply…").font(Theme.body).foregroundStyle(.secondary).padding(.leading, 5).allowsHitTesting(false) }
                }
                .accessibilityLabel("Reply").accessibilityIdentifier("field-body")
            if !files.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(files) { file in
                            HStack(spacing: 4) {
                                Image(systemName: "paperclip"); Text(file.name).lineLimit(1)
                                Button { files.removeAll { $0.id == file.id } } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.borderless).accessibilityLabel("Remove " + file.name)
                            }.font(Theme.caption).padding(.horizontal, 8).padding(.vertical, 3).background(Theme.muted, in: Capsule())
                        }
                    }
                }
                .transition(.opacity)
            }
            if scheduled, !graphReply { DatePicker("Send at", selection: $scheduledDate, in: Date()...).transition(.opacity) }
            HStack(spacing: 10) {
                if !graphReply {
                    Button { do { files += try CustomerFiles.chooseImages() } catch { model.error = error.localizedDescription } } label: { Label("Attach Images…", systemImage: "paperclip").frame(minWidth: 30, minHeight: 30).contentShape(Rectangle()) }
                        .buttonStyle(.borderless).help("Attach images, or drop them here")
                    Toggle(isOn: $scheduled) { Label("Send Later", systemImage: "clock").frame(minWidth: 30, minHeight: 30).contentShape(Rectangle()) }.toggleStyle(.button).buttonStyle(.borderless).help("Schedule this reply")
                } else {
                    Text("\(3999 - reply.count) characters left").font(Theme.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { Task { await send(reply) } } label: {
                    HStack(spacing: 6) { if sending { ProgressView().controlSize(.mini) }; Text(scheduled ? "Schedule" : "Send") }
                }
                .buttonStyle(.glassProminent).controlSize(.large)
                .keyboardShortcut(.return, modifiers: .command).help(scheduled ? "Schedule (⌘↩)" : "Send (⌘↩)")
                .disabled(sending || model.busy || (reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && files.isEmpty))
                .accessibilityIdentifier("editor-submit")
            }.labelStyle(.iconOnly)
        }
        .padding(12)
        .animation(reduceMotion ? nil : .smooth(duration: Theme.motionBase), value: scheduled)
        .animation(reduceMotion ? nil : .smooth(duration: Theme.motionBase), value: files.count)
        .tsqGlass(tint: dropTargeted ? Theme.tint.opacity(0.35) : nil, radius: 18)
        .animation(.easeOut(duration: Theme.motionFast), value: dropTargeted)
        .dropDestination(for: URL.self) { urls, _ in
            guard !graphReply else { return false }
            do { files += try urls.map(CustomerFiles.upload); return true }
            catch { model.error = error.localizedDescription; return false }
        } isTargeted: { dropTargeted = $0 }
    }
    private func send(_ text: String) async {
        guard !sending else { return }; sending = true; defer { sending = false }
        var body: [String: JSONValue] = ["body": .string(text)]
        if scheduled, !graphReply {
            guard scheduledDate > Date() else { model.error = "Choose a future send time."; return }
            body["scheduled_at"] = .number(scheduledDate.timeIntervalSince1970 * 1000)
        }
        if await model.perform(.reply(task: record.id, values: body, files: graphReply ? [] : files)) != nil {
            reply = ""; files = []; scheduled = false; await model.refresh()
        }
    }
    /// Sends the approval form's YAML answers as a plain reply; errors stay on the form.
    private func sendApproval(_ text: String) async throws {
        guard !sending else { return }; sending = true; defer { sending = false }
        guard await model.perform(.reply(task: record.id, values: ["body": .string(text)], files: [])) != nil else {
            throw CocoaError(.userCancelled, userInfo: [NSLocalizedDescriptionKey: model.error ?? "Could not send your answers."])
        }
        await model.refresh()
    }
    private func triggerSupervisor() async {
        guard let port = Int(supervisorPort), (1024...65535).contains(port) else { model.error = "Enter a valid local hooks port."; return }
        do {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/hooks/trigger-supervisor")!)
            request.setValue("Bearer " + (try LocalHookAuth.read(port: port)), forHTTPHeaderField: "Authorization")
            request.httpMethod = "POST"; request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(JSONValue.object(["task_id": .string(record.id)]))
            let response = try await NativeHTTPTransport().send(request)
            try response.requireSuccess(); await model.refresh()
        } catch { model.error = "Could not trigger the local supervisor: " + error.localizedDescription }
    }
}

/// Who is working and on what, in place of the reply the agent is still writing
/// (web: LiveStatusBubble).
struct CustomerLiveStatusBubble: View {
    let agentName: String
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: 8) {
            Icon(.bot, size: 14).foregroundStyle(.secondary)
                .frame(width: 26, height: 26).background(Theme.muted, in: Circle())
            Text(agentName.isEmpty ? "Agent" : agentName).font(Theme.body.weight(.semibold))
            ProgressView().controlSize(.small)
            Text(text.isEmpty ? "Working…" : text).font(Theme.callout).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.tail).help(text)
                .contentTransition(.opacity)
                .animation(reduceMotion ? nil : .easeOut(duration: Theme.motionFast), value: text)
            Spacer(minLength: 0)
        }
        .padding(14)
        .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(agentName.isEmpty ? "Agent" : agentName) is working: \(text.isEmpty ? "Working" : text)")
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("live-status")
    }
}

struct CustomerAttachment: View {
    let api: CustomerAPI?
    let taskID: String, messageID: String
    let attachment: CustomerRecord
    @State private var image: NSImage?
    @State private var error: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 280).clipShape(RoundedRectangle(cornerRadius: Theme.controlRadius))
                    .accessibilityLabel(attachment.text("filename"))
            }
            Button { Task { await save() } } label: { Label(attachment.text("filename"), systemImage: "arrow.down.circle") }.help("Save attachment…")
            if let error { Text(error).font(Theme.caption).foregroundStyle(Theme.destructive) }
        }.task(id: attachment.id) {
            guard attachment.text("mime_type").hasPrefix("image/"), attachment.number("size") <= 20 * 1024 * 1024, let api else { return }
            do { image = NSImage(data: try await api.data(path)) } catch { self.error = error.localizedDescription }
        }
    }
    private var path: [String] { ["tasks", taskID, "messages", messageID, "attachments", attachment.id] }
    private func save() async {
        guard let api else { return }
        do { try CustomerFiles.save(try await api.data(path), name: attachment.text("filename")) }
        catch { self.error = error.localizedDescription }
    }
}
