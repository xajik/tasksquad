-- Records which agent (and which of its tasks) authored a note, skill or memory
-- entry when it was created from inside a session via the daemon's /agent/* routes.
-- NULL means a human authored it (or it predates this migration).
ALTER TABLE notes ADD COLUMN agent_id TEXT REFERENCES agents(id);
ALTER TABLE notes ADD COLUMN task_id TEXT;
ALTER TABLE skills ADD COLUMN agent_id TEXT REFERENCES agents(id);
ALTER TABLE skills ADD COLUMN task_id TEXT;
ALTER TABLE memory ADD COLUMN task_id TEXT;
