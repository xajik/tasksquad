import { beforeAll, afterAll, describe, it, expect } from 'vitest'
import { db, env, deliver, fixture, setupGraphHarness, teardownGraphHarness } from './test-harness.js'
import { rows, sql, type Assignment } from './store.js'
import { maintenance } from './maintenance.js'
import { run, tick } from './engine.js'
import { listReports, reportSettings, REPORT_MAX_MS, REPORT_MIN_MS } from './reports.js'
import { parseResult, prompt } from './contracts.js'

beforeAll(setupGraphHarness, 30000)
afterAll(teardownGraphHarness)

const due = (graphId: string) => sql(db, 'UPDATE graph_report_settings SET next_at=0 WHERE graph_id=?', graphId).run()
const reports = (graphId: string) =>
  rows<Assignment>(db, "SELECT * FROM graph_assignments WHERE graph_id=? AND role='report' ORDER BY created_at,id", graphId)

async function reportingGraph(review: true | 'yolo' = true) {
  const f = await fixture(review)
  const reporter = crypto.randomUUID()
  await sql(db, "INSERT INTO agents(id,team_id,name,status,created_at) VALUES(?,?,?,'idle',0)", reporter, f.team, 'Reporter').run()
  await run(db, f.g.id, 'report_settings', { reports: { enabled: true, interval_ms: REPORT_MIN_MS, agent_id: reporter } })
  return { ...f, reporter }
}

const reply = (goalId: string, title = 'Week one') =>
  JSON.stringify({
    title,
    summary: 'Decomposition started; no evidence yet.',
    overall: 'unknown',
    goals: [{ goal_id: goalId, status: 'unknown', progress: 0, note: 'No evidence yet.' }],
    changes_since_last: ['Graph started'],
    risks: [],
    next_steps: ['Wait for the first execution'],
    body: '## Status\n\nNothing verified yet.'
  })

/** Queue, dispatch and deliver one report; returns the report assignment. */
async function writeReport(graphId: string, reporter: string, title?: string) {
  await due(graphId)
  await maintenance(env(), graphId)
  const a = (await reports(graphId)).at(-1)!
  expect(a.status).toBe('pending')
  await tick(env(), graphId)
  const goal = (JSON.parse(a.input).goals as { id: string; kind: string }[]).find((x) => x.kind === 'goal')!
  await deliver(graphId, reporter, reply(goal.id, title))
  await tick(env(), graphId)
  return a
}

