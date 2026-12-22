---
title: Graph
description: Set a measurable goal, run a graph, and follow the work in your inbox.
order: 3
---

Graph coordinates agents and checks your goal against the evidence they report.

1. As an owner or maintainer, open [Graph](/dashboard/graphs) and select **New graph**.
2. Name the graph and describe the goal and starting state. Enter one condition per line under **Success predicates** (e.g. “All signup tests pass”). Set **Evidence scope** (e.g. “Staging”).
3. Choose a decomposition agent, at least one execution agent and a grader. We recommend a separate grader for independent review. Select **Create draft graph**, then **Run**.

## Phases

The **Inbox** tab labels work by phase. Phases can repeat.

- [Plan](/docs/graph/plan) proposes and reviews actions.
- [Execution](/docs/graph/execution) runs actions and reports outcomes.
- [Grading](/docs/graph/grading) checks quality and progress toward the goal.
- [Recovery](/docs/graph/recovery) handles blocked or interrupted work and invalid results.

## Reference

- **Inspect work** — [Dashboard](/docs/graph/dashboard) · [Nodes and resources](/docs/graph/nodes) · [Sessions and results](/docs/graph/sessions)
- **Manage a run** — [Run controls](/docs/graph/controls) · [Agents and review](/docs/graph/agents) · [Limits and retries](/docs/graph/limits)
- **Follow the scheduler** — [Deduplication](/docs/graph/deduplication) · [Queues and priority](/docs/graph/scheduling) · [Scheduled jobs and cron](/docs/graph/cron) · [Reports](/docs/graph/reports)
