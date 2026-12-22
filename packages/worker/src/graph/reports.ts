import { hash, verifyGoal } from './contracts.js'
import { goalHierarchy } from './engine/assertions.js'
import type { AcceptCtx } from './engine/accept/context.js'
import { assignment, commit, configuration, id, json, rows, sql, type Assignment, type Data, type Graph } from './store.js'

/** Report cadence bounds: 30 minutes to 90 days, one day by default. */
export const REPORT_MIN_MS = 30 * 60_000
export const REPORT_MAX_MS = 90 * 86_400_000
export const REPORT_DEFAULT_MS = 86_400_000

export interface ReportSettings {
  graph_id: string
  enabled: number
  interval_ms: number
  agent_id: string | null
  next_at: number | null
  last_run_at: number | null
  last_outcome: string | null
  last_context_hash: string | null
  updated_at: number
}

/** Set by `report_now`: the next pass writes a report even when nothing changed. */
const MANUAL = 'manual_pending'

export const reportSettings = (db: D1Database, graphId: string) =>
  sql(db, 'SELECT * FROM graph_report_settings WHERE graph_id=?', graphId).first<ReportSettings>()

/** Validate settings from a client. Throws with a message the UI can show. */
export async function normalizeReportSettings(
  db: D1Database,
  teamId: string,
  input: unknown,
  fallbackAgent: string | null
): Promise<{ enabled: boolean; interval_ms: number; agent_id: string | null }> {
  const body = (input && typeof input === 'object' ? input : {}) as Data
  const enabled = body.enabled === true
  const interval = body.interval_ms === undefined ? REPORT_DEFAULT_MS : Number(body.interval_ms)
  if (!Number.isSafeInteger(interval) || interval < REPORT_MIN_MS || interval > REPORT_MAX_MS)
    throw new Error('Report cadence must be between 30 minutes and 90 days')
  const agent = typeof body.agent_id === 'string' && body.agent_id ? body.agent_id : fallbackAgent
  if (enabled && !agent) throw new Error('Select a reporting agent')
  if (agent && !(await sql(db, 'SELECT id FROM agents WHERE id=? AND team_id=?', agent, teamId).first()))
    throw new Error('Agent outside project')
  return { enabled, interval_ms: interval, agent_id: agent }
}

/** Insert or update a graph's report settings. Enabling, or changing the cadence, restarts the schedule. */
export async function saveReportSettings(
  db: D1Database,
  g: Graph,
  input: unknown
): Promise<D1PreparedStatement[]> {
  const c = await configuration(db, g)
  const current = await reportSettings(db, g.id)
  const next = await normalizeReportSettings(db, g.team_id, input, current?.agent_id ?? c.policy.grader)
  const now = Date.now()
  const restart = !current || !current.enabled || current.interval_ms !== next.interval_ms
  return [
    sql(
      db,
      `INSERT INTO graph_report_settings(graph_id,enabled,interval_ms,agent_id,next_at,updated_at) VALUES(?,?,?,?,?,?)
       ON CONFLICT(graph_id) DO UPDATE SET enabled=excluded.enabled,interval_ms=excluded.interval_ms,
       agent_id=excluded.agent_id,updated_at=excluded.updated_at,
       next_at=CASE WHEN ? THEN excluded.next_at ELSE graph_report_settings.next_at END`,
      g.id,
      next.enabled ? 1 : 0,
      next.interval_ms,
      next.agent_id,
      next.enabled ? now + next.interval_ms : null,
      now,
      restart ? 1 : 0
    )
  ]
}

/** Queue a report on the next pass, even when nothing changed. Only a running graph reports. */
export async function requestReport(db: D1Database, g: Graph): Promise<void> {
  if (g.status !== 'running') throw new Error('Resume the graph to generate a report')
  const s = await reportSettings(db, g.id)
  if (!s?.enabled) throw new Error('Turn on reports first')
  await sql(
    db,
    'UPDATE graph_report_settings SET next_at=?,last_outcome=? WHERE graph_id=?',
    Date.now(),
    MANUAL,
    g.id
  ).run()
}

