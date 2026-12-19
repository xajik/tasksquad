import Foundation

// Deterministic layered packing and obstacle-aware orthogonal edge routing: a line-by-line
// port of `portal/src/lib/graphLayout.ts`, so the macOS canvas places every card and edge
// where the web does. JavaScript `Map`/`Set` iterate in insertion order and several
// results depend on it (row order, first collision found), so the port keeps explicit
// ordered arrays wherever the original iterates a Map or Set.

public struct GraphPoint: Hashable, Sendable {
    public var x: Double, y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

public struct GraphBox: Hashable, Sendable {
    public var x: Double, y: Double, width: Double, height: Double
    public init(x: Double, y: Double, width: Double, height: Double) { self.x = x; self.y = y; self.width = width; self.height = height }
    public var center: GraphPoint { .init(x: x + width / 2, y: y + height / 2) }
}

public struct GraphLayoutNode: Sendable {
    public var id: String, kind: String, createdAt: Double
    public init(id: String, kind: String, createdAt: Double) { self.id = id; self.kind = kind; self.createdAt = createdAt }
}

public struct GraphLayoutEdge: Sendable {
    public var id: String, fromID: String, toID: String
    /// Hierarchy links (goal → milestone) draw no weight label.
    public var lineage: Bool
    public init(id: String, fromID: String, toID: String, lineage: Bool = false) { self.id = id; self.fromID = fromID; self.toID = toID; self.lineage = lineage }
}

public struct GraphRoute: Equatable, Sendable {
    public var points: [GraphPoint]
    public var label: GraphBox?
}

public struct GraphLayout: Equatable, Sendable {
    public static let nodeWidth: Double = 220
    public static let nodeHeight: Double = 76
    static let pad: Double = 14

    /// Node ids in the order the web inserts them into its `positions` Map.
    public var order: [String]
    public var positions: [String: GraphBox]
    /// Edge ids in routing order.
    public var edgeOrder: [String]
    public var edges: [String: GraphRoute]
    public var bounds: GraphBox

    public static func == (a: Self, b: Self) -> Bool { a.positions == b.positions && a.edges == b.edges && a.bounds == b.bounds }
    /// Boxes in insertion order.
    public var boxes: [GraphBox] { order.compactMap { positions[$0] } }

    public static func isGuidance(_ kind: String) -> Bool { kind == "goal" || kind == "milestone" }

    static func expanded(_ b: GraphBox, _ pad: Double = GraphLayout.pad) -> GraphBox {
        .init(x: b.x - pad, y: b.y - pad, width: b.width + pad * 2, height: b.height + pad * 2)
    }
    public static func intersects(_ a: GraphBox, _ b: GraphBox) -> Bool {
        a.x < b.x + b.width && a.x + a.width > b.x && a.y < b.y + b.height && a.y + a.height > b.y
    }
    public static func segmentHits(_ a: GraphPoint, _ b: GraphPoint, _ box: GraphBox) -> Bool {
        if a.x == b.x {
            return a.x > box.x && a.x < box.x + box.width && max(a.y, b.y) > box.y && min(a.y, b.y) < box.y + box.height
        }
        return a.y > box.y && a.y < box.y + box.height && max(a.x, b.x) > box.x && min(a.x, b.x) < box.x + box.width
    }

    /// JavaScript's default `localeCompare` order, used for every id tie-break in the layout.
    public static func localeLess(_ a: String, _ b: String) -> Bool {
        a.compare(b, options: [], range: nil, locale: Locale(identifier: "en_US")) == .orderedAscending
    }

    struct Segment: Hashable { let ax: Double, ay: Double, bx: Double, by: Double }

    // MARK: Routing

