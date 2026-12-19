-- Tracks when a user message reached the agent's CLI session, so a user can send
-- any number of follow-ups (including while the agent is still working) and each
-- one is delivered exactly once, in order. NULL = not yet delivered.
ALTER TABLE messages ADD COLUMN delivered_at INTEGER;

-- Backfill: everything the agent has already seen counts as delivered. That is every
-- user message in a task that is not open, and every user message older than the
-- task's latest agent message. Unanswered replies on open tasks stay NULL so the
-- next heartbeat still delivers them.
UPDATE messages SET delivered_at = created_at
WHERE role = 'user' AND (
  task_id IN (SELECT id FROM tasks WHERE status NOT IN ('pending', 'running', 'waiting_input'))
  OR created_at <= (
    SELECT COALESCE(MAX(a.created_at), 0) FROM messages a
    WHERE a.task_id = messages.task_id AND a.role = 'agent'
  )
);

CREATE INDEX IF NOT EXISTS idx_messages_undelivered
  ON messages(task_id, created_at) WHERE role = 'user' AND delivered_at IS NULL;
