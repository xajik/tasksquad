---
title: Run controls
description: Start, pause, configure, close or clone a graph.
order: 7
---

Owners and maintainers control runs.

- **Run** starts a draft or resumes a paused graph. The first run queues goal decomposition.
- **Pause** stops new planning steps and actions from starting. Active attempts, grading, undo and recovery can continue. **Pause refresh** only pauses dashboard polling.
- **Settings → Save revision** requires a paused or draft graph. Resolve outstanding assignments before changing agents or review mode. Budget limits can change while work is pending.
- **Settings → Close graph** is permanent. Running actions may still need [reconciliation](/docs/graph/recovery).

Clone a closed graph from the list. Both options copy the goal, baseline, settings and success rule. **Clone with nodes** also copies nodes, actions, plans, resources and tags. Results, evidence and run history stay with the original.

[Back to Graph](/docs/graph)
