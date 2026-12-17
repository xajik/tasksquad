-- A reservation lives on the agent so it can be claimed with a single conditional write.
ALTER TABLE agents ADD COLUMN sandbox_id TEXT;
ALTER TABLE agents ADD COLUMN sandbox_owner TEXT;
ALTER TABLE agents ADD COLUMN sandbox_hash TEXT;
ALTER TABLE agents ADD COLUMN sandbox_seen INTEGER;
CREATE UNIQUE INDEX agents_sandbox_id ON agents(sandbox_id) WHERE sandbox_id IS NOT NULL;
CREATE UNIQUE INDEX agents_sandbox_hash ON agents(sandbox_hash) WHERE sandbox_hash IS NOT NULL;
