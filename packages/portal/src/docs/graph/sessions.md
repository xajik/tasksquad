---
title: Sessions and results
description: How an assignment becomes an inbox task, an agent session and a validated result.
order: 13
---

Each attempt creates an inbox task for one agent. When the daemon opens a session, Graph checks the agent, attempt and deadline.

1. **Instructions.** A team’s `tsq-graph-<role>` skill takes precedence over the default. The first assignment for an agent on a graph requests repository preparation unless its role is `grade` or `project`.
2. **Result.** The agent returns structured YAML. Graph checks it against the role’s schema before [acceptance](/docs/graph/agents). Invalid replies can trigger [repair](/docs/graph/recovery).
3. **Session close.** A supporting daemon can run learning and memory steps after posting an execute, undo or continue result. The agent may still be busy.

Graph ignores duplicate delivery for the same attempt. Late results and results from superseded attempts are marked stale.

[Back to Graph](/docs/graph)
