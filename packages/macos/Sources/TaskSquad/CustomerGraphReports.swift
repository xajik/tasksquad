import SwiftUI
import TaskSquadPortal
import TaskSquadDesign
import TaskSquadPortalUI

/// Enable toggle, cadence and reporting agent (`ReportFields` in `portal/src/components/GraphReports.tsx`).
/// Shared by "New graph" and "Graph settings".
struct GraphReportForm: View {
    @Binding var settings: GraphReportSettings
    let agents: [CustomerRecord]
    let grader: String
    @State private var unit: Double

    private static let units: [(title: String, ms: Double)] = [("minutes", 60_000), ("hours", 3_600_000), ("days", 86_400_000)]

    init(settings: Binding<GraphReportSettings>, agents: [CustomerRecord], grader: String) {
        _settings = settings; self.agents = agents; self.grader = grader
        let ms = settings.wrappedValue.intervalMs
        _unit = State(initialValue: ms.truncatingRemainder(dividingBy: 86_400_000) == 0 ? 86_400_000
                      : ms.truncatingRemainder(dividingBy: 3_600_000) == 0 ? 3_600_000 : 60_000)
    }

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { settings.enabled }, set: { on in
                settings.enabled = on
                if settings.agentID == nil, !grader.isEmpty { settings.agentID = grader }
            })) { GraphFieldLabel(title: "Write progress reports", key: "reports_enabled") }
            if settings.enabled {
                LabeledContent {
                    HStack(spacing: 6) {
                        TextField("Cadence", value: Binding(get: { settings.intervalMs / unit }, set: { settings.intervalMs = ($0 * unit).rounded() }), format: .number)
                            .labelsHidden().multilineTextAlignment(.trailing).frame(width: 70)
                            .accessibilityLabel("Report cadence amount")
                        Picker("Unit", selection: Binding(get: { unit }, set: { next in
                            settings.intervalMs = (settings.intervalMs / unit * next).rounded(); unit = next
                        })) {
                            ForEach(Self.units, id: \.ms) { Text($0.title).tag($0.ms) }
                        }.labelsHidden().fixedSize().accessibilityLabel("Report cadence unit")
                    }
                } label: { GraphFieldLabel(title: "Cadence", key: "reports_interval") }
                Picker(selection: Binding(get: { settings.agentID ?? grader }, set: { settings.agentID = $0.isEmpty ? nil : $0 })) {
                    Text("Select agent").tag("")
                    ForEach(agents) { Text($0.title).tag($0.id) }
                } label: { GraphFieldLabel(title: "Reporting agent", key: "reports_agent") }
            }
        } header: { Text("Reports") } footer: {
            if settings.enabled, let error = GraphReportSettings.cadenceError(settings.intervalMs) {
                Text(error).foregroundStyle(Theme.destructive)
            }
        }
    }
}

/// The Reports tab: schedule status and every report, newest first (`GraphReports` on the web).
struct GraphReportsPanel: View {
    @ObservedObject var model: CustomerWorkspaceModel
    @ObservedObject var graphs: GraphStore
    let graph: GraphSnapshot
    @State private var reports: [GraphReport] = []
    @State private var hasMore = false
    @State private var loading = false
    @State private var error: String?
    @State private var open: String?

    private var settings: GraphReportSettings { graph.reportSettings }

