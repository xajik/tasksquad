import { afterAll, beforeAll, expect, it, vi } from 'vitest'
import { sha256 } from '../auth.js'
import { db, fixture, setupGraphHarness, teardownGraphHarness } from '../graph/test-harness.js'
import worker from '../index.js'
import type { Env } from '../types.js'

vi.mock('cloudflare:workers', () => ({ DurableObject: class {} }))

beforeAll(setupGraphHarness, 30_000)
afterAll(teardownGraphHarness)

it('limits sandbox pushes to the authenticated agent’s own optional skills', async () => {
  const { agent, user, team } = await fixture()
  const token = 'tsq_box_' + crypto.randomUUID()
  await db.prepare('UPDATE agents SET sandbox_id=?, sandbox_owner=?, sandbox_hash=? WHERE id=?')
    .bind(crypto.randomUUID(), user, await sha256(token), agent).run()
  const other = crypto.randomUUID()
  await db.prepare("INSERT INTO agents(id,team_id,name,status,created_at) VALUES(?,?,?,'idle',0)")
    .bind(other, team, other).run()
  const name = 'tsq-sandbox-skill'
  const push = (content: string) => worker.fetch(new Request('https://fixture/daemon/skills', {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + token, 'X-TSQ-Agent': agent, 'Content-Type': 'application/json' },
    body: JSON.stringify({ name, content, agent_id: other, auto_install: true }),
  }), { DB: db } as Env, {} as ExecutionContext)
  const read = () => db.prepare('SELECT agent_id, auto_install, content, version FROM skills WHERE team_id=? AND name=?')
    .bind(team, name).first()

  expect((await push('first')).status).toBe(201)
  expect(await read()).toEqual({ agent_id: agent, auto_install: 0, content: 'first', version: 1 })
  expect((await push('second')).status).toBe(200)
  for (const [owner, auto] of [[other, 0], [null, 0], [agent, 1]] as const) {
    await db.prepare('UPDATE skills SET agent_id=?, auto_install=? WHERE team_id=? AND name=?')
      .bind(owner, auto, team, name).run()
    expect((await push('blocked')).status).toBe(403)
    expect(await read()).toEqual({ agent_id: owner, auto_install: auto, content: 'second', version: 2 })
  }
})
