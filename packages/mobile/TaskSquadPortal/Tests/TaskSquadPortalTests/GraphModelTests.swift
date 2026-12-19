import XCTest
@testable import TaskSquadPortal

/// Graph JSON in tests is written as text, like the web's partial fixtures.
func graphJSON(_ text: String) -> JSONValue {
    guard let value = JSONValue.parse(text) else { fatalError("Invalid fixture JSON: \(text)") }
    return value
}
func graph(_ text: String) -> GraphSnapshot { GraphSnapshot(graphJSON(text)) }

final class GraphModelTests: XCTestCase {
    /// The web imports the Worker's defaults directly; Swift keeps a copy and this test keeps them equal.
    func testDefaultPolicyMatchesWorker() throws {
        let packages = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: packages.appendingPathComponent("worker/src/graph/default-policy.json"))
        let worker = try JSONDecoder().decode(JSONValue.self, from: data)
        XCTAssertEqual(GraphPolicy.default.json, worker)
        XCTAssertEqual(GraphPolicy(worker), .default)
    }

    func testReviewModesRoundTrip() {
        for (wire, mode) in [(JSONValue.bool(true), GraphPolicy.Review.always), (.bool(false), .automatic),
                             (.string("quality_50"), .quality50), (.string("yolo"), .yolo)] {
            var policy = GraphPolicy.default
            policy.review = mode
            XCTAssertEqual(policy.json["review"], wire)
            XCTAssertEqual(GraphPolicy(policy.json).review, mode)
        }
    }

    func testSnapshotToleratesMissingFields() {
        let g = graph(#"{"id":"g","status":"running","nodes":[{"id":"n","kind":"goal"}],"attempts":[{"id":"t","tui_blocked":1}],"config":{"policy":{"capacity":3},"rule":{"op":"OR"},"version":7},"goal_verification":"true"}"#)
        XCTAssertEqual(g.nodes.first?.kind, "goal")
        XCTAssertNil(g.nodes.first?.stateHistory)
        XCTAssertNil(g.waiting)
        XCTAssertTrue(g.attempts[0].tuiBlocked)
        XCTAssertEqual(g.policy.capacity, 3)
        XCTAssertEqual(g.policy.maxAttempts, GraphPolicy.default.maxAttempts)
        XCTAssertEqual(g.rule.op, "OR")
        XCTAssertEqual(g.configVersion, 7)
        XCTAssertEqual(g.goalVerification, "true")
    }

    func testFallbackNullStaysNil() {
        XCTAssertNil(GraphPolicy(graphJSON(#"{"fallback":null}"#), defaults: .default).fallback)
        XCTAssertEqual(GraphPolicy(graphJSON(#"{"fallback":"a"}"#)).fallback, "a")
    }

    func testInboxContext() {
        XCTAssertNil(GraphInboxContext(nil))
        XCTAssertNil(GraphInboxContext(.null))
        let context = GraphInboxContext(graphJSON(#"{"graph_id":"g","team_id":"t","role":"plan","status":"review","can_reply":false,"can_manage":true,"latest":true}"#))
        XCTAssertEqual(context?.graphID, "g")
        XCTAssertEqual(context?.canManage, true)
    }

    func testNewGraphPredicatesDropBlankLines() {
        XCTAssertEqual(NewGraph.predicates(" a \n\n b\n  "), ["a", "b"])
    }

    func testGraphRoutes() {
        func check(_ op: WorkspaceOperation, _ path: String, _ body: [String: JSONValue] = [:], line: UInt = #line) {
            XCTAssertEqual(op.method, "POST", line: line)
            XCTAssertEqual(op.path.joined(separator: "/"), path, line: line)
            XCTAssertEqual(op.body, body, line: line)
        }
        var form = NewGraph(); form.title = "T"
        XCTAssertEqual(WorkspaceOperation.createGraph(project: "p", form).path, ["teams", "p", "graphs"])
        XCTAssertEqual(WorkspaceOperation.createGraph(project: "p", form).body["title"], .string("T"))
        check(.cloneGraph(project: "p", graph: "g", withNodes: true), "teams/p/graphs/g/clone", ["with_nodes": .bool(true)])
        check(.runGraph(project: "p", graph: "g"), "teams/p/graphs/g/run")
        check(.pauseGraph(project: "p", graph: "g"), "teams/p/graphs/g/pause")
        check(.closeGraph(project: "p", graph: "g"), "teams/p/graphs/g/stop")
        check(.reindexGraph(project: "p", graph: "g"), "teams/p/graphs/g/reindex")
        check(.configureGraph(project: "p", graph: "g", policy: .default), "teams/p/graphs/g/configure", ["policy": GraphPolicy.default.json])
        check(.tagGraphNode(project: "p", graph: "g", node: "n", tag: "x"), "teams/p/graphs/g/tag", ["node_id": .string("n"), "tag": .string("x")])
        check(.linkGraphResource(project: "p", graph: "g", node: "n", resource: "r"), "teams/p/graphs/g/link", ["node_id": .string("n"), "resource_id": .string("r")])
        check(.addGraphResource(project: "p", graph: "g", title: "t", description: "d", body: "b", visibility: "private"), "teams/p/graphs/g/resource",
              ["title": .string("t"), "description": .string("d"), "body": .string("b"), "visibility": .string("private")])
        let result = GraphResult(graphJSON(#"{"id":"r","output_hash":"h"}"#))
        check(.reviewGraphResult(project: "p", graph: "g", result: result, configVersion: 2, .accept), "teams/p/graphs/g/review",
              ["result_id": .string("r"), "output_hash": .string("h"), "config_version": .number(2), "verdict": .string("accept")])
        for (action, name) in [(WorkspaceOperation.GraphAssignmentAction.retryReview, "retry_review"), (.cancelReview, "cancel_review"), (.fail, "fail"), (.abandon, "abandon")] {
            check(.graphAssignment(project: "p", graph: "g", assignment: "a", action), "teams/p/graphs/g/" + name, ["assignment_id": .string("a")])
        }
        check(.dismissGraphSteps(project: "p", graph: "g"), "teams/p/graphs/g/dismiss")
        check(.regradeGraphResult(project: "p", graph: "g", executionResult: "e"), "teams/p/graphs/g/regrade", ["execution_result_id": .string("e")])
        check(.runGraphMaintenance(project: "p", graph: "g", kind: "cleanup"), "teams/p/graphs/g/run_maintenance", ["kind": .string("cleanup")])
    }
}