    var body: some View {
        GraphPanel("Reports", description: "Progress reports from the reporting agent, newest first. Each compares the graph with the previous report.") {
            VStack(alignment: .leading, spacing: 12) {
                schedule
                if let error { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(Theme.destructive) }
                ForEach(reports) { report in
                    ReportCard(report: report, graph: graph, agentName: model.agentName, open: open == report.id) {
                        open = open == report.id ? nil : report.id
                    }
                }
                if reports.isEmpty && !loading && error == nil {
                    Text("No reports yet.").foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 12)
                }
                if hasMore {
                    Button(loading ? "Loading…" : "Load Older Reports") { Task { await load(before: reports.last?.createdAt) } }
                        .disabled(loading)
                }
            }
        }
        // Refetch the first page whenever a new report lands; the snapshot carries only its timestamp.
        .task(id: "\(graph.id)-\(graph.latestReportAt ?? 0)") { await load() }
    }

    private var schedule: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                if settings.enabled {
                    Text("Reports \(GraphKit.cadence(settings.intervalMs)) by \(settings.agentID.map(model.agentName) ?? "the grading agent")").fontWeight(.medium)
                    Text([settings.lastRunAt.map { "Last check \(GraphKit.stamp($0))" }, GraphKit.reportOutcome(settings.lastOutcome),
                          graph.status == "running" ? settings.nextAt.map { "Next \(GraphKit.stamp($0))" } : "Paused until the graph runs"]
                        .compactMap { $0 }.joined(separator: " · "))
                        .font(Theme.caption).foregroundStyle(.secondary)
                } else {
                    Text(model.isMaintainer ? "Reports are off. Turn them on in Graph settings." : "Reports are off. An owner or maintainer can turn them on.")
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            if model.isMaintainer && settings.enabled && graph.status == "running" {
                Button("Generate Now") { Task { await graphs.command(.generateGraphReport(project: graphs.project, graph: graph.id)) } }
                    .disabled(graphs.busy || ["queued", "manual_pending"].contains(settings.lastOutcome ?? ""))
                    .help("Write a report now, even if nothing changed.")
                    .accessibilityIdentifier("graph-report-now")
            }
        }
        .font(Theme.callout).padding(10)
        .background(Theme.muted.opacity(0.5), in: RoundedRectangle(cornerRadius: Theme.radius))
    }

    private func load(before: Double? = nil) async {
        loading = true; error = nil
        defer { loading = false }
        do {
            let page = try await graphs.reports(before: before)
            reports = before == nil ? page.reports : reports + page.reports
            hasMore = page.hasMore
            if before == nil, open == nil { open = page.reports.first?.id }
        } catch is CancellationError {
        } catch let error as URLError where error.code == .cancelled {
        } catch {
            self.error = GraphKit.errorText(error)
        }
    }
}

private struct ReportStatusBadge: View {
    let status: String
    var body: some View {
        let color: Color = switch status {
        case "on_track": Theme.green
        case "at_risk": Theme.amber
        case "off_track": Theme.destructive
        case "achieved": Theme.tint
        default: .secondary
        }
        Text(GraphKit.reportStatus(status)).font(Theme.caption.weight(.medium))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .foregroundStyle(color).background(color.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
    }
}

private struct ReportCard: View {
    let report: GraphReport
    let graph: GraphSnapshot
    let agentName: (String) -> String
    let open: Bool
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").foregroundStyle(.secondary).frame(width: 12)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) { Text(report.title).fontWeight(.medium); ReportStatusBadge(status: report.overall) }
                        Text(meta).font(Theme.caption).foregroundStyle(.secondary)
                        Text(report.summary).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }.padding(12).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityAddTraits(open ? .isSelected : []).accessibilityIdentifier("graph-report-\(report.id)")
            if open {
                Divider()
                VStack(alignment: .leading, spacing: 14) {
                    if !report.goals.isEmpty {
                        section("Goals") {
                            ForEach(report.goals) { goal in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 8) {
                                        Text(graph.nodes.first { $0.id == goal.goalID }?.title ?? goal.goalID).lineLimit(1)
                                        Spacer(minLength: 0)
                                        ReportStatusBadge(status: goal.status)
                                        Text("\(Int((goal.progress * 100).rounded()))%").monospacedDigit().foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
                                    }
                                    ProgressView(value: min(max(goal.progress, 0), 1)).accessibilityLabel("Progress")
                                    if let note = goal.note, !note.isEmpty { Text(note).font(Theme.caption).foregroundStyle(.secondary) }
                                }
                            }
                        }
                    }
                    list("Changes since last report", report.changes)
                    list("Risks", report.risks)
                    list("Next steps", report.nextSteps)
                    if !report.body.isEmpty { CustomerMarkdown(text: report.body) }
                }.font(Theme.callout).padding(12)
            }
        }
        .overlay(RoundedRectangle(cornerRadius: Theme.radius).stroke(Theme.border))
    }

    private var meta: String {
        [GraphKit.stamp(report.createdAt),
         report.periodStart.map { "covers since \(GraphKit.stamp($0))" } ?? "first report",
         report.agentID.map(agentName)].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased()).font(Theme.caption.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
    }

    @ViewBuilder private func list(_ title: String, _ items: [String]) -> some View {
        if !items.isEmpty {
            section(title) { ForEach(Array(items.enumerated()), id: \.offset) { Text("• \($0.element)").fixedSize(horizontal: false, vertical: true) } }
        }
    }
}
