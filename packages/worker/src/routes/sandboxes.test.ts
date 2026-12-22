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
  expect(await withDaemonBatchAuth(request(token), ['other'], env)).toMatchObject({ status: 403 })
  expect(await withDaemonBatchAuth(request(token), [agent, 'other'], env)).toMatchObject([{ reserved: false }, { reserved: true }])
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

it('runs several agents on one credential and keeps the others connected when one leaves', async () => {
  const { request, env, device, agent, user, team } = await setup()
  const add = async (lastSeen: number | null = null) => {
    const id = crypto.randomUUID()
    await sql(db, "INSERT INTO agents(id,team_id,name,status,created_at,last_seen) VALUES(?,?,?,'idle',0,?)", id, team, id, lastSeen).run()
    return id
  }
  const call = (method: string, id: string, body: object = {}, userId = user) =>
    manage(new Request(`https://fixture/teams/${team}/sandboxes/${id}`, {
      method, body: method === 'GET' ? undefined : JSON.stringify({ device, ...body }),
    }), env, {}, { userId, uid: userId, email: '', plan: 'free' })
  const join = (id: string, body: object = {}, userId = user) => call('PUT', id, { join: true, ...body }, userId)
  const works = async (token: string, id: string) => !((await withDaemonAgentAuth(request(token, [id]), env)) instanceof Response)

  const second = await add()
  expect((await join(second)).status, 'nothing to join yet').toBe(409)
  const { token } = await (await call('PUT', agent)).json<{ token: string }>()
  expect((await call('PUT', second)).status, 'an occupied sandbox needs a join').toBe(409)

  const outsider = crypto.randomUUID()
  await sql(db, "INSERT INTO users(id,firebase_uid,email,created_at) VALUES(?,?,?,0)", outsider, outsider, outsider + '@example.com').run()
  await sql(db, "INSERT INTO team_members(team_id,user_id,role,joined_at) VALUES(?,?,'maintainer',0)", team, outsider).run()
  expect((await join(second, {}, outsider)).status, "someone else's sandbox").toBe(409)
  expect((await call('DELETE', second)).status).toBe(200)

  expect(await (await join(second)).json()).toEqual({ joined: true })
  expect((await join(second)).status, 'repeatable').toBe(200)
  expect(await works(token, agent)).toBe(true)
  expect(await works(token, second)).toBe(true)

  const moved = await add(1)
  expect((await join(moved)).status, 'needs an explicit takeover').toBe(409)
  await sql(db, 'UPDATE agents SET last_seen=? WHERE id=?', Date.now(), moved).run()
  expect((await join(moved, { takeover: true })).status, 'online elsewhere').toBe(409)
  await sql(db, 'UPDATE agents SET last_seen=1 WHERE id=?', moved).run()
  expect((await join(moved, { takeover: true })).status).toBe(200)

  const wrong = new Request('https://fixture/daemon/heartbeat/batch', {
    method: 'POST', headers: { Authorization: 'Bearer ' + token },
    body: JSON.stringify({ agents: [{ id: agent, daemon_device: device }, { id: second, daemon_device: 'wrong' }] }),
  })
  expect((await batchHeartbeat(wrong, env, {})).status).toBe(403)

  await call('DELETE', second)
  await sql(db, 'DELETE FROM agents WHERE id=?', second).run()
  const beat = await batchHeartbeat(request(token, [second, agent, moved]), env, {})
  expect(beat.status).toBe(200)
  const { agents } = await beat.json<{ agents: { agent_id: string, stop_pulling?: boolean }[] }>()
  expect(agents.map(a => [a.agent_id, !!a.stop_pulling])).toEqual([[second, true], [agent, false], [moved, false]])

  const task = crypto.randomUUID()
  await sql(db, "INSERT INTO tasks(id,team_id,agent_id,sender_id,subject,status,created_at) VALUES(?,?,?,?,'x','running',0)", task, team, moved, user).run()
  await sql(db, "INSERT INTO sessions(id,task_id,agent_id,status,started_at) VALUES(?,?,?,'running',0)", task, task, moved).run()
  const listed = await (await call('GET', agent)).json<{ agents: { id: string, busy: number }[] }>()
  expect(listed.agents.find(a => a.id === moved)?.busy).toBe(1)
  expect(listed.agents.find(a => a.id === agent)?.busy).toBe(0)

  const rotated = await (await call('PUT', moved)).json<{ token: string }>()
  expect(await works(token, agent)).toBe(false)
  expect(await works(rotated.token, agent)).toBe(true)
  expect(await works(rotated.token, moved)).toBe(true)
})

it('offers an agent again as soon as its sandbox is deleted, even mid-task', async () => {
  const { call, request, env, device, agent, user, team } = await setup()
  const listed = async () => (await (await call('GET')).json<{ agents: { id: string, sandbox_id: string | null }[] }>()).agents
  const { token } = await (await call('PUT')).json<{ token: string }>()
  expect((await batchHeartbeat(request(token), env, {})).status).toBe(200)
  await sql(db, 'UPDATE agents SET max_parallel_tasks=2 WHERE id=?', agent).run()
  for (const [id, status] of [[crypto.randomUUID(), 'running'], [crypto.randomUUID(), 'waiting_input']]) {
    await sql(db, "INSERT INTO tasks(id,team_id,agent_id,sender_id,subject,status,created_at) VALUES(?,?,?,?,'x','pending',0)", id, team, agent, user).run()
    await sql(db, 'INSERT INTO sessions(id,task_id,agent_id,status,started_at,daemon_device) VALUES(?,?,?,?,0,?)', id, id, agent, status, device).run()
    await sql(db, 'UPDATE tasks SET status=? WHERE id=?', status, id).run()
  }
  await sql(db, "INSERT INTO portals(id,team_id,agent_id,sender_id,status,created_at) VALUES(?,?,?,?,'running',0)", crypto.randomUUID(), team, agent, user).run()

  await call('DELETE', crypto.randomUUID())
  expect(await listed(), 'an old record changes nothing').toMatchObject([{ id: agent, sandbox_id: device, busy: 1 }])
  await call('DELETE')
  expect(await listed()).toMatchObject([{ id: agent, sandbox_id: null, busy: 0 }])
  const tasks = await sql(db, 'SELECT status FROM tasks WHERE agent_id=? ORDER BY status', agent).all()
  expect(tasks.results).toEqual([{ status: 'pending' }, { status: 'waiting_input' }])

  // A daemon elsewhere that picks the agent up makes it unavailable again.
  const normal = (await mintCliToken(env, user)).token
  await sql(db, 'UPDATE agents SET last_seen=1,sandbox_seen=1 WHERE id=?', agent).run()
  expect((await batchHeartbeat(request(normal), env, {})).status).toBe(200)
  expect(await listed()).toEqual([])
  await sql(db, 'UPDATE agents SET sandbox_seen=last_seen WHERE id=?', agent).run()
  expect((await call('PUT', crypto.randomUUID(), true)).status).toBe(200)
})
