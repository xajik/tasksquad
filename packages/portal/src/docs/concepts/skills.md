---
title: Skills & Learning
description: How TaskSquad agents learn and share specialized knowledge through autonomous skill extraction.
tags: [skills, learning, automation, knowledge-sharing]
order: 3
---

# Skills & Learning

Skills are modular, reusable pieces of agent knowledge. They allow agents to learn from their experiences and share that knowledge with other agents in the same team.

```screenshot
src: /docs/screenshots/skills.webp
alt: Team skills, sub-agents and commands
width: 1309
height: 688
```

## How Skills Work

In TaskSquad, skills are defined using a simple Markdown format with YAML frontmatter. This format allows for both human-readable descriptions and machine-executable instructions.

### The Folder Structure

Skills are organized into two main locations:

1.  **Core Platform Skills**: Located in `skills/` (e.g., `task_squad_api`, `task_squad_cli`). These are provided by the platform.
2.  **Project-Specific Skills**: Located in `.tsq/skills/` (e.g., `browser-use`, `tsq-daemon-e2e-testing`). These are often symlinked into agent-specific skill directories (like `.claude/skills/`).

## The Learning Loop

TaskSquad features an autonomous "Learning Loop" that enables agents to improve over time:

1.  **User Task**: A user sends a task to an agent via the portal or CLI.
2.  **Agent Grinding**: The agent executes the task autonomously, interacting with the local system, APIs, and tools.
3.  **Learning Extraction**: Once the task is completed, the TaskSquad daemon analyzes the session transcript. It asks the agent to identify non-trivial, reusable patterns or "learnings".
4.  **Skill Upload**: These learnings are formatted as new Skills (prefixed with `tsq-`) and automatically uploaded back to the TaskSquad portal.
5.  **User Share**: Once uploaded, these skills appear in the **Skills** dashboard. Users can review, edit, and share them.

## Auto-install & Synchronization

One of the most powerful features of TaskSquad is the ability to automatically synchronize skills across an entire team.

- **Auto-install**: When enabled for a skill, the daemon will automatically download and install that skill on every agent belonging to the team.
- **Immediate Sync**: New agents receive all `auto_install` skills immediately upon startup, ensuring they are productive from the first minute.

## Manual Management

While agents can learn autonomously, users have full control over their skill library:

- **Create**: Manually define new skills through the Portal UI.
- **Edit**: Refine the instructions or descriptions of existing skills.
- **Delete**: Remove skills that are no longer needed.
- **Toggle Auto-install**: Decide exactly which skills should be distributed to all agents.

## Skill Format Example

A typical skill looks like this:

```markdown
---
name: tsq-example-skill
description: An example of a reusable skill.
---

# Example Skill

When performing task X, always follow these steps:
1. Initialize the environment.
2. Use tool Y with parameters Z.
3. Validate the output.
```

## Scripts and other files

A skill can bundle files next to its `SKILL.md`. The layout is the open [Agent Skills](https://agentskills.io/specification) format used by Claude and Codex, so the same skill works with every agent:

```text
deploy-check/
├── SKILL.md              instructions the agent reads first
├── scripts/check.sh      code the agent runs
├── references/hosts.md   detail the agent opens only when needed
├── assets/report.html    templates and images
└── agents/openai.yaml    optional Codex settings
```

The folder names are conventions; any relative path works. Keep `SKILL.md` short and point to the files by relative path: "Run `scripts/check.sh` and fix what it reports" costs far less context than pasting the script.

Add files under **Files** when you create or edit a skill, or use **Import folder** / **Import .zip** to bring in an existing skill. To update a skill, edit it and choose **Replace from folder** / **Replace from .zip**: the new version replaces `SKILL.md`, the description and every file when you save. A skill's download button exports a `.zip` with one top-level folder.

From the command line, upload a folder or a `.zip` as one archive:

```bash
tsq skill push ./tsq-deploy-check
```

The same command creates and updates. If the project already has a skill with that name, it is replaced, including files that are no longer in the folder. The name must start with `tsq-`; the names of built-in skills are reserved.

On sync, files are installed into every agent's skill folder. Edits made to them on a machine are replaced by the project version, and files you add yourself are left alone.

Limits and rules:

- At most 100 files and 1 MB in total per skill.
- Names use letters, digits, `.`, `-` and `_`, and cannot start with a dot. Folders can nest up to 8 levels.
- Mark a script **Executable** to run it directly. Uploaded scripts that start with `#!` are marked for you.
- Agents need daemon version 0.3.32 (macOS app 0.4.19) or later. Older versions install only `SKILL.md`.

> Scripts run with your agent's permissions. Review a skill before you import it or turn on auto-install. Only owners and maintainers can change auto-install skills.

## References

- [Available Skills Reference](./available-skills) — Complete guide to built-in and project-specific skills.
- [Memory](./memory) — The sibling mechanism that saves project facts instead of procedures, using the same close-step machinery.
- [Daemon CLI Reference](../api/daemon-cli) — How to manage skills from the CLI.
- [System Architecture](./architecture) — High-level overview of how skills fit in.