    static func route(_ start: GraphPoint, _ end: GraphPoint, _ obstacles: [GraphBox], _ bounds: GraphBox, _ occupied: Set<Segment>) -> [GraphPoint] {
        var xSet: Set<Double> = [bounds.x, bounds.x + bounds.width, start.x, end.x]
        var ySet: Set<Double> = [bounds.y, bounds.y + bounds.height, start.y, end.y]
        for b in obstacles { xSet.insert(b.x); xSet.insert(b.x + b.width); ySet.insert(b.y); ySet.insert(b.y + b.height) }
        let xs = xSet.sorted(), ys = ySet.sorted()
        let width = xs.count
        func point(_ i: Int) -> GraphPoint { .init(x: xs[i % width], y: ys[i / width]) }
        let begin = ys.firstIndex(of: start.y)! * width + xs.firstIndex(of: start.x)!
        let goal = ys.firstIndex(of: end.y)! * width + xs.firstIndex(of: end.x)!
        var distance: [Int: Double] = [begin: 0], previous: [Int: Int] = [:]
        // The same binary heap as the web, so equal-score ties resolve identically.
        var heap: [(id: Int, score: Double)] = []
        func push(_ item: (id: Int, score: Double)) {
            var i = heap.count
            heap.append(item)
            while i > 0 {
                let parent = (i - 1) >> 1
                if heap[parent].score <= item.score { break }
                heap[i] = heap[parent]
                i = parent
            }
            heap[i] = item
        }
        func pop() -> (id: Int, score: Double) {
            let top = heap[0], last = heap.removeLast()
            if !heap.isEmpty {
                var i = 0
                while i * 2 + 1 < heap.count {
                    var child = i * 2 + 1
                    if child + 1 < heap.count && heap[child + 1].score < heap[child].score { child += 1 }
                    if heap[child].score >= last.score { break }
                    heap[i] = heap[child]
                    i = child
                }
                heap[i] = last
            }
            return top
        }
        func heuristic(_ p: GraphPoint) -> Double { abs(p.x - end.x) + abs(p.y - end.y) }
        push((begin, heuristic(start)))
        var closed = Set<Int>()
        while !heap.isEmpty {
            let id = pop().id
            if closed.contains(id) { continue }
            if id == goal {
                var points: [GraphPoint] = []
                var current: Int? = id
                while let c = current { points.append(point(c)); current = previous[c] }
                return points.reversed()
            }
            closed.insert(id)
            let p = point(id), col = id % width, row = id / width
            for next in [col > 0 ? id - 1 : -1, col < width - 1 ? id + 1 : -1, row > 0 ? id - width : -1, row < ys.count - 1 ? id + width : -1] {
                if next < 0 || closed.contains(next) { continue }
                let q = point(next)
                if obstacles.contains(where: { segmentHits(p, q, $0) }) { continue }
                let used = occupied.contains(Segment(ax: p.x, ay: p.y, bx: q.x, by: q.y)) || occupied.contains(Segment(ax: q.x, ay: q.y, bx: p.x, by: p.y))
                let cost = distance[id]! + abs(p.x - q.x) + abs(p.y - q.y) + (used ? 80 : 0)
                if cost >= (distance[next] ?? .infinity) { continue }
                distance[next] = cost
                previous[next] = id
                push((next, cost + heuristic(q)))
            }
        }
        // No obstacle-free path (dense graph, or an endpoint boxed in): degrade to a plain elbow.
        let midX = (start.x + end.x) / 2
        return start.x == end.x || start.y == end.y ? [start, end] : [start, .init(x: midX, y: start.y), .init(x: midX, y: end.y), end]
    }

    /// Condense cycles before ranking so every inter-component execution edge flows left to right.
    static func flowRanks(_ ids: [String], _ outgoing: [String: [String]]) -> [String: Int] {
        var clock = 0
        var index: [String: Int] = [:], low: [String: Int] = [:], stack: [String] = [], active = Set<String>()
        var components: [[String]] = []
        func visit(_ id: String) {
            index[id] = clock; low[id] = clock; clock += 1
            stack.append(id); active.insert(id)
            for next in outgoing[id] ?? [] {
                if index[next] == nil {
                    visit(next)
                    low[id] = min(low[id]!, low[next]!)
                } else if active.contains(next) { low[id] = min(low[id]!, index[next]!) }
            }
            if low[id] == index[id] {
                var members: [String] = []
                var member: String
                repeat { member = stack.removeLast(); active.remove(member); members.append(member) } while member != id
                components.append(members)
            }
        }
        for id in ids where index[id] == nil { visit(id) }
        var owner: [String: Int] = [:]
        for (i, members) in components.enumerated() { for id in members { owner[id] = i } }
        var targets = components.map { _ in [Int]() }, incoming = components.map { _ in 0 }, ranks = components.map { _ in 0 }
        for id in ids {
            for next in outgoing[id] ?? [] {
                let a = owner[id]!, b = owner[next]!
                if a != b && !targets[a].contains(b) { targets[a].append(b); incoming[b] += 1 }
            }
        }
        var queue = components.indices.filter { incoming[$0] == 0 }
        while !queue.isEmpty {
            let a = queue.removeFirst()
            for b in targets[a] {
                ranks[b] = max(ranks[b], ranks[a] + 1)
                incoming[b] -= 1
                if incoming[b] == 0 { queue.append(b) }
            }
        }
        return Dictionary(uniqueKeysWithValues: ids.map { ($0, ranks[owner[$0]!]) })
    }

