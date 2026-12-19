import AppKit
import SwiftUI
import TaskSquadPortal
import TaskSquadDesign

/// The action graph (`portal/src/components/GraphCanvas.tsx`): guidance and execution
/// share one canvas. Edges are drawn; cards are views, so they are clickable,
/// draggable and reachable by VoiceOver. Positions come from the ported web layout,
/// and manual placement persists under the web's key, `graph-layout:<id>`.
struct CustomerGraphCanvas: View {
    let graph: GraphSnapshot
    let observations: Set<String>
    let projection: GraphProjection?
    let attention: [String: [GraphAttention]]
    @Binding var selection: String?
    let search: String
    let matchedIDs: Set<String>?
    let openTask: (String) -> Void

    @State private var zoom: Double = 1
    /// Pan, in layout units (the web's svg offset).
    @State private var offset = GraphPoint(x: 0, y: 0)
    @State private var manual: [String: GraphPoint] = [:]
    @State private var live: (id: String, at: GraphPoint)?
    @State private var panStart: GraphPoint?
    @State private var pinchStart: Double?
    @State private var pointer: CGPoint?
    @State private var cache = LayoutCache()

    static let nodeSize = CGSize(width: GraphLayout.nodeWidth, height: GraphLayout.nodeHeight)
    private static let info = Color.blue
    private static let violet = Color.purple

