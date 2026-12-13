---
title: Queues and priority
description: Why a candidate runs next or waits for an agent, a review or a budget.
order: 11
---

Open **Candidates** and select a heatmap cell to see the weight and why work is waiting.

- **Review queue** processes grading, projection and continuation one at a time, in queue order. The scheduler considers undo and reconciliation first.
- **Execution queue** normally tries the highest weight first. Every fifth execution allocation tries the lowest first. Weight uses grades, evidence count and evaluation age.
- **Eligibility** still depends on available agents, execution slots, [budgets](/docs/graph/limits) and retry delays. Dispatch reserves agent capacity. Execution and undo need an agent that reported Graph support in the last five minutes.

If the last three accepted executions all reported **blocked**, new executions wait until 30 minutes after the latest one. Check for a shared blocker such as missing access.

[Back to Graph](/docs/graph)
