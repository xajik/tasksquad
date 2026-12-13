---
title: Recovery
description: How Graph handles blocked steps, interrupted actions and invalid replies.
order: 4
---

When **Answer in inbox** is available, an owner or maintainer can reply or fill in an approval form. **continue** checks whether to resume, restart or stay blocked. It can also send an execution back to planning.

If an execution or undo session times out, **reconcile** checks what changed and whether undo is needed.

**repair** asks the agent to correct an invalid result without repeating the action.

## Inbox actions

- **Fail & retry** replaces a blocked or failed planning step.
- **Retry review** retries grading. **Cancel review** ends it without a passing score. Cancelling a pending 50% acceptance check rejects the execution result.
- **Dismiss out-of-date steps** clears eligible stale steps and repair errors.
- **Abandon** cancels the step and related work. Its path can be deactivated. Any changes remain unverified.

In [YOLO mode](/docs/graph/agents), Graph can abandon stranded steps automatically and [plan alternatives](/docs/graph/cron).

[Back to Graph](/docs/graph)