    var body: some View {
        let links = graph.canvasLinks
        let layout = cache.layout(graph.canvasTopology, manual: manual)
        let selectedExecution = graph.nodes.first { $0.id == selection && !$0.isGuidance }
        let paths = graph.projectionPaths(from: selectedExecution?.id, projection: projection, layout: layout)
        let backedUp = graph.backedUpPath(from: selectedExecution?.id, links: links)
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            Text("Scores read expected → observed. Action edges show quality. Blue lines show goal impact. A dash means no score is available.")
                .font(Theme.caption).foregroundStyle(.secondary).padding(.horizontal, 12).padding(.vertical, 6)
            Divider()
            if let selectedExecution {
                projectionStatus(selectedExecution, paths: paths)
                Divider()
            }
            GeometryReader { geo in
                let t = CanvasTransform(size: geo.size, bounds: layout.bounds, zoom: zoom, offset: offset)
                ZStack(alignment: .topLeading) {
                    Color.clear.contentShape(Rectangle())
                        .gesture(panGesture(t))
                        .simultaneousGesture(SpatialTapGesture(coordinateSpace: .named(Self.space)).onEnded { tap(at: $0.location, t: t, layout: layout, links: links) })
                    Canvas { context, _ in
                        drawLinks(context, t: t, layout: layout, links: links, backedUp: backedUp)
                        drawProjections(context, t: t, paths: paths)
                    }
                    .allowsHitTesting(false)
                    ForEach(graph.nodes) { node in
                        if let box = layout.positions[node.id] {
                            let at = live?.id == node.id ? live!.at : GraphPoint(x: box.x, y: box.y)
                            let screen = t.screen(at)
                            card(node, projected: paths.contains { $0.goal.id == node.id })
                                .frame(width: Self.nodeSize.width, height: Self.nodeSize.height)
                                .scaleEffect(t.scale, anchor: .topLeading)
                                .offset(x: screen.x, y: screen.y)
                                .onTapGesture { selection = node.id }
                                .gesture(nodeDrag(node.id, from: GraphPoint(x: box.x, y: box.y), t: t, layout: layout))
                        }
                    }
                }
                .coordinateSpace(name: Self.space)
                .clipped()
                .onContinuousHover(coordinateSpace: .named(Self.space)) { phase in
                    if case .active(let location) = phase { pointer = location } else { pointer = nil }
                }
                .background(ScrollWheelReader { event in wheel(event, t: t) })
                .gesture(MagnifyGesture().onChanged { value in
                    let base = pinchStart ?? zoom
                    pinchStart = base
                    zoom(to: base * value.magnification, about: pointer.map { t.layout($0) }, t: t)
                }.onEnded { _ in pinchStart = nil })
            }
            .frame(minHeight: 320)
            .background(Theme.muted.opacity(0.25))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Action graph: guidance, execution states and actions")
        }
        .onAppear { manual = Self.loadManual(graph.id) }
        .onChange(of: graph.id) { _, id in manual = Self.loadManual(id); fit() }
    }

    // MARK: Chrome

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Label("Action graph", systemImage: "point.3.connected.trianglepath.dotted").font(Theme.callout.weight(.semibold))
                Text("Dashed violet cards show proposed states. Solid cards show observations. Select an action arrow to inspect its plan.")
                    .font(Theme.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            HStack(spacing: 2) {
                Button("−") { zoom = max(0.4, zoom - 0.2) }.accessibilityLabel("Zoom out")
                Button("Fit") { fit() }
                Button("Regroup") { saveManual([:]); fit() }.accessibilityLabel("Regroup graph")
                    .help("Discard manual placement and lay the graph out again")
                Button("+") { zoom = min(6, zoom + 0.2) }.accessibilityLabel("Zoom in")
            }.buttonStyle(.borderless).controlSize(.small)
        }.padding(.horizontal, 12).padding(.vertical, 8)
    }

    private func projectionStatus(_ node: GraphNode, paths: [GraphProjectionPath]) -> some View {
        let label = projection?.evaluated == true
            ? projection?.score.map { "Goal alignment " + String(format: "%.2f", $0) } ?? "Alignment unknown"
            : "Not evaluated"
        return FlowRow(spacing: 10) {
            Text("\(node.title) → \(paths.isEmpty ? "Goal" : paths.map(\.goal.title).joined(separator: ", "))").foregroundStyle(Self.info).fontWeight(.medium)
            Text(label)
            if projection?.evaluated == true { Text("Latest accepted projection · goal verification is separate").foregroundStyle(.secondary) }
        }
        .font(Theme.caption).padding(.horizontal, 12).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.info.opacity(0.05))
        .accessibilityElement(children: .combine).accessibilityLabel("Goal projection")
    }

    // MARK: Cards

    private func role(_ node: GraphNode) -> String { graph.nodeRole(node, observed: observations) }

    @ViewBuilder private func card(_ node: GraphNode, projected: Bool) -> some View {
        let role = role(node)
        let proposed = role == "Proposed state"
        let guidance = node.isGuidance
        let needs = attention[node.id]?.first
        let selected = selection == node.id
        let label = guidance
            ? (node.kind == "goal" ? "Goal · guidance · " + GraphKit.goalVerificationLabel(graph.goalVerification) : "Milestone · guidance")
            : proposed ? "Proposed state · plan target" : role + " · execution"
        let stroke: Color = needs != nil ? Theme.amber : selected ? Theme.tint : projected ? Self.info : proposed ? Self.violet : guidance ? .secondary : Theme.border
        let fill: Color = needs != nil ? Theme.amber.opacity(0.1) : proposed ? Self.violet.opacity(0.1) : guidance ? Theme.secondary.opacity(0.4) : Theme.background
        let matched = matchedIDs.map { $0.contains(node.id) }
            ?? (search.isEmpty || "\(node.title) \(node.description) \(node.body)".localizedCaseInsensitiveContains(search))
        let shape = RoundedRectangle(cornerRadius: 8)
        VStack(alignment: .leading, spacing: 6) {
            Text(label + (node.state == "deactivated" ? " · inactive" : "")).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
            Text(node.title).font(.system(size: 14, weight: .medium)).lineLimit(1).truncationMode(.tail)
            if let needs {
                Button { if let task = needs.taskID { openTask(task) } } label: {
                    Text(needs.label + " →").font(.system(size: 12, weight: .medium)).underline().foregroundStyle(Theme.amber)
                }.buttonStyle(.plain).accessibilityLabel("\(needs.label): \(node.title)")
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .frame(width: Self.nodeSize.width, height: Self.nodeSize.height, alignment: .topLeading)
        .background(fill, in: shape)
        .overlay(shape.strokeBorder(stroke, style: StrokeStyle(lineWidth: selected ? 2 : 1, dash: proposed ? [4, 3] : guidance ? [6, 4] : [])))
        .opacity(matched ? (node.state == "deactivated" ? 0.5 : 1) : 0.25)
        .contentShape(shape)
        .help(node.title)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(node.title): \(label)\(guidance ? "" : ", " + node.state)\(needs.map { ", " + $0.label } ?? "")")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { selection = node.id }
    }

    // MARK: Drawing

    private func path(_ points: [GraphPoint], _ t: CanvasTransform) -> Path {
        Path { p in
            for (i, point) in points.enumerated() { let s = t.screen(point); if i == 0 { p.move(to: s) } else { p.addLine(to: s) } }
        }
    }

    private func arrow(_ context: GraphicsContext, _ points: [GraphPoint], _ t: CanvasTransform, color: Color, size: Double) {
        guard points.count > 1 else { return }
        let tip = t.screen(points[points.count - 1]), from = t.screen(points[points.count - 2])
        let angle = atan2(tip.y - from.y, tip.x - from.x), length = size * max(0.6, t.scale)
        var head = Path()
        head.move(to: tip)
        head.addLine(to: CGPoint(x: tip.x - length * cos(angle - 0.45), y: tip.y - length * sin(angle - 0.45)))
        head.addLine(to: CGPoint(x: tip.x - length * cos(angle + 0.45), y: tip.y - length * sin(angle + 0.45)))
        head.closeSubpath()
        context.fill(head, with: .color(color))
    }

    private func drawLinks(_ context: GraphicsContext, t: CanvasTransform, layout: GraphLayout, links: [GraphCanvasLink], backedUp: [String]) {
        for link in links {
            guard let geometry = layout.edges[link.id] else { continue }
            let up = backedUp.contains(link.id), chosen = selection == link.inspectID
            let color: Color = up ? Theme.green : chosen ? Theme.tint : link.lineage ? Theme.border : .secondary
            let width = (chosen || up ? 2.5 : 1.5) * t.scale
            let dash: [CGFloat] = link.lineage ? [5 * t.scale, 4 * t.scale] : []
            context.stroke(path(geometry.points, t), with: .color(color), style: StrokeStyle(lineWidth: width, lineJoin: .round, dash: dash))
            if link.guidance || !link.lineage { arrow(context, geometry.points, t, color: color, size: 8) }
            guard !link.lineage, let edge = graph.edges.first(where: { $0.id == link.id }),
                  let box = geometry.label ?? GraphLayout.fallbackLabel(geometry.points) else { continue }
            let text = (up ? "↩ " : "") + score(edge.expectedScore) + " → " + score(graph.latestLocalScore(edge: link.id))
            label(context, box, text: text, t: t, color: up ? Theme.green : .secondary, stroke: up ? Theme.green : Theme.border, bold: up)
        }
    }

    private func drawProjections(_ context: GraphicsContext, t: CanvasTransform, paths: [GraphProjectionPath]) {
        for item in paths {
            context.stroke(path(item.points, t), with: .color(Self.info),
                           style: StrokeStyle(lineWidth: 2.5 * t.scale, lineJoin: .round, dash: [9, 4, 2, 4].map { CGFloat($0 * t.scale) }))
            arrow(context, item.points, t, color: Self.info, size: 9)
            if let box = item.label {
                label(context, box, text: score(item.expected) + " → " + score(item.observed), t: t, color: Self.info, stroke: Self.info, bold: true)
            }
        }
    }

    private func label(_ context: GraphicsContext, _ box: GraphBox, text: String, t: CanvasTransform, color: Color, stroke: Color, bold: Bool) {
        let origin = t.screen(GraphPoint(x: box.x, y: box.y))
        let rect = CGRect(x: origin.x, y: origin.y, width: box.width * t.scale, height: box.height * t.scale)
        let shape = Path(roundedRect: rect, cornerRadius: 5 * t.scale)
        context.fill(shape, with: .color(Theme.background))
        context.stroke(shape, with: .color(stroke), lineWidth: max(0.5, t.scale))
        context.draw(Text(text).font(.system(size: 11 * t.scale, weight: bold ? .medium : .regular)).foregroundStyle(color),
                     at: CGPoint(x: rect.midX, y: rect.midY))
    }

    private func score(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "—" }

    // MARK: Interaction

    private func fit() { zoom = 1; offset = GraphPoint(x: 0, y: 0) }

    private func zoom(to next: Double, about point: GraphPoint?, t: CanvasTransform) {
        let next = min(6, max(0.3, next))
        // Keep the layout point under the pointer still while zooming.
        if let point {
            let q = GraphPoint(x: offset.x + zoom * point.x, y: offset.y + zoom * point.y)
            offset = GraphPoint(x: q.x - (q.x - offset.x) / zoom * next, y: q.y - (q.y - offset.y) / zoom * next)
        }
        zoom = next
    }

    /// Excalidraw-style: the wheel pans, ⌘ or Control with the wheel zooms towards the pointer.
    private func wheel(_ event: NSEvent, t: CanvasTransform) -> Bool {
        guard pointer != nil else { return false }
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.control) {
            zoom(to: zoom * exp(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.01 : 0.1)), about: pointer.map { t.layout($0) }, t: t)
        } else {
            offset = GraphPoint(x: offset.x + event.scrollingDeltaX / t.fit, y: offset.y + event.scrollingDeltaY / t.fit)
        }
        return true
    }

    private func panGesture(_ t: CanvasTransform) -> some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .named(Self.space))
            .onChanged { value in
                let start = panStart ?? offset
                panStart = start
                offset = GraphPoint(x: start.x + value.translation.width / t.fit, y: start.y + value.translation.height / t.fit)
            }
            .onEnded { _ in panStart = nil }
    }

    private func nodeDrag(_ id: String, from origin: GraphPoint, t: CanvasTransform, layout: GraphLayout) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.space))
            .onChanged { value in
                live = (id, GraphPoint(x: origin.x + value.translation.width / t.scale, y: origin.y + value.translation.height / t.scale))
            }
            .onEnded { _ in
                if let live, live.id == id {
                    // Dropping resolves collisions; routing then re-runs around the new placement.
                    var next = manual
                    next[id] = layout.resolveCollisions(moving: id, to: live.at)
                    saveManual(next)
                }
                live = nil
            }
    }

    /// A click on the background selects the edge or edge label under it, if any.
    private func tap(at location: CGPoint, t: CanvasTransform, layout: GraphLayout, links: [GraphCanvasLink]) {
        let p = t.layout(location), tolerance = 7 / t.scale
        for link in links.reversed() {
            guard let geometry = layout.edges[link.id] else { continue }
            if !link.lineage, let box = geometry.label ?? GraphLayout.fallbackLabel(geometry.points),
               CGRect(x: box.x, y: box.y, width: box.width, height: box.height).contains(CGPoint(x: p.x, y: p.y)) {
                selection = link.inspectID; return
            }
            for (a, b) in zip(geometry.points, geometry.points.dropFirst()) where Self.distance(p, a, b) <= tolerance {
                selection = link.inspectID; return
            }
        }
    }

    static func distance(_ p: GraphPoint, _ a: GraphPoint, _ b: GraphPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y, length = dx * dx + dy * dy
        let k = length == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / length))
        return hypot(p.x - (a.x + k * dx), p.y - (a.y + k * dy))
    }

    // MARK: Persistence

    private static let space = "graph-canvas"

    static func loadManual(_ id: String) -> [String: GraphPoint] {
        guard let text = UserDefaults.standard.string(forKey: "graph-layout:" + id), let json = JSONValue.parse(text)?.object else { return [:] }
        return json.compactMapValues { v in v["x"]?.number.flatMap { x in v["y"]?.number.map { GraphPoint(x: x, y: $0) } } }
    }

    private func saveManual(_ next: [String: GraphPoint]) {
        manual = next
        let json = JSONValue.object(next.mapValues { .object(["x": .number($0.x), "y": .number($0.y)]) })
        UserDefaults.standard.set(json.compactText, forKey: "graph-layout:" + graph.id)
    }
}

