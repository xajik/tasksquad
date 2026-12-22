---
title: Sessions and results
description: How an assignment becomes an inbox task, an agent session and a validated result.
order: 13
---

Each attempt creates an inbox task for one agent. When the daemon opens a session, Graph checks the agent, attempt and deadline.

1. **Instructions.** A team’s `tsq-graph-<role>` skill takes precedence over the default. The first assignment for an agent on a graph requests repository preparation unless its role is `grade` or `project`.
2. **Result.** The agent returns structured YAML. Graph checks it against the role’s schema before [acceptance](/docs/graph/agents). Invalid replies can trigger [repair](/docs/graph/recovery).
3. **Session close.** A supporting daemon can run learning and memory steps after posting an execute, undo or continue result. The agent may still be busy.

The dashboard shows how many slots the daemon reports as busy, how many are wrapping up and how many still need shutdown confirmation. A slot becomes available when the daemon stops reporting the task. A missed Stop hook can delay cleanup for up to 60 minutes by default. To change the limit for the entire cleanup sequence, set `cleanup_timeout_seconds` in the `[server]` section of `~/.tasksquad/config.toml` and restart the daemon. The default is `3600`.

If the daemon misses the pickup deadline, maintenance expires the attempt and retries it when the retry budget allows. Once a session opens, the full job deadline applies.

Graph ignores duplicate delivery for the same attempt. Late results and results from superseded attempts are marked stale.

[Back to Graph](/docs/graph)
