-- One sandbox can run several agents: they share its device ID and credential.
DROP INDEX agents_sandbox_id;
DROP INDEX agents_sandbox_hash;
CREATE INDEX agents_sandbox_id ON agents(sandbox_id) WHERE sandbox_id IS NOT NULL;
CREATE INDEX agents_sandbox_hash ON agents(sandbox_hash) WHERE sandbox_hash IS NOT NULL;
