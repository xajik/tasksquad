-- Graph reports: an optional agent that reviews a running graph on a user-set cadence and writes a report.
-- Settings live outside graph_configs so changing a cadence never needs a paused, drained graph or a
-- config revision (which would turn in-flight results stale). Off by default.
CREATE TABLE graph_report_settings (
 graph_id TEXT PRIMARY KEY REFERENCES graphs(id),
 enabled INTEGER NOT NULL DEFAULT 0 CHECK(enabled IN (0,1)),
 interval_ms INTEGER NOT NULL DEFAULT 86400000 CHECK(interval_ms BETWEEN 1800000 AND 7776000000),
 agent_id TEXT,
 next_at INTEGER,
 last_run_at INTEGER,
 last_outcome TEXT,
 last_context_hash TEXT,
 updated_at INTEGER NOT NULL
);
CREATE TABLE graph_reports (
 id TEXT PRIMARY KEY, graph_id TEXT NOT NULL REFERENCES graphs(id),
 assignment_id TEXT NOT NULL REFERENCES graph_assignments(id),
 result_id TEXT NOT NULL UNIQUE REFERENCES graph_results(id),
 agent_id TEXT, previous_id TEXT REFERENCES graph_reports(id),
 context_hash TEXT NOT NULL, overall TEXT NOT NULL,
 title TEXT NOT NULL, summary TEXT NOT NULL, body TEXT NOT NULL,
 data TEXT NOT NULL, period_start INTEGER, created_at INTEGER NOT NULL
);
CREATE INDEX graph_reports_graph ON graph_reports(graph_id,created_at DESC);
