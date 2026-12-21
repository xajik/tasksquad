import { afterAll, beforeAll, expect, it } from 'vitest'
import { db, fixture, setupGraphHarness, teardownGraphHarness } from '../graph/test-harness.js'
import { sql } from '../graph/store.js'
import { mintCliToken, withDaemonAgentAuth, withDaemonBatchAuth } from '../auth.js'
import { batchHeartbeat } from './daemon.js'
import { closeStepsFor, manage } from './sandboxes.js'
import { create } from './tasks.js'
import type { Env } from '../types.js'

beforeAll(setupGraphHarness, 30_000)
afterAll(teardownGraphHarness)

async function setup() {
  const { agent, user, team } = await fixture()
  const env = { DB: db, POLL_CACHE: { get: async () => String(Date.now()) } } as unknown as Env
  const device = crypto.randomUUID()
  const call = (method: string, id = device, takeover = false, userId = user) =>
    manage(new Request(`https://fixture/teams/${team}/sandboxes/${agent}`, {
      method, body: method === 'GET' ? undefined : JSON.stringify({ device: id, takeover }),
    }), env, {}, { userId, uid: userId, email: '', plan: 'free' })
  const request = (token: string, ids = [agent]) => new Request('https://fixture/daemon/heartbeat/batch', {
    method: 'POST', headers: { Authorization: 'Bearer ' + token, 'X-TSQ-Agent': ids[0] },
    body: JSON.stringify({ agents: ids.map(id => ({ id, active_tasks: [], daemon_device: device })) }),
  })
  return { call, request, env, device, agent, user, team }
}

it('requires management rights, a stale heartbeat and explicit takeover', async () => {
  const { call, agent, device } = await setup()
  expect((await call('PUT', device, false, 'unrelated')).status).toBe(403)
  await sql(db, 'UPDATE agents SET last_seen=? WHERE id=?', Date.now(), agent).run()
  expect((await call('PUT', device, true)).status).toBe(409)
  await sql(db, 'UPDATE agents SET last_seen=1 WHERE id=?', agent).run()
  expect((await call('PUT')).status).toBe(409)
  const results = await Promise.all([device, crypto.randomUUID()].map(id => call('PUT', id, true)))
  expect(results.map(r => r.status).sort()).toEqual([200, 409])
})

it('binds credentials to one agent and preserves mixed heartbeat ordering', async () => {
  const { call, request, env, agent, user, team } = await setup()
  const { token } = await (await call('PUT')).json<{ token: string }>()
  expect(await withDaemonAgentAuth(request(token), env)).toMatchObject({ agentId: agent })
  expect(await withDaemonAgentAuth(request(token, ['other']), env)).toMatchObject({ status: 403 })
  expect(await withDaemonBatchAuth(request(token), [agent, 'other'], env)).toMatchObject({ status: 403 })
  const wrong = new Request('https://fixture/daemon/heartbeat/batch', {
    method: 'POST', headers: { Authorization: 'Bearer ' + token },
    body: JSON.stringify({ agents: [{ id: agent, daemon_device: 'wrong' }] }),
  })
  expect((await batchHeartbeat(wrong, env, {})).status).toBe(403)
  const heartbeat = await batchHeartbeat(request(token), env, {})
  expect(heartbeat.status).toBe(200)
  expect(await (await call('GET')).json()).toMatchObject({ agents: [{ sandbox_seen: expect.any(Number) }] })
  const normal = (await mintCliToken(env, user)).token
  const other = crypto.randomUUID()
  await sql(db, "INSERT INTO agents(id,team_id,name,status,created_at) VALUES(?,?,?,'idle',0)", other, team, other).run()
  const mixed = await batchHeartbeat(request(normal, [agent, other]), env, {})
  expect(await mixed.json()).toMatchObject({ agents: [{ agent_id: agent, stop_pulling: true }, { agent_id: other }] })
  expect(await withDaemonAgentAuth(request(normal), env)).toMatchObject({ status: 403 })
  await call('DELETE', crypto.randomUUID())
  expect(await withDaemonAgentAuth(request(token), env)).toMatchObject({ agentId: agent })
  const rotated = await (await call('PUT')).json<{ token: string }>()
  expect(await withDaemonAgentAuth(request(token), env)).toMatchObject({ status: 401 })
  await call('DELETE')
  expect(await withDaemonAgentAuth(request(rotated.token), env)).toMatchObject({ status: 401 })
  expect(await withDaemonAgentAuth(request(token), env)).toMatchObject({ status: 401 })
  expect(await withDaemonAgentAuth(request(normal), env)).toMatchObject({ agentId: agent })
})

it('never gives a sandbox agent the skill-publishing close step its token cannot complete', async () => {
  const { call, agent, user, team } = await setup()
  const env = { DB: db, POLL_CACHE: { get: async () => null, put: async () => {} } } as unknown as Env
  const send = async (close_steps?: string[]) => {
    const res = await create(new Request('https://fixture/tasks', {
      method: 'POST', body: JSON.stringify({ agent_id: agent, team_id: team, subject: 'check', body: 'x', close_steps }),
    }), env, {}, { userId: user, uid: user, email: '', plan: 'free' })
    const { id } = await res.json<{ id: string }>()
    const row = await sql(db, 'SELECT close_steps FROM tasks WHERE id=?', id).first<{ close_steps: string }>()
    return JSON.parse(row!.close_steps) as string[]
  }
  expect(await send(['/tsq-end-session-learning', '/tsq-memory'])).toEqual(['/tsq-end-session-learning', '/tsq-memory'])
  await sql(db, 'UPDATE agents SET last_seen=1 WHERE id=?', agent).run()
  expect((await call('PUT', undefined, true)).status).toBe(200)
  expect(await send(['/tsq-end-session-learning', '/tsq-memory'])).toEqual(['/tsq-memory'])
  expect(await send()).not.toContain('/tsq-end-session-learning')
  expect(closeStepsFor(true, ['  /tsq-end-session-learning now', '/tsq-cleanup'])).toEqual(['/tsq-cleanup'])
  expect(closeStepsFor(false, ['/tsq-end-session-learning'])).toEqual(['/tsq-end-session-learning'])
})
