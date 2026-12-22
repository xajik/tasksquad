-- Deduplicate daemon-reported tasks with open sessions and reservations by task ID.
ALTER TABLE graph_agent_capabilities ADD COLUMN active_tasks TEXT NOT NULL DEFAULT '[]';

-- Session open and timeout run in separate D1 batches. Abort the losing batch,
-- including its task, reservation and budget changes.
CREATE TRIGGER graph_claim_pending BEFORE INSERT ON graph_run_claims
WHEN NOT EXISTS (SELECT 1 FROM graph_attempts WHERE task_id=NEW.task_id AND status='pending' AND session_id IS NULL)
BEGIN SELECT RAISE(ABORT,'agent capacity or task changed'); END;

CREATE TRIGGER graph_timeout_guard BEFORE UPDATE OF status ON graph_attempts
WHEN NEW.status='timeout' AND NEW.completed_at IS NOT NULL AND
 (OLD.status NOT IN ('pending','running') OR (OLD.status='running' AND OLD.deadline>NEW.completed_at))
BEGIN SELECT RAISE(ABORT,'graph attempt changed during timeout'); END;
