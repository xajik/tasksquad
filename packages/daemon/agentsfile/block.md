<!-- BEGIN TASKSQUAD (managed by tsq; edits inside this block are replaced) -->
## TaskSquad CLI (`tsq`)

When you run as a TaskSquad agent, use these commands to work with your project. Inside a task session they authenticate automatically through `TSQ_AGENT_TOKEN`. Never print or copy that token, and never pass an agent or project ID.

- `tsq note create --title <text> [--tags a,b] [--file <path>]`: save a note to the project. Reads stdin without `--file`.
- `tsq note list [--query <text>] [--limit N]` and `tsq note get <note-id>`: read project notes.
- `tsq skill list` and `tsq skill get <name>`: read project skills.
- `tsq skill push --name tsq-<name> --description <text> [--file <path>]`: save a reusable skill. List skills first and update an existing one instead of adding a near-duplicate.
- `tsq memory search <query>`: search local and project memory before starting work.
- `tsq memory push --scope local|global --category <personal|preferences|structure|architecture|events> --title <text> [--tags a,b] --file <path>`: save a durable fact. `global` shares it with the project; `local` keeps it in this directory.
- `tsq kb search <query>`: search the knowledge base in `tsq/kb/`, if this project has one.
- `tsq send-image --task "$TSQ_TASK_ID" <path> [--caption <text>]`: attach an image to your reply.

Never put credentials or personal data in notes, skills or memory.
<!-- END TASKSQUAD -->
