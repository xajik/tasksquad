-- Last run of each hourly graph maintenance job, so the UI can show when it ran and what it did.
ALTER TABLE graph_maintenance ADD COLUMN last_run_at INTEGER;
ALTER TABLE graph_maintenance ADD COLUMN last_outcome TEXT;
ALTER TABLE graph_maintenance ADD COLUMN last_trigger TEXT;
