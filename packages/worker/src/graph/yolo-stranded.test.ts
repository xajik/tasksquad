import { beforeAll, afterAll, describe, it, expect } from 'vitest'
import { db, env, deliver, preparedExecution, setupGraphHarness, teardownGraphHarness } from './test-harness.js'
import { rows, sql, type Assignment } from './store.js'
import { maintenance } from './maintenance.js'
import { tick } from './engine.js'
import { normalizeEvidenceTimes, parseResult } from './contracts.js'
import { predicateVerified } from './engine/assertions.js'

beforeAll(setupGraphHarness, 30000)
afterAll(teardownGraphHarness)

const blockedExecution = async (review: 'yolo' | false) => {
  const f = await preparedExecution(review)
  await deliver(
    f.g.id,
    f.agent,
    JSON.stringify({
      outcome: 'blocked',
      title: 'Baseline moved',
      description: 'main moved past cfg-v1, stopped before any change',
      body: 'main is now cfg-v2; the plan said to stop if the baseline moved',
      evidence: [],
      actual_cost: 0
    })
  )
  await tick(env(), f.g.id)
  const status = async (id: string) =>
    (await rows<Assignment>(db, 'SELECT * FROM graph_assignments WHERE id=?', id))[0].status
  expect(await status(f.assignmentId)).toBe('blocked')
  return { ...f, status }
}

describe('yolo graphs never wait on a blocked step', () => {
  it('abandons a stranded execution and replans its path with the previous result', async () => {
    const { g, assignmentId, status } = await blockedExecution('yolo')
    const target = (await rows<Assignment>(db, 'SELECT * FROM graph_assignments WHERE id=?', assignmentId))[0].node_id
    await maintenance(env(), g.id)
    expect(await status(assignmentId)).toBe('cancelled')
    const events = await rows<{ data: string }>(
      db,
      "SELECT data FROM graph_events WHERE graph_id=? AND kind='assignment_abandoned'",
      g.id
    )
    expect(events.map((e) => JSON.parse(e.data))).toMatchObject([{ auto: true, original: assignmentId }])
    const revival = await sql(db, "SELECT last_outcome FROM graph_maintenance WHERE graph_id=? AND kind='revival'", g.id)
      .first<{ last_outcome: string }>()
    expect(revival?.last_outcome).toMatch(/^planned:/)
    const plan = (
      await rows<{ input: string }>(db, "SELECT input FROM graph_assignments WHERE graph_id=? AND role='plan'", g.id)
    ).at(-1)!
    const path = (JSON.parse(plan.input).paths as { id: string; reason: string; prior_results: unknown[] }[])
      .find((p) => p.id === target)
    expect(path).toMatchObject({
      reason: 'abandoned',
      prior_results: [{ role: 'execute', outcome: 'blocked', title: 'Baseline moved' }]
    })
  })

  it('leaves a blocked step for the owner when the graph is reviewed', async () => {
    const { g, assignmentId, status } = await blockedExecution(false)
    await maintenance(env(), g.id)
    expect(await status(assignmentId)).toBe('blocked')
  })
})

describe('evidence times', () => {
  it('reads epoch seconds as milliseconds so restoration predicates can verify', () => {
    const seconds = Math.floor(Date.now() / 1000)
    const evidence = [
      { predicate: 'restored', value: 'true', observed_at: seconds, expires_at: seconds + 3600 },
      { predicate: 'ms', value: 'true', observed_at: Date.now(), expires_at: Date.now() + 1000 }
    ]
    // Seconds-scale values look long expired before normalization.
    expect(predicateVerified(evidence, 'restored')).toBe(false)
    normalizeEvidenceTimes(evidence)
    expect(evidence[0]).toMatchObject({ observed_at: seconds * 1000, expires_at: (seconds + 3600) * 1000 })
    expect(predicateVerified(evidence, 'restored')).toBe(true)
    expect(evidence[1].expires_at).toBeGreaterThan(1e12)
  })

  it('normalizes evidence while parsing an undo reply', () => {
    const seconds = Math.floor(Date.now() / 1000)
    const parsed = parseResult(
      'undo',
      JSON.stringify({
        restored: true,
        title: 'Rolled back',
        description: 'Back at cfg-v1',
        body: 'Reverted',
        evidence: [
          { id: 'e1', predicate: 'restored', value: 'true', scope: 'test', observed_at: seconds, expires_at: seconds + 60, resource_id: 'r' }
        ],
      })
    )
    expect((parsed.evidence as { expires_at: number }[])[0].expires_at).toBe((seconds + 60) * 1000)
  })
})
