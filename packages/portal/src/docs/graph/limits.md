---
title: Limits and retries
description: Graph defaults for concurrency, attempt budgets, declared costs and time limits.
order: 9
---

Open **Settings → Budgets, retries and maintenance** to change these defaults.

| Limit | Default | What it controls |
| --- | --- | --- |
| Attempts per assignment | 3 | Includes the first try. Eligible retries use a delay. |
| Total attempt budget | 100 | Counts dispatched attempts. Undo and reconciliation can still start after exhaustion. |
| Planning attempt budget | 20 | Additional cap on decompose, plan and merge attempts. |
| Declared execution cost limit | 100 | Cumulative cost declared by plans at dispatch. |
| Reserved recovery cost limit | 25 | Recovery cost that executions can reserve at once. |
| Job deadline | 30 min | Time allowed after the session starts. Pickup has a separate limit of 15 minutes or the job deadline, whichever is shorter. |
| Candidate TTL | 24 h | Age from the assignment’s availability time before [cleanup](/docs/graph/cron) can expire it. |
| Maintenance interval | 60 min | Frequency of goal review, task review and cleanup. |
| Evidence freshness | 24 h | Maximum lifetime from observation to expiry. |

Node and edge titles and descriptions must each be under 200 characters. Graph sends a reply that breaks this rule back to the agent to repair.

The default is one **Execution slot** and a **Necessity threshold** of 0.5 for new milestones.

[Back to Graph](/docs/graph)
