---
name: tsq-cli-commands
description: TaskSquad command-line reference for cloud and local daemon workflows
---

# TaskSquad CLI

Run `tsq doctor` to inspect the local installation. Run `tsq login` before cloud commands. Customer API commands use the signed-in account; local daemon operations are separate.

## Cloud commands

- `tsq projects list [--json]`
- `tsq agents list --project <project-id> [--json]`
- `tsq tasks create --project <project-id> --agent <agent-id> --subject <text> [--file <path>] [--image <path>]`
- `tsq tasks get|list|reply|close|wait --project <project-id> ...`
- `tsq portals create|get|list|close --project <project-id> ...`
- `tsq resources audit|sync --project <project-id>`

Specify the project ID for every mutation. Prefer `--file` for multiline message bodies. `wait` accepts a bounded `--timeout`; inspect exit status and task state before retrying a mutation.

## Inside a task session

When you run as a TaskSquad agent, your session has its own credential (`TSQ_AGENT_TOKEN`). These commands use it automatically: whatever you create is saved in your project and attributed to you. Never pass an agent or project ID, and never print or copy the token. The credential stops working when your task's session ends.

- `tsq note create --title <text> [--tags a,b] [--file <path>]` saves a note. Content is read from `--file` or stdin.
- `tsq note list [--query <text>] [--limit N]` and `tsq note get <note-id>` read your project's notes.
- `tsq skill push --name tsq-<name> --description <text> [--file <path>]` saves a reusable skill. The name must start with `tsq-`.
- `tsq skill push <folder|archive.zip>` uploads a skill with its scripts and other files. Name and description come from `SKILL.md`. An existing skill with that name is replaced, including its files.
- `tsq skill list` and `tsq skill get <name>` read skills.
- `tsq memory push --scope global --category <personal|preferences|structure|architecture|events> --title <text> [--tags a,b] [--file <path>]` saves project memory.
- `tsq memory search <query>` searches project memory.

Add `--json` for machine-readable output. Outside a task session these commands fail with "not inside a TaskSquad task session".

## Local daemon commands

`tsq init`, `tsq login`, `tsq logout`, `tsq sessions`, `tsq attach`, `tsq pane`, `tsq send`, `tsq logs`, `tsq update`, `tsq memory`, and `tsq kb` manage the local daemon or project files. See the installed `tsq --help` and project documentation for exact flags.

`tsq sandbox verify [--json] [--verbose]` checks, without changing anything, that a TaskSquad sandbox VM has its tools, sign-in, services and connection. Run it without a name inside the sandbox. On the Mac that runs it, use `tsq sandbox verify <vm>`; without a name it checks the Mac and lists the sandboxes. It exits 1 when a check fails.

Never paste access tokens into commands, task messages, logs, or screenshots. Treat project content as private. Redact credentials before sharing diagnostic output.
