import XCTest
@testable import TaskSquadPortal

/// One-for-one ports of `portal/src/lib/graph*.test.ts` (and `graphMaintenance.test.ts`).
final class GraphLogicTests: XCTestCase {
    // MARK: graph.test.ts

    private let statusFixture = #"{"status":"running","assignments":[{"id":"work","status":"pending"}],"attempts":[],"waiting":{"work":{"code":"cost_budget","message":"Declared cost 500 exceeds remaining execution limit 100.","action":null,"task_id":null,"request_title":null}}}"#

    func testExplainsExhaustedReview() {
        var g = graph(statusFixture)
        g.grading = [GraphGrading(graphJSON(#"{"sequence":52,"stage":"project","status":"blocked","assignment_id":"work","execution_result_id":"result"}"#))]
        XCTAssertTrue(g.runExplanation.contains("Blocked: review failed"))
        XCTAssertTrue(g.runExplanation.contains("grading remains incomplete"))
    }

    func testExplainsPausedAndIdleReason() {
        var g = graph(statusFixture)
        XCTAssertTrue(g.runExplanation.contains("Declared cost 500"))
        g.status = "paused"
        XCTAssertTrue(g.runExplanation.contains("Paused"))
        g.status = "running"
        g.waiting?["work"]?.action = "reply"
        XCTAssertTrue(g.runExplanation.contains("Waiting for your input"))
    }

    func testLatestAttemptByEpoch() {
        var g = graph(statusFixture)
        g.attempts = [GraphAttempt(graphJSON(#"{"id":"new","assignment_id":"work","epoch":2,"task_id":"new-task","created_at":2}"#)),
                      GraphAttempt(graphJSON(#"{"id":"old","assignment_id":"work","epoch":1,"task_id":"old-task","created_at":10}"#))]
        XCTAssertEqual(g.latestAttempt(for: "work")?.taskID, "new-task")
    }

    // MARK: graphPhase.test.ts

    func testPhases() {
        XCTAssertEqual(["decompose", "plan", "merge"].map(GraphKit.phase), [.plan, .plan, .plan])
        XCTAssertEqual(["execute", "undo"].map(GraphKit.phase), [.execution, .execution])
        XCTAssertEqual(["grade", "project"].map(GraphKit.phase), [.grading, .grading])
        XCTAssertEqual(["continue", "reconcile", "repair"].map(GraphKit.phase), [.recovery, .recovery, .recovery])
    }

    // MARK: graphMaintenance.test.ts

    func testMaintenanceOutcome() {
        XCTAssertEqual(GraphKit.maintenanceOutcome(nil), "Has not run yet")
        XCTAssertEqual(GraphKit.maintenanceOutcome("planned:1"), "Queued planning for 1 path")
        XCTAssertEqual(GraphKit.maintenanceOutcome("expired:3"), "Expired 3 stale assignments")
        XCTAssertTrue(GraphKit.maintenanceOutcome("skipped_busy").contains("Skipped"))
    }

    // MARK: graphReport.test.ts

    func testSummarizeReadsReason() {
        XCTAssertEqual(GraphKit.summarize(#"{"decision":"distinct","reason":"No overlap with siblings"}"#), "No overlap with siblings")
        XCTAssertEqual(GraphKit.summarize("decision: \"blocked\"\nreason: \"Approvals missing\"\n"), "Approvals missing")
    }
    func testSummarizeTruncates() { XCTAssertEqual(GraphKit.summarize(String(repeating: "x", count: 500), max: 50).count, 50) }

    // MARK: graphSummary.test.ts

    func testSummarizesDecomposition() throws {
        let s = try XCTUnwrap(GraphKit.summarizeResult(role: "decompose", raw: #"{"subgoals":[{"title":"A","necessity_confidence":0.9},{"title":"B","necessity_confidence":0.4}]}"#))
        XCTAssertTrue(s.headline.contains("2 subgoals"))
        XCTAssertEqual(s.rows[0], .init(label: "Subgoal 1 · necessity 0.90", value: "A"))
    }
    func testSummarizesExecutionEvidence() throws {
        let s = try XCTUnwrap(GraphKit.summarizeResult(role: "execute", raw: #"{"outcome":"complete","title":"t","description":"d","evidence":[{"predicate":"p","value":"true","resource_id":"r1"}]}"#))
        XCTAssertTrue(s.rows.contains { $0.label == "Evidence · p" && $0.value.contains("r1") })
        XCTAssertTrue(s.consequence.contains("not rolled back"))
    }
    func testSummaryNilForUnknown() {
        XCTAssertNil(GraphKit.summarizeResult(role: "plan", raw: "nope"))
        XCTAssertNil(GraphKit.summarizeResult(role: "mystery", raw: "{}"))
    }
    func testDecompositionReviewIsNotGoalAchievement() throws {
        let s = try XCTUnwrap(GraphKit.summarizeResult(role: "project", raw: #"{"goal_score":0.6,"evidence_ids":[],"decomposition_feedback":["Add analytics"],"reason":"No sales evidence"}"#, operation: "decomposition_review"))
        XCTAssertTrue(s.headline.contains("Decomposition alignment"))
        XCTAssertTrue(s.consequence.contains("does not measure sales"))
    }
    func testActualVersusProjectedImpact() throws {
        let s = try XCTUnwrap(GraphKit.summarizeResult(
            role: "project",
            raw: #"{"goal_score":0.05,"reason":"r","primary_goal_id":"ms","goal_impacts":[{"goal_id":"root","actual":0.05,"predicates":["A"],"evidence_ids":["e"]},{"goal_id":"ms","actual":0.5,"predicates":["B","C"],"evidence_ids":["e"]}]}"#,
            context: GraphSummaryContext(input: graphJSON(#"{"goals":[{"id":"root","title":"Root"},{"id":"ms","title":"Supply chain"}],"plan":{"projected_impact":[{"goal_id":"ms","delta":0.4}]}}"#))))
        XCTAssertTrue(s.rows.contains(.init(label: "Most moved · Supply chain", value: "actual 0.50 vs projected 0.40 · 2 predicates")))
        XCTAssertTrue(s.rows.contains(.init(label: "Root", value: "actual 0.05 · 1 predicate")))
    }

    // MARK: graphDashboard.test.ts

    private let dashboardFixture = #"{"created_at":0,"config":{"rule":{"scope":"Production"}},"evidence":[],"results":[],"assignments":[{"id":"queued","role":"execute","status":"pending","created_at":0}],"attempts":[]}"#

    func testPredicateStateNeedsFreshConsistentScopedEvidence() {
        var g = graph(dashboardFixture)
        g.evidence = [GraphEvidence(graphJSON(#"{"predicate":"paid","value":"true","scope":"Production","expires_at":2000}"#)),
                      GraphEvidence(graphJSON(#"{"predicate":"paid","value":"false","scope":"Production","expires_at":2000}"#))]
        XCTAssertEqual(g.predicateState("paid", now: 1000), "Unverified")
        g.evidence.removeLast()
        XCTAssertEqual(g.predicateState("paid", now: 1000), "Verified")
        XCTAssertEqual(g.predicateState("paid", now: 2000), "Unverified")
        g.rule.scope = "Staging"
        XCTAssertEqual(g.predicateState("paid", now: 1000), "Unverified")
    }

    func testStaleJobs() {
        var g = graph(dashboardFixture)
        XCTAssertEqual(g.staleJobs(now: 999, waitingAge: 1000), [])
        XCTAssertEqual(g.staleJobs(now: 1001, waitingAge: 1000).first?.diagnosis, "Long waiting")
        g.assignments[0].status = "running"
        g.attempts = [GraphAttempt(graphJSON(#"{"id":"t","assignment_id":"queued","status":"running","created_at":0,"deadline":500,"epoch":1}"#))]
        XCTAssertEqual(g.staleJobs(now: 1001, waitingAge: 1000).first?.diagnosis, "Past deadline")
        g.assignments[0].status = "accepted"
        g.attempts[0].status = "timeout"
        XCTAssertEqual(g.staleJobs(now: 1001, waitingAge: 1000), [])
    }

    func testExecutionStats() {
        var g = graph(dashboardFixture)
        g.attempts = [GraphAttempt(graphJSON(#"{"id":"a","assignment_id":"queued","status":"completed","created_at":0,"completed_at":1100}"#)),
                      GraphAttempt(graphJSON(#"{"id":"b","assignment_id":"queued","status":"timeout","created_at":1000,"completed_at":1400}"#)),
                      GraphAttempt(graphJSON(#"{"id":"c","assignment_id":"queued","status":"running","created_at":1200,"completed_at":null}"#))]
        let stats = g.executionStats(since: 1000, now: 2000)
        XCTAssertEqual(stats.finished.count, 2)
        XCTAssertEqual(stats.timeouts, 1)
        XCTAssertEqual(stats.buckets.reduce(0) { $0 + $1.completed + $1.timeout }, 2)
        XCTAssertEqual(stats.p95, 1100)
        XCTAssertEqual(stats.median, 750)
        XCTAssertEqual(stats.accepted, 0)
        XCTAssertEqual(GraphKit.View("candidates"), .candidates)
        XCTAssertEqual(GraphKit.View("invalid"), .home)
    }

    // MARK: graphPredictions.test.ts

    func testRankedPlans() {
        let g = graph(#"""
        {"nodes":[{"id":"start","kind":"observed","state":"active"},{"id":"actual","source_result_id":"run","state":"active"},
                  {"id":"retired","kind":"observed","state":"deactivated"},{"id":"proposed","source_result_id":"proposal","state":"active"}],
         "edges":[{"id":"a","from_id":"start","expected_score":null},{"id":"b","from_id":"actual","expected_score":0},
                  {"id":"d","from_id":"actual","expected_score":0.8},{"id":"c","from_id":"retired","expected_score":0.8},
                  {"id":"x","from_id":"proposed","expected_score":1}],
         "assignments":[{"id":"old","role":"execute","edge_id":"d","status":"accepted","created_at":1},
                        {"id":"next","role":"execute","edge_id":"d","status":"pending","created_at":2},
                        {"id":"review","role":"grade","edge_id":"b","status":"pending"},
                        {"id":"inactive","role":"execute","edge_id":"c","status":"pending"}]}
        """#)
        let plans = g.rankedPlans(observations: ["run"])
        XCTAssertEqual(plans.map(\.edge.id), ["c", "d", "b", "a"])
        XCTAssertEqual(plans.filter(\.pending).map { $0.work?.id }, ["next"])
    }

    func testExecutionGradeIncludesRepairs() {
        let g = graph(#"""
        {"assignments":[{"id":"execute","role":"execute"},{"id":"grade","role":"grade","input":"{\"execution_result_id\":\"run\"}"},
                        {"id":"repair","role":"repair","parent_id":"grade"},{"id":"other","role":"grade","input":"{\"execution_result_id\":\"elsewhere\"}"}],
         "attempts":[{"id":"execute","assignment_id":"execute","agent_id":"execute"},{"id":"grade","assignment_id":"grade","agent_id":"grade"},
                     {"id":"repair","assignment_id":"repair","agent_id":"repair"},{"id":"other","assignment_id":"other","agent_id":"other"}],
         "results":[{"id":"run","attempt_id":"execute","status":"accepted"},
                    {"attempt_id":"grade","status":"accepted","accepted_at":1,"parsed":"{\"local_score\":1}"},
                    {"attempt_id":"repair","status":"accepted","accepted_at":2,"parsed":"{\"local_score\":0,\"reason\":\"No evidence\"}"},
                    {"attempt_id":"grade","status":"review","created_at":3,"parsed":"{\"local_score\":1}"},
                    {"attempt_id":"other","status":"accepted","accepted_at":4,"parsed":"{\"local_score\":1}"}]}
        """#)
        XCTAssertEqual(g.executionGrade(g.assignments[0]), GraphExecutionGrade(agentID: "repair", localScore: 0, reason: "No evidence"))
    }

    // MARK: graphNodeHistory.test.ts

    func testNodeHistoryKeepsRecordedOrder() {
        let node = GraphNode(graphJSON(#"{"id":"observed","source_result_id":"exec","created_at":10,"state_history":[{"id":1,"state":"active","created_at":10,"reason":null},{"id":3,"state":"deactivated","created_at":30,"reason":"expired"},{"id":4,"state":"active","created_at":30,"reason":"restored"}]}"#))
        var g = graph(#"""
        {"assignments":[{"id":"project","node_id":"plan-target","role":"project","created_at":20,"input":"{\"execution_result_id\":\"exec\"}"},
                        {"id":"unrelated","node_id":"other","role":"project","created_at":22,"input":"{\"execution_result_id\":\"other\"}"}],
         "attempts":[{"id":"attempt","assignment_id":"source","task_id":"task"}],
         "results":[{"id":"exec","attempt_id":"attempt"}]}
        """#)
        g.nodes = [node]
        let history = g.nodeHistory(node)
        XCTAssertEqual(history.map(\.title), ["Created · active", "Queued · project", "active → deactivated", "deactivated → active"])
        XCTAssertEqual(history.map(\.at), [10, 20, 30, 30])
        XCTAssertEqual(history[0].taskID, "task")
        XCTAssertEqual(history[2].detail, "expired")
        XCTAssertEqual(history[3].detail, "restored")
    }

    // MARK: graphAttention.test.ts

    private let attentionFixture = #"""
    {"nodes":[{"id":"goal","kind":"goal"},{"id":"target","kind":"outcome"},{"id":"observed","kind":"outcome","source_result_id":"blocked-result"}],
     "edges":[{"id":"edge","to_id":"target"}],
     "assignments":[{"id":"a","role":"execute","node_id":"target","edge_id":"edge","status":"blocked"}],
     "attempts":[{"id":"attempt","assignment_id":"a","task_id":"inbox-task","created_at":1,"epoch":1,"status":"completed"}],
     "results":[{"id":"blocked-result","attempt_id":"attempt"}]}
    """#

    func testAttentionHighlightsTargetAndOutcome() {
        let attention = graph(attentionFixture).attention()
        for node in ["target", "observed"] {
            XCTAssertEqual(attention.nodes[node]?.first?.kind, .reply)
            XCTAssertEqual(attention.nodes[node]?.first?.taskID, "inbox-task")
        }
        XCTAssertEqual(attention.edges["edge"]?.first?.kind, .reply)
    }
    func testAttentionShowsOneRecoveryItem() {
        var g = graph(attentionFixture)
        g.assignments = [GraphAssignment(graphJSON(#"{"id":"a","role":"execute","node_id":"target","edge_id":"edge","status":"restoring"}"#)),
                         GraphAssignment(graphJSON(#"{"id":"u","role":"undo","parent_id":"a","node_id":"undo-node","edge_id":"edge","status":"reconciling"}"#))]
        let items = g.attention().edges["edge"]
        XCTAssertEqual(items?.count, 1)
        XCTAssertEqual(items?.first?.assignmentID, "u")
        XCTAssertEqual(items?.first?.kind, .recovering)
    }
    func testAttentionClearsAfterContinuation() {
        var g = graph(attentionFixture)
        g.assignments[0].status = "continuation"
        XCTAssertTrue(g.attention().nodes.isEmpty)
    }
    func testAttentionNotWhileRepairOwnsRecovery() {
        var g = graph(attentionFixture)
        g.waiting = ["a": GraphWaiting(graphJSON(#"{"code":"recovery","message":"Format repair in progress.","action":"view","task_id":"inbox-task","request_title":null}"#))]
        XCTAssertTrue(g.attention().nodes.isEmpty)
    }
    func testAttentionWaitingInputAndReviews() {
        var g = graph(attentionFixture)
        g.assignments[0].status = "running"
        g.attempts[0].status = "running"
        g.attempts[0].taskStatus = "waiting_input"
        XCTAssertEqual(g.attention().nodes["target"]?.first?.kind, .reply)
        var newer = g.attempts[0]
        newer.id = "new"; newer.taskID = "latest-task"; newer.epoch = 2; newer.taskStatus = "running"
        g.attempts.append(newer)
        XCTAssertTrue(g.attention().nodes.isEmpty)
        g.assignments[0].status = "review"
        XCTAssertEqual(g.attention().nodes["target"]?.first?.kind, .review)
        XCTAssertEqual(g.attention().nodes["target"]?.first?.taskID, "latest-task")
    }

    // MARK: graphProjection.test.ts

    private let projectionFixture = #"""
    {"nodes":[{"id":"start","kind":"observed"},{"id":"candidate","kind":"outcome","source_result_id":"merge"},
              {"id":"observed","kind":"outcome","source_result_id":"execution"},{"id":"other","kind":"outcome","source_result_id":"other-execution"}],
     "edges":[{"id":"edge","from_id":"start","to_id":"candidate"}],
     "assignments":[{"id":"execute","role":"execute","node_id":"candidate","edge_id":"edge","input":"{}"},
                    {"id":"other-execute","role":"execute","node_id":"other","input":"{}"},
                    {"id":"grade","role":"grade","input":"{\"execution_result_id\":\"execution\"}"},
                    {"id":"project","role":"project","input":"{\"execution_result_id\":\"execution\"}"}],
     "attempts":[{"id":"execute-attempt","assignment_id":"execute"},{"id":"other-attempt","assignment_id":"other-execute"},
                 {"id":"grade-attempt","assignment_id":"grade"},{"id":"project-attempt","assignment_id":"project"}],
     "results":[{"id":"execution","attempt_id":"execute-attempt","status":"accepted","accepted_at":1,"created_at":1},
                {"id":"other-execution","attempt_id":"other-attempt","status":"accepted","accepted_at":2,"created_at":2},
                {"id":"grade","attempt_id":"grade-attempt","status":"accepted","accepted_at":3,"created_at":3,"parsed":"{\"local_score\":1}"},
                {"id":"projection","attempt_id":"project-attempt","status":"accepted","accepted_at":4,"created_at":4,
                 "parsed":"{\"goal_score\":0.7,\"reason\":\"Supports the goal\",\"evidence_ids\":[\"proof\"]}"}]}
    """#

    func testProjectionForObservedAndCandidate() {
        let g = graph(projectionFixture)
        for id in ["observed", "candidate"] {
            let p = g.goalProjection(id)
            XCTAssertEqual(p.score, 0.7); XCTAssertTrue(p.evaluated)
            XCTAssertEqual(p.executionResultID, "execution"); XCTAssertEqual(p.resultID, "projection"); XCTAssertEqual(p.evidenceIDs, ["proof"])
        }
        XCTAssertFalse(g.goalProjection("other").evaluated)
        XCTAssertFalse(g.goalProjection("start").evaluated)
    }
    func testProjectionPerGoalIncludingZero() {
        var g = graph(projectionFixture)
        g.assignments[0].input = #"{"plan":{"projected_impact":[{"goal_id":"ms","delta":0.4}]}}"#
        g.results[3].parsed = #"{"goal_score":0.7,"goal_impacts":[{"goal_id":"ms","actual":0}]}"#
        let p = g.goalProjection("observed")
        XCTAssertTrue(p.linkScores(goalID: "ms", kind: "milestone") == (0.4, 0))
        XCTAssertTrue(p.linkScores(goalID: "root", kind: "goal") == (nil, 0.7))
        XCTAssertTrue(p.linkScores(goalID: "other", kind: "milestone") == (nil, nil))
        g.results = []
        XCTAssertTrue(g.goalProjection("candidate").linkScores(goalID: "ms", kind: "milestone") == (0.4, nil))
    }
    func testProjectionNeverUsesPendingOrRejected() {
        var g = graph(projectionFixture)
        g.results[3].status = "review"
        XCTAssertNil(g.goalProjection("observed").score)
        XCTAssertFalse(g.goalProjection("observed").evaluated)
        g.results[3].status = "rejected"
        XCTAssertFalse(g.goalProjection("observed").evaluated)
    }
    func testNewerUnknownRegradeReplacesScore() {
        var g = graph(projectionFixture)
        var regrade = g.results[3]
        regrade.id = "regrade"; regrade.createdAt = 10; regrade.acceptedAt = 10
        regrade.parsed = #"{"goal_score":null,"reason":"Evidence uncertain","evidence_ids":[]}"#
        g.results.append(regrade)
        let p = g.goalProjection("observed")
        XCTAssertNil(p.score); XCTAssertTrue(p.evaluated); XCTAssertEqual(p.resultID, "regrade"); XCTAssertEqual(p.reason, "Evidence uncertain")
    }
    func testRepairOfExecuteCountsAsExecution() {
        var g = graph(projectionFixture)
        g.assignments.append(GraphAssignment(graphJSON(#"{"id":"repair","role":"repair","parent_id":"execute","input":"{}"}"#)))
        g.attempts.append(GraphAttempt(graphJSON(#"{"id":"repair-attempt","assignment_id":"repair"}"#)))
        g.results.append(GraphResult(graphJSON(#"{"id":"repaired","attempt_id":"repair-attempt","status":"accepted","accepted_at":5,"created_at":5}"#)))
        g.nodes.append(GraphNode(graphJSON(#"{"id":"repaired-node","kind":"outcome","source_result_id":"repaired"}"#)))
        g.assignments[3].input = #"{"execution_result_id":"repaired"}"#
        let p = g.goalProjection("repaired-node")
        XCTAssertTrue(p.evaluated); XCTAssertEqual(p.executionResultID, "repaired")
    }

    func testHelpCoversEveryPolicyField() {
        for key in GraphPolicy.numberKeys + ["title", "description", "body", "start_state", "predicates", "rule", "scope", "agents", "decomposer", "grader", "fallback", "review"] {
            XCTAssertNotNil(GraphHelp.entry(key), key)
        }
    }
}
