---
title: Nodes and resources
description: Read the Graph canvas, inspect actions and understand resource visibility.
order: 6
---

In **Home**, select a node for its history or an edge for its action plan.

- **Goal and milestone nodes** guide planning. The observed start records your baseline.
- **Action edges** connect an observation to a proposed outcome. Graph records the actual outcome separately when it accepts a result. An undo records whether restoration succeeded.
- **Titles and descriptions** label every node and edge. Each is required and under 200 characters, so it fits the canvas preview. An action's title also names the path an agent works on: its inbox task reads `[Graph · <graph>] execute: <action>`, and the step opens with `Path: <goal> › <milestone> › <action>`.
- **Tags and resources** add context to nodes. Search matches node tags and text in nodes, edges and resources.

Under **Resources**, choose **Add resource** or attach an existing version to a node. Graph supplies **Execution context** resources to executors. **Private planning** excludes a resource from that list, but team members can still find it in Graph.

Evidence must cite a resource version supplied in the plan. Graph creates an initial evidence source for your scope.

## Search

Search can add semantic matches when available. **Settings → Rebuild search index** requests a refresh. Graph queues snapshots and index updates in the background, so search results can lag behind edits.

[Back to Graph](/docs/graph)