const clip = (value: unknown, max: number) => {
  const text = String(value ?? '')
  return text.length > max ? `${text.slice(0, max - 1)}…` : text
}

/** What the reporting agent reads, and the part of it whose hash decides whether anything changed. */
export async function reportContext(db: D1Database, g: Graph, now = Date.now()) {
  const c = await configuration(db, g)
  const previous = await sql(
    db,
    'SELECT * FROM graph_reports WHERE graph_id=? ORDER BY created_at DESC,id DESC LIMIT 1',
    g.id
  ).first<{ id: string; title: string; summary: string; overall: string; data: string; created_at: number }>()
  const since = previous?.created_at ?? 0
  const latestState = `JOIN graph_node_states s ON s.id=(SELECT MAX(id) FROM graph_node_states WHERE node_id=n.id)`
  const [hierarchy, states, proposals, evidence, results, open] = await Promise.all([
    goalHierarchy(db, g, c.rule.predicates),
    rows<{ id: string; kind: string; title: string; description: string; state: string; reason: string | null }>(
      db,
      `SELECT n.id,n.kind,n.title,n.description,s.state,s.reason FROM graph_nodes n ${latestState}
       WHERE n.graph_id=? AND n.kind!='goal' ORDER BY n.created_at,n.id`,
      g.id
    ),
    rows<{ id: string; status: string; content: string }>(
      db,
      "SELECT id,status,content FROM graph_proposals WHERE graph_id=? AND status IN ('pending','uncertain') ORDER BY created_at,id",
      g.id
    ),
    rows<{ id: string; node_id: string; predicate: string; value: 'true' | 'false' | 'unknown'; scope: string; observed_at: number; expires_at: number }>(
      db,
      'SELECT id,node_id,predicate,value,scope,observed_at,expires_at FROM graph_evidence WHERE graph_id=? AND expires_at>? ORDER BY observed_at,id',
      g.id,
      now
    ),
    rows<Data>(
      db,
      `SELECT r.id,a.role,json_extract(r.parsed,'$.outcome') AS outcome,json_extract(r.parsed,'$.decision') AS decision,
         json_extract(r.parsed,'$.title') AS title,json_extract(r.parsed,'$.description') AS description,
         substr(COALESCE(json_extract(r.parsed,'$.body'),json_extract(r.parsed,'$.reason'),''),1,600) AS excerpt,
         json_extract(r.parsed,'$.goal_score') AS goal_score,r.accepted_at
       FROM graph_results r JOIN graph_attempts t ON t.id=r.attempt_id JOIN graph_assignments a ON a.id=t.assignment_id
       WHERE a.graph_id=? AND r.status='accepted' AND a.role NOT IN ('report','repair') AND r.accepted_at>?
       ORDER BY r.accepted_at DESC,r.id DESC LIMIT 30`,
      g.id,
      since
    ),
    rows<{ status: string; n: number }>(
      db,
      "SELECT status,COUNT(*) AS n FROM graph_assignments WHERE graph_id=? AND role!='report' AND status NOT IN ('accepted','cancelled','expired') GROUP BY status",
      g.id
    )
  ])
  const budgets = await sql(db, 'SELECT attempts,execution_cost FROM graph_budgets WHERE graph_id=?', g.id).first()
  const state = (kinds: string[]) =>
    states
      .filter((n) => kinds.includes(n.kind))
      .map((n) => ({ id: n.id, kind: n.kind, title: n.title, description: n.description, state: n.state, ...(n.reason ? { reason: n.reason } : {}) }))
  // Only these decide whether anything changed: goals, observed and proposed states, evidence, results.
  const tracked = {
    goals: hierarchy.map((h) => ({ id: h.id, kind: h.kind, title: h.title, predicates: h.predicates })),
    goal_truth: verifyGoal(c.rule, evidence, now),
    observed_states: state(['observed']),
    proposed_states: state(['milestone', 'outcome', 'restoration']),
    pending_proposals: proposals.map((p) => ({ id: p.id, status: p.status, content: clip(p.content, 600) })),
    evidence: evidence.map(({ expires_at: _expires, ...e }) => e),
    recent_results: results
  }
  const contextHash = await hash(json([c.rule, tracked]))
  const input = {
    goal: { title: g.title, description: g.description, body: clip(g.body, 2000) },
    success_rule: c.rule,
    ...tracked,
    goals: hierarchy.map((h) => ({ id: h.id, kind: h.kind, title: h.title, body: clip(h.body, 600), predicates: h.predicates })),
    open_work: Object.fromEntries(open.map((o) => [o.status, o.n])),
    budgets: budgets ?? {},
    previous_report: previous
      ? {
          created_at: new Date(previous.created_at).toISOString(),
          title: previous.title,
          summary: previous.summary,
          overall: previous.overall,
          ...(JSON.parse(previous.data) as Data)
        }
      : null
  }
  return { input, contextHash, since, previousId: previous?.id ?? null }
}

