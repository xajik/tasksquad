import Foundation

/// Graph routes (`packages/worker/src/routes/graphs.ts`). Every write is a POST; all
/// commands other than create and clone are serialized by the team's graph coordinator.
public extension WorkspaceOperation {
    static func graphsPath(project: String) -> [String] { ["teams", project, "graphs"] }

    static func createGraph(project: String, _ graph: NewGraph) -> Self {
        .init(graphsPath(project: project), body: graph.json.object ?? [:])
    }
    /// A closed graph's goal, start state, settings and rule; `withNodes` also copies nodes, actions, plans, resources and tags.
    static func cloneGraph(project: String, graph: String, withNodes: Bool) -> Self {
        .init(graphsPath(project: project) + [graph, "clone"], body: ["with_nodes": .bool(withNodes)])
    }
    static func graphCommand(project: String, graph: String, _ action: String, _ body: [String: JSONValue] = [:]) -> Self {
        .init(graphsPath(project: project) + [graph, action], body: body)
    }

    static func runGraph(project: String, graph: String) -> Self { graphCommand(project: project, graph: graph, "run") }
    static func pauseGraph(project: String, graph: String) -> Self { graphCommand(project: project, graph: graph, "pause") }
    /// Closing is permanent: the graph cannot be reopened, only cloned.
    static func closeGraph(project: String, graph: String) -> Self { graphCommand(project: project, graph: graph, "stop") }
    static func configureGraph(project: String, graph: String, policy: GraphPolicy) -> Self {
        graphCommand(project: project, graph: graph, "configure", ["policy": policy.json])
    }
    static func reindexGraph(project: String, graph: String) -> Self { graphCommand(project: project, graph: graph, "reindex") }
    /// Resources are immutable; adding one with an existing title creates a new version.
    static func addGraphResource(project: String, graph: String, title: String, description: String, body: String, visibility: String) -> Self {
        graphCommand(project: project, graph: graph, "resource", ["title": .string(title), "description": .string(description),
                                                                   "body": .string(body), "visibility": .string(visibility)])
    }
    static func tagGraphNode(project: String, graph: String, node: String, tag: String) -> Self {
        graphCommand(project: project, graph: graph, "tag", ["node_id": .string(node), "tag": .string(tag)])
    }
    static func linkGraphResource(project: String, graph: String, node: String, resource: String) -> Self {
        graphCommand(project: project, graph: graph, "link", ["node_id": .string(node), "resource_id": .string(resource)])
    }
    enum GraphVerdict: String, Sendable { case accept, reject }
    /// Exact-output review: the hash and configuration version guard against reviewing a stale result.
    static func reviewGraphResult(project: String, graph: String, result: GraphResult, configVersion: Double, _ verdict: GraphVerdict) -> Self {
        graphCommand(project: project, graph: graph, "review", ["result_id": .string(result.id), "output_hash": .string(result.outputHash),
                                                                 "config_version": .number(configVersion), "verdict": .string(verdict.rawValue)])
    }
    /// Owner actions on one assignment: `retry_review`, `cancel_review`, `fail` or `abandon`.
    enum GraphAssignmentAction: String, Sendable { case retryReview = "retry_review", cancelReview = "cancel_review", fail, abandon }
    static func graphAssignment(project: String, graph: String, assignment: String, _ action: GraphAssignmentAction) -> Self {
        graphCommand(project: project, graph: graph, action.rawValue, ["assignment_id": .string(assignment)])
    }
    /// Cancels out-of-date blocked steps and repair errors.
    static func dismissGraphSteps(project: String, graph: String) -> Self { graphCommand(project: project, graph: graph, "dismiss") }
    static func regradeGraphResult(project: String, graph: String, executionResult: String) -> Self {
        graphCommand(project: project, graph: graph, "regrade", ["execution_result_id": .string(executionResult)])
    }
    /// Report schedule: applies right away, with no pause and no configuration revision.
    static func graphReportSettings(project: String, graph: String, _ settings: GraphReportSettings) -> Self {
        graphCommand(project: project, graph: graph, "report_settings", ["reports": settings.json])
    }
    /// Writes a report now, even when nothing changed. The graph must be running.
    static func generateGraphReport(project: String, graph: String) -> Self { graphCommand(project: project, graph: graph, "report_now") }
    static func runGraphMaintenance(project: String, graph: String, kind: String) -> Self {
        graphCommand(project: project, graph: graph, "run_maintenance", ["kind": .string(kind)])
    }
}