/// Layout depends only on topology and manual placement; polling and dragging reuse it.
@MainActor private final class LayoutCache {
    private var key: (GraphCanvasTopology, [String: GraphPoint])?
    private var value: GraphLayout?
    func layout(_ topology: GraphCanvasTopology, manual: [String: GraphPoint]) -> GraphLayout {
        if let key, let value, key.0 == topology, key.1 == manual { return value }
        let next = GraphLayout.canvas(topology, manual: manual)
        key = (topology, manual); value = next
        return next
    }
}

/// Layout units ↔ view points, as the web svg does it: the viewBox fits the layout
/// bounds (centred), then the pan offset and zoom apply inside it.
struct CanvasTransform {
    let fit: Double, zoom: Double, offset: GraphPoint, pad: CGPoint, bounds: GraphBox
    init(size: CGSize, bounds: GraphBox, zoom: Double, offset: GraphPoint) {
        let width = max(bounds.width, 1), height = max(bounds.height, 1)
        fit = min(size.width / width, size.height / height)
        pad = CGPoint(x: (size.width - fit * width) / 2, y: (size.height - fit * height) / 2)
        self.bounds = bounds; self.zoom = zoom; self.offset = offset
    }
    /// View points per layout unit.
    var scale: Double { fit * zoom }
    func screen(_ p: GraphPoint) -> CGPoint {
        CGPoint(x: pad.x + fit * (offset.x + zoom * p.x - bounds.x), y: pad.y + fit * (offset.y + zoom * p.y - bounds.y))
    }
    func layout(_ s: CGPoint) -> GraphPoint {
        GraphPoint(x: ((s.x - pad.x) / fit + bounds.x - offset.x) / zoom, y: ((s.y - pad.y) / fit + bounds.y - offset.y) / zoom)
    }
}

/// Delivers scroll-wheel events over this view; the handler returns true to consume one.
private struct ScrollWheelReader: NSViewRepresentable {
    let handler: (NSEvent) -> Bool
    func makeNSView(context: Context) -> ReaderView { ReaderView(handler: handler) }
    func updateNSView(_ view: ReaderView, context: Context) { view.handler = handler }
    final class ReaderView: NSView {
        var handler: (NSEvent) -> Bool
        private var monitor: Any?
        init(handler: @escaping (NSEvent) -> Bool) { self.handler = handler; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, event.window === self.window,
                      self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return event }
                return self.handler(event) ? nil : event
            }
        }
    }
}