/** Run from maintenance: queue a report when one is due, or record why not. Reports run only while the graph runs;
 * a due report on a paused graph waits and runs once it resumes. */
export async function reportJob(db: D1Database, g: Graph, now = Date.now()): Promise<void> {
  const s = await reportSettings(db, g.id)
  if (!s?.enabled || s.next_at === null || s.next_at > now || g.status !== 'running') return
  const forced = s.last_outcome === MANUAL
  const record = (outcome: string, extra: D1PreparedStatement[] = []) =>
    commit(db, g, outcome === 'queued' ? 'report_queued' : 'report_skipped', null, { outcome, trigger: forced ? 'manual' : 'schedule' }, [
      sql(
        db,
        'UPDATE graph_report_settings SET next_at=?,last_run_at=?,last_outcome=? WHERE graph_id=?',
        now + s.interval_ms,
        now,
        outcome,
        g.id
      ),
      ...extra
    ])
  const busy = await sql(
    db,
    "SELECT 1 FROM graph_assignments WHERE graph_id=? AND role='report' AND status IN ('pending','running','review') LIMIT 1",
    g.id
  ).first()
  if (busy) return record('skipped_busy')
  const { input, contextHash, since } = await reportContext(db, g, now)
  if (!forced && contextHash === s.last_context_hash) return record('skipped_unchanged')
  const c = await configuration(db, g)
  const next = await assignment(db, g, 'report', {
    ...input,
    reporter_agent_id: s.agent_id ?? c.policy.grader,
    context_hash: contextHash,
    period_start: since || null
  })
  await record('queued', next.statements)
}

/** A report that failed (repair exhausted, timed out, or went stale on a configuration change) must not linger in
 * blocked/error: those states mean "the owner must act" everywhere else. Close it and record the failure. */
export async function closeFailedReports(db: D1Database, g: Graph): Promise<void> {
  const failed = await rows<{ id: string }>(
    db,
    `SELECT a.id FROM graph_assignments a WHERE a.graph_id=? AND a.role='report' AND a.status IN ('blocked','error')
     AND NOT EXISTS(SELECT 1 FROM graph_attempts t WHERE t.assignment_id=a.id AND t.status IN ('pending','running'))
     AND NOT EXISTS(SELECT 1 FROM graph_assignments r WHERE r.parent_id=a.id AND r.role='repair' AND r.status IN ('pending','running','review'))`,
    g.id
  )
  if (!failed.length) return
  const ids = json(failed.map((a) => a.id))
  await commit(db, g, 'report_failed', null, { count: failed.length }, [
    sql(
      db,
      `UPDATE graph_assignments SET status='cancelled',cancel_reason='report_failed'
       WHERE graph_id=? AND status IN ('pending','blocked','error')
       AND (id IN (SELECT value FROM json_each(?)) OR (role='repair' AND parent_id IN (SELECT value FROM json_each(?))))`,
      g.id,
      ids,
      ids
    ),
    sql(
      db,
      'DELETE FROM graph_reservations WHERE attempt_id IN (SELECT t.id FROM graph_attempts t JOIN graph_assignments a ON a.id=t.assignment_id WHERE a.id IN (SELECT value FROM json_each(?)) OR a.parent_id IN (SELECT value FROM json_each(?)))',
      ids,
      ids
    ),
    sql(db, "UPDATE graph_report_settings SET last_outcome='failed' WHERE graph_id=?", g.id)
  ])
}

