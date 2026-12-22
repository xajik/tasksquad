---
title: Reports
description: Turn on scheduled progress reports and read them in the Reports tab.
order: 14
---

A reporting agent can write a progress report on a schedule. Each report reads the goals, the observed and proposed states, unexpired evidence and the results accepted since the previous report. It then says what changed since that report. Reports are off by default.

Turn them on when you create a graph, or later in **Graph settings → Reports**. Changing report settings needs no pause and creates no configuration revision.

| Setting | Default | Range |
| --- | --- | --- |
| Write progress reports | Off | On or off |
| Cadence | 1 day | 30 minutes to 90 days |
| Reporting agent | The grading agent | Any agent in the project |

Reports run only while the graph is running. A report that comes due on a paused graph runs as soon as the graph resumes. When nothing changed since the last report (same goals, states, evidence and results), the run is skipped and the tab shows **No changes since last report**. **Generate now** writes a report right away, even if nothing changed.

A report is **report** work. It only reads the graph and never changes it, so it is accepted without review in every [acceptance mode](/docs/graph/agents). It doesn't count against the [attempt budgets](/docs/graph/limits). If a report fails after its retries, Graph closes it and the next one runs on schedule.

The **Reports** tab lists every report, newest first. Each card shows the overall status, the summary and, when expanded, progress per goal, changes, risks, next steps and the full write-up.

[Back to Graph](/docs/graph)
