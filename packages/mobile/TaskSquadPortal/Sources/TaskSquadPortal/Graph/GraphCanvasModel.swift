import Foundation

// The data behind the action-graph canvas (`portal/src/components/GraphCanvas.tsx`):
// which links are drawn, the layout input, goal projection overlays and the
// backed-up evidence path. Kept free of UI so it is tested once for every client.

/// An action edge, or a lineage link from a node to its parent.
public struct GraphCanvasLink: Equatable, Identifiable, Sendable {
    public var id: String, fromID: String, toID: String
    public var lineage: Bool
    /// A lineage link inside the goal/milestone hierarchy.
    public var guidance: Bool
    /// What selecting the link inspects: the action edge, or the child node of a lineage link.
    public var inspectID: String { lineage ? toID : id }
}

/// What the layout depends on. Polling updates titles, reviews and scores without moving cards.
public struct GraphCanvasTopology: Hashable, Sendable {
    public struct Node: Hashable, Sendable { public var id, kind: String; public var createdAt: Double }
    public struct Link: Hashable, Sendable { public var id, fromID, toID: String; public var lineage: Bool }
    public var nodes: [Node]
    public var links: [Link]
}

public struct GraphProjectionPath: Identifiable, Sendable {
    public var goal: GraphNode
    public var points: [GraphPoint]
    public var label: GraphBox?
    public var expected: Double?
    public var observed: Double?
    public var id: String { goal.id }
}

public extension GraphNode {
    var isGuidance: Bool { GraphLayout.isGuidance(kind) }
}

public extension GraphSnapshot {
    /// Action edges between execution states, plus lineage links where a node's parent is on the same side.
    var canvasLinks: [GraphCanvasLink] {
        let byID = Dictionary(nodes.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let connected = Set(edges.map { $0.fromID + ">" + $0.toID })
        let actions = edges.filter { e in
            guard let from = byID[e.fromID], let to = byID[e.toID] else { return false }
            return !from.isGuidance && !to.isGuidance
        }.map { GraphCanvasLink(id: $0.id, fromID: $0.fromID, toID: $0.toID, lineage: false, guidance: false) }
        let lineage = nodes.compactMap { n -> GraphCanvasLink? in
            guard let parentID = n.parentID, let parent = byID[parentID], n.isGuidance == parent.isGuidance,
                  !connected.contains(parentID + ">" + n.id) else { return nil }
            return GraphCanvasLink(id: "lineage-" + n.id, fromID: parentID, toID: n.id, lineage: true, guidance: n.isGuidance)
        }
        return actions + lineage
    }

    var canvasTopology: GraphCanvasTopology {
        GraphCanvasTopology(
            nodes: nodes.map { .init(id: $0.id, kind: $0.kind, createdAt: $0.createdAt) }.sorted { GraphLayout.localeLess($0.id, $1.id) },
            links: canvasLinks.map { .init(id: $0.id, fromID: $0.fromID, toID: $0.toID, lineage: $0.lineage) }.sorted { GraphLayout.localeLess($0.id, $1.id) })
    }

    /// Recorded result lineage and actions walked back from the selected state: credit visibly reaches the observed start.
    func backedUpPath(from selectedID: String?, links: [GraphCanvasLink]) -> [String] {
        guard let selectedID, let selected = nodes.first(where: { $0.id == selectedID }), !selected.isGuidance else { return [] }
        var path: [String] = [], cursor = selected.id
        for _ in 0..<64 {
            // Follow actions first, then result lineage.
            let incoming: (id: String, from: String)? = edges.first { $0.toID == cursor }.map { ($0.id, $0.fromID) }
                ?? links.first { $0.lineage && !$0.guidance && $0.toID == cursor }.map { ($0.id, $0.fromID) }
            guard let incoming, !path.contains(incoming.id) else { break }
            path.append(incoming.id)
            cursor = incoming.from
        }
        return path
    }

    /// Projection overlays from the selected execution state to the top-most guidance: the root goal first,
    /// then the highest milestones (fewest parents, then highest on the canvas), at most three.
    func projectionPaths(from selectedID: String?, projection: GraphProjection?, layout: GraphLayout) -> [GraphProjectionPath] {
        guard let selectedID, let projection, let selected = nodes.first(where: { $0.id == selectedID }), !selected.isGuidance else { return [] }
        func depth(_ n: GraphNode) -> Int {
            var d = 0, current = n.parentID
            while let c = current, d < 50 { current = nodes.first { $0.id == c }?.parentID; d += 1 }
            return d
        }
        let goals = nodes.filter { $0.isGuidance && $0.state != "deactivated" }.enumerated().sorted { l, r in
            let a = l.element, b = r.element
            if (a.kind == "goal") != (b.kind == "goal") { return a.kind == "goal" }
            if depth(a) != depth(b) { return depth(a) < depth(b) }
            let ay = layout.positions[a.id]?.y ?? 0, by = layout.positions[b.id]?.y ?? 0
            if ay != by { return ay < by }
            if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
            return l.offset < r.offset
        }.prefix(3).map(\.element)
        var occupied = layout.boxes
        for edge in edges {
            if let geometry = layout.edges[edge.id], let box = geometry.label ?? GraphLayout.fallbackLabel(geometry.points) { occupied.append(box) }
        }
        return goals.map { goal in
            let points = layout.projectionRoute(from: selected.id, to: goal.id)
            let label = GraphLayout.projectionLabelBox(points, occupied: occupied)
            if let label { occupied.append(label) }
            let scores = projection.linkScores(goalID: goal.id, kind: goal.kind)
            return GraphProjectionPath(goal: goal, points: points, label: label, expected: scores.expected, observed: scores.observed)
        }
    }

    /// The latest local quality recorded for an action edge, as the canvas label shows it.
    func latestLocalScore(edge: String) -> Double? { evaluations.last { $0.edgeID == edge && $0.localScore != nil }?.localScore }
}

public extension GraphLayout {
    /// The canvas layout: every node (guidance included) and every drawn link, with manual placements.
    static func canvas(_ topology: GraphCanvasTopology, manual: [String: GraphPoint]) -> GraphLayout {
        layout(nodes: topology.nodes.map { .init(id: $0.id, kind: $0.kind, createdAt: $0.createdAt) },
               edges: topology.links.map { .init(id: $0.id, fromID: $0.fromID, toID: $0.toID, lineage: $0.lineage) },
               includeGuidance: true, overrides: manual)
    }
}