    // MARK: Layout

    public static func layout(nodes allNodes: [GraphLayoutNode], edges allEdges: [GraphLayoutEdge], includeGuidance: Bool = false,
                              overrides: [String: GraphPoint] = [:]) -> GraphLayout {
        let nodes = allNodes.filter { includeGuidance || !isGuidance($0.kind) }
            .sorted { $0.createdAt != $1.createdAt ? $0.createdAt < $1.createdAt : localeLess($0.id, $1.id) }
        let kinds = Dictionary(nodes.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
        let edges = allEdges.filter { kinds[$0.fromID] != nil && kinds[$0.toID] != nil }.sorted { localeLess($0.id, $1.id) }
        // Insertion-ordered sets, like the web's `Set`.
        var neighbors = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, [String]()) })
        var outgoing = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, [String]()) })
        for e in edges {
            if !neighbors[e.fromID]!.contains(e.toID) { neighbors[e.fromID]!.append(e.toID) }
            if !neighbors[e.toID]!.contains(e.fromID) { neighbors[e.toID]!.append(e.fromID) }
            outgoing[e.fromID]!.append(e.toID)
        }
        var order: [String] = [], positions: [String: GraphBox] = [:], visited = Set<String>()
        var topExecution: Double = 48, topGuidance: Double = 48
        for first in nodes {
            if visited.contains(first.id) { continue }
            var component: [String] = [], pending = [first.id]
            visited.insert(first.id)
            while !pending.isEmpty {
                let id = pending.removeFirst()
                component.append(id)
                for next in neighbors[id]! where !visited.contains(next) { visited.insert(next); pending.append(next) }
            }
            let guidance = component.allSatisfy { isGuidance(kinds[$0]!) }
            let top = guidance ? topGuidance : topExecution
            let ranks = flowRanks(component, outgoing)
            var columnOrder: [Int] = [], columns: [Int: [String]] = [:]
            for id in component {
                let rank = ranks[id]!
                if columns[rank] == nil { columnOrder.append(rank) }
                columns[rank, default: []].append(id)
            }
            let rows = columns.values.map(\.count).max() ?? 0
            for rank in columnOrder {
                let column = columns[rank]!
                for (row, id) in column.enumerated() {
                    if positions[id] == nil { order.append(id) }
                    positions[id] = GraphBox(x: 48 + Double(rank) * 380, y: top + Double(row) * 140 + Double(rows - column.count) * 70,
                                             width: nodeWidth, height: nodeHeight)
                }
            }
            if guidance { topGuidance += Double(rows) * 140 + 64 } else { topExecution += Double(rows) * 140 + 64 }
        }
        // Strict spatial partition: all guidance sits beyond every execution card.
        let executionNodes = nodes.filter { !isGuidance($0.kind) }, guidanceNodes = nodes.filter { isGuidance($0.kind) }
        let executionRight = ([48] + executionNodes.map { positions[$0.id]!.x + positions[$0.id]!.width }).max()!
        let guidanceRight = ([48 + nodeWidth] + guidanceNodes.map { positions[$0.id]!.x + positions[$0.id]!.width }).max()!
        let guidanceLeft = executionNodes.isEmpty ? 48 : executionRight + 180
        for node in guidanceNodes {
            let box = positions[node.id]!
            positions[node.id]!.x = guidanceLeft + guidanceRight - box.x - box.width
        }
        // Manual placement wins over packing; routing below then avoids the moved cards.
        for (id, at) in overrides where positions[id] != nil { positions[id]!.x = at.x; positions[id]!.y = at.y }
        let nodeBoxes = order.map { positions[$0]! }
        let obstacleBoxes = nodeBoxes.map { expanded($0) }
        let maxX = ([480] + nodeBoxes.map { $0.x + $0.width }).max()!, maxY = ([220] + nodeBoxes.map { $0.y + $0.height }).max()!
        var routed: [String: GraphRoute] = [:], routedOrder: [String] = [], labels: [GraphBox] = [], occupied = Set<Segment>()
        var sourceGroups: [String: [String]] = [:], targetGroups: [String: [String]] = [:]
        for e in edges { sourceGroups[e.fromID, default: []].append(e.id); targetGroups[e.toID, default: []].append(e.id) }
        func portY(_ box: GraphBox, _ group: [String], _ edge: String) -> Double {
            box.y + 18 + Double(group.firstIndex(of: edge)! + 1) * (nodeHeight - 36) / Double(group.count + 1)
        }
        for (index, edge) in edges.enumerated() {
            let a = positions[edge.fromID]!, b = positions[edge.toID]!
            let rtl = isGuidance(kinds[edge.fromID]!) && isGuidance(kinds[edge.toID]!)
            let sourceX = rtl ? a.x : a.x + a.width, targetX = rtl ? b.x + b.width : b.x
            let start = GraphPoint(x: sourceX + (rtl ? -pad : pad), y: portY(a, sourceGroups[edge.fromID]!, edge.id))
            let end = GraphPoint(x: targetX + (rtl ? pad : -pad), y: portY(b, targetGroups[edge.toID]!, edge.id))
            let lane = 24 + Double(index) * 10
            let path = route(start, end, obstacleBoxes + labels.map { expanded($0, 6) },
                             GraphBox(x: -lane, y: -lane, width: maxX + lane * 2 + 48, height: maxY + lane * 2 + 48), occupied)
            for i in 1..<max(1, path.count) { occupied.insert(Segment(ax: path[i - 1].x, ay: path[i - 1].y, bx: path[i].x, by: path[i].y)) }
            // Merge straight runs before positioning labels; never cover a node or label.
            let simplified = path.enumerated().filter { i, p in
                i == 0 || i == path.count - 1
                    || !((path[i - 1].x == p.x && p.x == path[i + 1].x) || (path[i - 1].y == p.y && p.y == path[i + 1].y))
            }.map(\.element)
            let points = [GraphPoint(x: sourceX, y: start.y)] + simplified + [GraphPoint(x: targetX, y: end.y)]
            var label: GraphBox?
            if !edge.lineage {
                // Longest horizontal run first, earliest on a tie. Typed steps: as one
                // chain this exceeds the type-checker's time limit on CI machines.
                var segments: [(a: GraphPoint, b: GraphPoint, length: Double, index: Int)] = []
                for i in 1..<points.count where points[i - 1].y == points[i].y {
                    let length: Double = abs(points[i - 1].x - points[i].x)
                    if length >= 112 { segments.append((a: points[i - 1], b: points[i], length: length, index: i)) }
                }
                segments.sort { l, r in l.length != r.length ? l.length > r.length : l.index < r.index }
                for segment in segments {
                    let candidate = GraphBox(x: (segment.a.x + segment.b.x) / 2 - 50, y: segment.a.y - 11, width: 100, height: 22)
                    let hitsBox = (obstacleBoxes + labels).contains { intersects(expanded(candidate, 6), $0) }
                    let hitsRoute = routedOrder.contains { id in
                        let r = routed[id]!.points
                        return (1..<r.count).contains { segmentHits(r[$0 - 1], r[$0], expanded(candidate, 3)) }
                    }
                    if !hitsBox && !hitsRoute { label = candidate; labels.append(candidate); break }
                }
            }
            if routed[edge.id] == nil { routedOrder.append(edge.id) }
            routed[edge.id] = GraphRoute(points: points, label: label)
        }
        let points = nodeBoxes.flatMap { [GraphPoint(x: $0.x, y: $0.y), GraphPoint(x: $0.x + $0.width, y: $0.y + $0.height)] }
            + routedOrder.flatMap { routed[$0]!.points }
        let minX = ([0] + points.map(\.x)).min()! - 28, minY = ([0] + points.map(\.y)).min()! - 28
        return GraphLayout(order: order, positions: positions, edgeOrder: routedOrder, edges: routed,
                           bounds: GraphBox(x: minX, y: minY, width: ([560] + points.map(\.x)).max()! - minX + 28,
                                            height: ([280] + points.map(\.y)).max()! - minY + 28))
    }

    /// Selection-only overlay: route without repacking the canvas or moving its viewport.
    public func projectionRoute(from fromID: String, to goalID: String) -> [GraphPoint] {
        guard let a = positions[fromID], let b = positions[goalID], fromID != goalID else { return [] }
        let pad = Self.pad
        let below = b.y >= a.y + a.height, above = b.y + b.height <= a.y
        let source: GraphPoint, target: GraphPoint, start: GraphPoint, end: GraphPoint
        if below || above {
            let direction: Double = below ? 1 : -1
            source = .init(x: a.x + a.width / 2, y: below ? a.y + a.height : a.y)
            target = .init(x: b.x + b.width / 2, y: below ? b.y : b.y + b.height)
            start = .init(x: source.x, y: source.y + direction * pad)
            end = .init(x: target.x, y: target.y - direction * pad)
        } else {
            let direction: Double = b.x > a.x ? 1 : -1
            source = .init(x: direction > 0 ? a.x + a.width : a.x, y: a.y + a.height / 2)
            target = .init(x: direction > 0 ? b.x : b.x + b.width, y: b.y + b.height / 2)
            start = .init(x: source.x + direction * pad, y: source.y)
            end = .init(x: target.x - direction * pad, y: target.y)
        }
        let obstacles = boxes.map { Self.expanded($0) } + edgeOrder.compactMap { edges[$0]?.label.map { Self.expanded($0, 6) } }
        let inner = GraphBox(x: bounds.x + 8, y: bounds.y + 8, width: bounds.width - 16, height: bounds.height - 16)
        return [source] + Self.route(start, end, obstacles, inner, []) + [target]
    }

    /// Nudge the moved card out of any overlap (minimum-translation push), keeping a visible gap.
    public func resolveCollisions(moving movedID: String, to at: GraphPoint, gap: Double = 24) -> GraphPoint {
        guard let moved = positions[movedID] else { return at }
        let others = order.filter { $0 != movedID }.compactMap { positions[$0] }
        var box = GraphBox(x: at.x, y: at.y, width: moved.width, height: moved.height)
        for _ in 0..<24 {
            guard let hit = others.first(where: { Self.intersects(Self.expanded(box, gap / 2), Self.expanded($0, gap / 2)) }) else { break }
            let dx = box.x + box.width / 2 - (hit.x + hit.width / 2), dy = box.y + box.height / 2 - (hit.y + hit.height / 2)
            let px = (box.width + hit.width) / 2 + gap - abs(dx), py = (box.height + hit.height) / 2 + gap - abs(dy)
            if px < py { box.x += (dx >= 0 ? 1 : -1) * px } else { box.y += (dy >= 0 ? 1 : -1) * py }
        }
        return .init(x: Self.jsRound(box.x), y: Self.jsRound(box.y))
    }
    /// `Math.round`: halves round up, also for negative numbers.
    static func jsRound(_ v: Double) -> Double { (v + 0.5).rounded(.down) }

    /// Weights must stay visible even in dense graphs: when routing found no free slot, sit on the longest run.
    public static func fallbackLabel(_ points: [GraphPoint]) -> GraphBox? {
        guard points.count >= 2 else { return nil }
        var best = 0, longest: Double = -1
        for i in 1..<points.count {
            let length = abs(points[i].x - points[i - 1].x) + abs(points[i].y - points[i - 1].y)
            if length > longest { longest = length; best = i - 1 }
        }
        let a = points[best], b = points[best + 1]
        return GraphBox(x: (a.x + b.x) / 2 - 50, y: (a.y + b.y) / 2 - 11, width: 100, height: 22)
    }

    /// Prefer the goal end of a projection, where paths that share a trunk diverge.
    public static func projectionLabelBox(_ points: [GraphPoint], occupied: [GraphBox]) -> GraphBox? {
        var i = points.count - 1
        while i > 0 {
            let a = points[i - 1], b = points[i]
            let length = hypot(b.x - a.x, b.y - a.y)
            if length > 0 {
                let inset: Double = a.x == b.x ? 16 : 54
                var offset = min(inset, length / 2)
                while offset < length {
                    let box = GraphBox(x: b.x + (a.x - b.x) * offset / length - 50, y: b.y + (a.y - b.y) * offset / length - 11, width: 100, height: 22)
                    if !occupied.contains(where: { intersects(expanded(box, 3), $0) }) { return box }
                    offset += 16
                }
            }
            i -= 1
        }
        return fallbackLabel(points)
    }
}
