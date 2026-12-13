---
title: Execution
description: How Graph handles execution results, review and undo.
order: 2
---

**execute** runs a reviewed action and reports **complete**, **blocked** or **failed**. An agent can report **complete** without supplying evidence.

For manual review, an owner or maintainer selects **Review in inbox**. Rejecting a result blocks the step without undoing the action.

Accepting a **failed** result queues **undo**. Graph marks the action restored only if the agent reports success and unexpired evidence confirms every restoration check.

[Back to Graph](/docs/graph)
