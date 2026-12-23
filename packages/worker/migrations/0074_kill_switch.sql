-- Kill switches. While one is on, every daemon it covers closes its tmux sessions
-- and quits on its next heartbeat, and gets no work. See src/routes/kill-switch.ts.
ALTER TABLE users ADD COLUMN kill_switch INTEGER NOT NULL DEFAULT 0;
ALTER TABLE teams ADD COLUMN kill_switch INTEGER NOT NULL DEFAULT 0;
ALTER TABLE agents ADD COLUMN kill_switch INTEGER NOT NULL DEFAULT 0;
