---
title: Agents and review
description: Choose agents and decide how Graph accepts results.
order: 8
---

The decomposition agent proposes milestones. Execution agents handle planning, merge review, actions and undo. The grader handles grading, projection, continuation and reconciliation. Graph can try an eligible fallback agent. One agent can execute actions and grade its own work. We recommend a separate grader for independent review.

## Result acceptance

| Mode | When Graph applies a result |
| --- | --- |
| Require review (default) | An owner or maintainer accepts each result in the Inbox. |
| Automatic | Graph applies valid results automatically. |
| 50% quality | Execution requires a local score of at least 0.5. Lower or unknown scores cause rejection. Other valid results apply automatically. |
| YOLO | Graph accepts valid results automatically and instructs agents to proceed within scope without asking permission. Owner replies are disabled. |

With manual review, check the plan before accepting the merge result. Accepting it can queue execution.

[Back to Graph](/docs/graph)
