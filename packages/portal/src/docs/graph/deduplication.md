---
title: Deduplication
description: How Graph recognizes repeated milestones and actions before execution.
order: 10
---

Graph checks actions during planning and again at merge. Renaming an action can still match an earlier one.

- **Actions** share a fingerprint when their source node, resource versions and normalized effects match. If effects are empty, Graph compares steps instead.
- **Similarity** can also flag duplicates with the same source and resources. The threshold is 0.65 for token overlap across the title, effects and steps, or 0.93 for semantic similarity when available.
- **Milestones** are compared with active siblings. Automatic matches require 0.90 title overlap or 0.93 semantic similarity.

Merge reviewers receive recent action history and up to five near matches. A different action can lead to an existing outcome.

If a source already has three pending or uncertain proposals, Graph rejects new actions from it. **Run** also cancels matching unstarted duplicates and preserves started attempts.

[Back to Graph](/docs/graph)
