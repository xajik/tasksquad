-- Heartbeats run two statements per agent that find the agent's closed sessions
-- (daemon.ts reconcile: agent_state reset, graph_attempts termination). Without
-- this index each one scanned every session: ~124M rows read a day.
CREATE INDEX IF NOT EXISTS sessions_agent_closed ON sessions(agent_id, closed_at);