/** Goal IDs must be ones the report was given; checked at parse so a repair can fix it. */
export function assertReportGoals(original: Assignment, d: Data): void {
  if (original.role !== 'report') return
  const known = new Set(((JSON.parse(original.input) as Data).goals as { id: string }[] | undefined ?? []).map((x) => x.id))
  const goals = (d.goals ?? []) as { goal_id: string }[]
  const unknown = goals.filter((x) => !known.has(x.goal_id))
  if (unknown.length) throw new Error(`goals references unsupplied goal IDs; use only: ${json([...known])}`)
  if (new Set(goals.map((x) => x.goal_id)).size !== goals.length) throw new Error('goals repeats a goal')
}

export async function acceptReport(x: AcceptCtx): Promise<void> {
  const { db, g, r, original, d, input, ops } = x
  const [previous, attempt] = await Promise.all([
    sql(db, 'SELECT id FROM graph_reports WHERE graph_id=? ORDER BY created_at DESC,id DESC LIMIT 1', g.id).first<{ id: string }>(),
    sql(db, 'SELECT agent_id FROM graph_attempts WHERE id=?', r.attempt_id).first<{ agent_id: string }>()
  ])
  const now = Date.now()
  ops.push(
    sql(
      db,
      `INSERT INTO graph_reports(id,graph_id,assignment_id,result_id,agent_id,previous_id,context_hash,overall,title,summary,body,data,period_start,created_at)
       VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)`,
      id(),
      g.id,
      original.id,
      r.id,
      attempt?.agent_id ?? null,
      previous?.id ?? null,
      String(input.context_hash ?? ''),
      d.overall,
      d.title,
      d.summary,
      d.body,
      json({ goals: d.goals, changes_since_last: d.changes_since_last, risks: d.risks, next_steps: d.next_steps }),
      typeof input.period_start === 'number' ? input.period_start : null,
      now
    ),
    sql(
      db,
      "UPDATE graph_report_settings SET last_context_hash=?,last_run_at=?,last_outcome='reported' WHERE graph_id=?",
      String(input.context_hash ?? ''),
      now,
      g.id
    )
  )
}

/** Newest first, `limit` at a time; `before` is the previous page's last created_at. */
export async function listReports(db: D1Database, graphId: string, before: number | null, limit: number) {
  const n = Math.max(1, Math.min(50, Number.isFinite(limit) ? Math.floor(limit) : 20))
  const page = await rows<Data & { data: string }>(
    db,
    `SELECT id,agent_id,previous_id,overall,title,summary,body,data,period_start,created_at FROM graph_reports
     WHERE graph_id=? AND created_at<? ORDER BY created_at DESC,id DESC LIMIT ?`,
    graphId,
    before ?? Number.MAX_SAFE_INTEGER,
    n + 1
  )
  return {
    reports: page.slice(0, n).map(({ data, ...rest }) => ({ ...rest, ...(JSON.parse(data) as Data) })),
    has_more: page.length > n
  }
}

/** The snapshot carries settings and counts only: it is polled every few seconds, so never report bodies. */
export async function reportSummary(db: D1Database, graphId: string): Promise<Data> {
  const [s, stats] = await Promise.all([
    reportSettings(db, graphId),
    sql(db, 'SELECT COUNT(*) AS count,MAX(created_at) AS latest FROM graph_reports WHERE graph_id=?', graphId).first<{
      count: number
      latest: number | null
    }>()
  ])
  return {
    report_settings: s
      ? { enabled: !!s.enabled, interval_ms: s.interval_ms, agent_id: s.agent_id, next_at: s.next_at, last_run_at: s.last_run_at, last_outcome: s.last_outcome }
      : { enabled: false, interval_ms: REPORT_DEFAULT_MS, agent_id: null, next_at: null, last_run_at: null, last_outcome: null },
    report_count: stats?.count ?? 0,
    latest_report_at: stats?.latest ?? null
  }
}
