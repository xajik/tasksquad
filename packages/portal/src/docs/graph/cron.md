---
title: Scheduled jobs and cron
description: Check the four Graph maintenance jobs, their schedules and why a run was skipped.
order: 12
---

Open **Activity → Scheduled jobs** for the last outcome and next run. Owners and maintainers can select **Run now**. A manual run still checks whether work is needed.

| Job | What happens |
| --- | --- |
| Review goals | Compares milestones and fresh evidence with the goal. Skips an unchanged review or one already in progress. |
| Review tasks | When idle, asks the planner for alternatives to deactivated paths, including prior results. |
| Expire stale work | Expires pending plan, merge and execute assignments past their TTL. Skips cleanup while work is blocked, in error or reconciling. |
| Check timeouts | Reports overdue attempts. An interrupted execution or undo session can require [reconciliation](/docs/graph/recovery). |

Both reviews require a running graph. All four jobs are initially due after one [maintenance interval](/docs/graph/limits). After that, **Check timeouts** reschedules after 30 seconds. The others keep the configured interval.

An hourly cron wakes each team’s coordinator. The coordinator schedules its next alarm 30 seconds after each pass. Every maintenance pass checks deadlines, even before the next recorded timeout run.

[Back to Graph](/docs/graph)
