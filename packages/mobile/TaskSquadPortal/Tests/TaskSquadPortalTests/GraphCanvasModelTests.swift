import XCTest
@testable import TaskSquadPortal

final class GraphCanvasModelTests: XCTestCase {
    private let fixture = #"""
    {"nodes":[{"id":"goal","kind":"goal","created_at":0},{"id":"m1","kind":"milestone","parent_id":"goal","created_at":1},
              {"id":"start","kind":"observed","created_at":2},{"id":"plan","kind":"outcome","created_at":3},
              {"id":"result","kind":"outcome","parent_id":"plan","source_result_id":"r","created_at":4}],
     "edges":[{"id":"act","from_id":"start","to_id":"plan","expected_score":0.6},{"id":"to-goal","from_id":"plan","to_id":"goal"}],
     "evaluations":[{"id":1,"edge_id":"act","local_score":0.2},{"id":2,"edge_id":"act","local_score":null},{"id":3,"edge_id":"act","local_score":0.9}]}
    """#

    func testLinksSkipGuidanceEdgesAndAddSameSideLineage() {
        let links = graph(fixture).canvasLinks
        XCTAssertEqual(links.map(\.id), ["act", "lineage-m1", "lineage-result"])
        XCTAssertEqual(links[1].guidance, true)
        XCTAssertEqual(links[2].inspectID, "result")
    }

    func testTopologyIgnoresTitlesAndOrder() {
        var g = graph(fixture)
        let before = g.canvasTopology
        g.nodes[0].title = "Renamed"; g.nodes.reverse()
        XCTAssertEqual(g.canvasTopology, before)
        g.nodes.append(GraphNode(graphJSON(#"{"id":"new","kind":"outcome"}"#)))
        XCTAssertNotEqual(g.canvasTopology, before)
    }

    func testBackedUpPathWalksActionsThenLineage() {
        let g = graph(fixture)
        XCTAssertEqual(g.backedUpPath(from: "result", links: g.canvasLinks), ["lineage-result", "act"])
        XCTAssertEqual(g.backedUpPath(from: "goal", links: g.canvasLinks), [])
    }

    func testProjectionPathsTargetTheRootGoalFirst() {
        let g = graph(fixture)
        let layout = GraphLayout.canvas(g.canvasTopology, manual: [:])
        let projection = GraphProjection(impacts: [:], planned: ["m1": 0.3], score: 0.5, evaluated: true, executionResultID: nil, resultID: nil, reason: "", evidenceIDs: [])
        let paths = g.projectionPaths(from: "result", projection: projection, layout: layout)
        XCTAssertEqual(paths.map(\.goal.id), ["goal", "m1"])
        XCTAssertEqual(paths[0].observed, 0.5)
        XCTAssertEqual(paths[1].expected, 0.3)
        XCTAssertGreaterThan(paths[0].points.count, 2)
        XCTAssertTrue(g.projectionPaths(from: "goal", projection: projection, layout: layout).isEmpty)
    }

    func testLatestLocalScoreSkipsUnscored() { XCTAssertEqual(graph(fixture).latestLocalScore(edge: "act"), 0.9) }
}