describe('graph reports', () => {
  it('is off by default and validates its cadence', async () => {
    const f = await fixture()
    expect((await reportSettings(db, f.g.id))?.enabled).toBe(0)
    await due(f.g.id)
    await run(db, f.g.id, 'run')
    await maintenance(env(), f.g.id)
    expect(await reports(f.g.id)).toEqual([])
    for (const interval_ms of [REPORT_MIN_MS - 1, REPORT_MAX_MS + 1])
      await expect(run(db, f.g.id, 'report_settings', { reports: { enabled: true, interval_ms } })).rejects.toThrow(
        /between 30 minutes and 90 days/
      )
    await run(db, f.g.id, 'report_settings', { reports: { enabled: true } })
    const s = await reportSettings(db, f.g.id)
    expect(s).toMatchObject({ enabled: 1, interval_ms: 86_400_000, agent_id: f.grader })
    expect(s!.next_at).toBeGreaterThan(Date.now() + 86_000_000)
  })

  it('runs only while the graph is running', async () => {
    const { g } = await reportingGraph()
    await due(g.id)
    await maintenance(env(), g.id)
    expect(await reports(g.id)).toEqual([])
    await run(db, g.id, 'run')
    await run(db, g.id, 'pause')
    await maintenance(env(), g.id)
    expect(await reports(g.id)).toEqual([])
    await expect(run(db, g.id, 'report_now')).rejects.toThrow(/Resume the graph/)
    await run(db, g.id, 'run')
    await maintenance(env(), g.id)
    expect(await reports(g.id)).toHaveLength(1)
    expect((await reportSettings(db, g.id))?.last_outcome).toBe('queued')
  })

  it('writes a report with the reporting agent, auto-accepts it and skips when nothing changed', async () => {
    const { g, reporter } = await reportingGraph(true)
    await run(db, g.id, 'run')
    const a = await writeReport(g.id, reporter)
    const attempt = await sql(db, 'SELECT agent_id FROM graph_attempts WHERE assignment_id=?', a.id).first<{ agent_id: string }>()
    expect(attempt?.agent_id).toBe(reporter)
    expect((await reports(g.id)).at(-1)!.status).toBe('accepted')
    const [first] = (await listReports(db, g.id, null, 20)).reports
    expect(first).toMatchObject({ title: 'Week one', overall: 'unknown', previous_id: null, agent_id: reporter })
    expect(first.changes_since_last).toEqual(['Graph started'])
    // Reports never count against the run's attempt budget.
    const counted = await sql(
      db,
      "SELECT COUNT(*) AS n FROM graph_attempts t JOIN graph_assignments a ON a.id=t.assignment_id WHERE a.graph_id=? AND a.role!='report'",
      g.id
    ).first<{ n: number }>()
    expect((await sql(db, 'SELECT attempts FROM graph_budgets WHERE graph_id=?', g.id).first<{ attempts: number }>())?.attempts).toBe(counted?.n)

    await due(g.id)
    await maintenance(env(), g.id)
    expect(await reports(g.id)).toHaveLength(1)
    expect((await reportSettings(db, g.id))?.last_outcome).toBe('skipped_unchanged')

    // New evidence is a change: the next report runs and links the previous one.
    const observed = (await rows<{ id: string }>(db, "SELECT id FROM graph_nodes WHERE graph_id=? AND kind='observed'", g.id))[0].id
    const result = (await rows<{ result_id: string }>(db, 'SELECT result_id FROM graph_reports WHERE graph_id=?', g.id))[0].result_id
    await sql(
      db,
      "INSERT INTO graph_evidence(id,graph_id,node_id,source_result_id,predicate,value,scope,observed_at,expires_at,created_at) VALUES(?,?,?,?,'verified','true','test',?,?,?)",
      crypto.randomUUID(), g.id, observed, result, Date.now(), Date.now() + 3_600_000, Date.now()
    ).run()
    await writeReport(g.id, reporter, 'Week two')
    const page = await listReports(db, g.id, null, 1)
    expect(page).toMatchObject({ has_more: true, reports: [{ title: 'Week two', previous_id: first.id }] })
    const older = await listReports(db, g.id, Number(page.reports[0].created_at), 1)
    expect(older).toMatchObject({ has_more: false, reports: [{ title: 'Week one' }] })
  })

  it('generates on demand even when nothing changed', async () => {
    const { g, reporter } = await reportingGraph('yolo')
    await run(db, g.id, 'run')
    await writeReport(g.id, reporter)
    await run(db, g.id, 'report_now')
    await maintenance(env(), g.id)
    expect(await reports(g.id)).toHaveLength(2)
  })

  it('cancels a queued report when the graph is closed', async () => {
    const { g } = await reportingGraph()
    await run(db, g.id, 'run')
    await due(g.id)
    await maintenance(env(), g.id)
    await run(db, g.id, 'stop')
    expect((await reports(g.id))[0]).toMatchObject({ status: 'cancelled', cancel_reason: 'stop' })
  })

  it('closes a failed report instead of leaving it for the owner', async () => {
    const { g } = await reportingGraph()
    await run(db, g.id, 'run')
    await due(g.id)
    await maintenance(env(), g.id)
    const a = (await reports(g.id))[0]
    await sql(db, "UPDATE graph_assignments SET status='error' WHERE id=?", a.id).run()
    await tick(env(), g.id)
    expect((await reports(g.id))[0]).toMatchObject({ status: 'cancelled', cancel_reason: 'report_failed' })
    expect((await reportSettings(db, g.id))?.last_outcome).toBe('failed')
  })

  it('gives reports a larger reply cap than other roles', () => {
    expect(() => parseResult('report', reply('g1'))).not.toThrow()
    expect(prompt('report', {})).toContain('under 12000 characters')
    expect(prompt('grade', {})).toContain('under 4000 characters')
  })

  it('sends a report that names an unsupplied goal to repair', async () => {
    const { g, reporter } = await reportingGraph()
    await run(db, g.id, 'run')
    await due(g.id)
    await maintenance(env(), g.id)
    await tick(env(), g.id)
    await deliver(g.id, reporter, reply('not-a-goal'))
    await tick(env(), g.id)
    const all = await rows<Assignment>(db, 'SELECT * FROM graph_assignments WHERE graph_id=? AND role IN (?,?) ORDER BY created_at,id', g.id, 'report', 'repair')
    expect(all.map((a) => [a.role, a.status])).toEqual([['report', 'error'], ['repair', expect.any(String)]])
    expect((await listReports(db, g.id, null, 20)).reports).toEqual([])
  })
})
