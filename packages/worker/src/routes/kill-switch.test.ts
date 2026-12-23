import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import worker from '../index.js'
import { mintCliToken } from '../auth.js'
import { db, fixture, setupGraphHarness, teardownGraphHarness } from '../graph/test-harness.js'
import type { Env } from '../types.js'

vi.mock('cloudflare:workers', () => ({ DurableObject: class {} }))

beforeAll(setupGraphHarness, 60_000)
afterAll(teardownGraphHarness)

const env = () => ({ DB: db, POLL_CACHE: { get: async () => '9999999999999', put: async () => {} } }) as unknown as Env
const ctx = { waitUntil() {}, passThroughOnException() {} } as unknown as ExecutionContext

async function setup() {
  const { team, user, agent } = await fixture()
  const token = (await mintCliToken(env(), user)).token
  const send = (method: string, path: string, body?: unknown, headers: Record<string, string> = {}, bearer = token) =>
    worker.fetch(new Request('https://api.example.com' + path, {
      method, headers: { Authorization: 'Bearer ' + bearer, ...headers }, body: body === undefined ? undefined : JSON.stringify(body),
    }), env(), ctx)
  const addAgent = async (teamId = team) => {
    const id = crypto.randomUUID()
    await db.prepare("INSERT INTO agents(id,team_id,name,status,created_at) VALUES(?,?,?,'idle',1)").bind(id, teamId, id).run()
    return id
  }
  const addMember = async (role: string) => {
    const id = crypto.randomUUID()
    await db.batch([
      db.prepare('INSERT INTO users(id,firebase_uid,email,created_at) VALUES(?,?,?,0)').bind(id, id, id),
      db.prepare('INSERT INTO team_members(team_id,user_id,role,joined_at) VALUES(?,?,?,0)').bind(team, id, role),
    ])
    return { id, token: (await mintCliToken(env(), id)).token }
  }
  const beat = async (ids = [agent], bearer = token, headers = {}) => {
    // Heartbeats closer together than the rate limit would get a 429.
    await db.prepare('UPDATE agents SET last_seen=NULL WHERE team_id=?').bind(team).run()
    return send('POST', '/daemon/heartbeat/batch', { agents: ids.map(id => ({ id, status: 'idle', active_tasks: [], daemon_device: 'mac' })) }, headers, bearer)
  }
  const killed = async (ids?: string[], bearer?: string) => {
    const body = await (await beat(ids, bearer)).json<{ agents: { kill?: boolean }[] }>()
    return body.agents.map(a => a.kill === true)
  }
  const set = (scope: string, enabled: boolean, agent_id?: string, bearer?: string) =>
    send('PUT', `/teams/${team}/kill-switch`, { scope, enabled, agent_id }, {}, bearer)
  return { team, user, agent, send, addAgent, addMember, beat, killed, set }
}

describe('kill switch', () => {
  it('stops daemons of a project, including agents added while it is on, until it is off', async () => {
    const s = await setup()
    expect(await s.killed()).toEqual([false])
    expect(await (await s.set('project', true)).json()).toMatchObject({ project: true, account: false, can_manage: true })
    expect(await (await s.beat()).json()).toEqual({ agents: [{ agent_id: s.agent, ok: true, kill: true, reset: true, stop_pulling: true }] })
    const added = await s.addAgent()
    expect(await s.killed([added])).toEqual([true])
    await s.set('project', false)
    expect(await s.killed([s.agent, added])).toEqual([false, false])
  })

  it('stops the whole daemon that runs a switched-off agent, and no other', async () => {
    const s = await setup()
    const other = await s.addAgent()
    expect(await (await s.set('agent', true, s.agent)).json()).toMatchObject({
      project: false, agents: [{ id: s.agent, enabled: true }, { id: other, enabled: false }],
    })
    expect(await s.killed([other, s.agent])).toEqual([true, true])
    expect(await s.killed([other])).toEqual([false])
  })

  it("stops only the account owner's daemons", async () => {
    const s = await setup()
    const member = await s.addMember('member')
    expect((await s.set('account', true, undefined, member.token)).status).toBe(200)
    expect(await s.killed([s.agent], member.token)).toEqual([true])
    expect(await s.killed()).toEqual([false])
  })

  it('lets only owners and maintainers switch projects and agents, and only their own', async () => {
    const s = await setup(), elsewhere = await setup()
    const member = await s.addMember('member'), maintainer = await s.addMember('maintainer')
    expect((await s.set('project', true, undefined, member.token)).status).toBe(403)
    expect((await s.set('agent', true, s.agent, member.token)).status).toBe(403)
    expect((await s.set('project', true, undefined, maintainer.token)).status).toBe(200)
    expect((await s.set('agent', true, elsewhere.agent)).status).toBe(404)
    expect((await elsewhere.send('GET', `/teams/${s.team}/kill-switch`)).status).toBe(404)
    expect((await s.set('everything', true)).status).toBe(400)
    expect((await s.send('PUT', `/teams/${s.team}/kill-switch`, { scope: 'project' })).status).toBe(400)
  })

  it('answers with kill even when the daemon would get a 304 or a 429', async () => {
    const s = await setup()
    const etag = (await s.beat()).headers.get('ETag')!
    expect((await s.beat([s.agent], undefined, { 'If-None-Match': etag })).status).toBe(304)
    await s.set('project', true)
    await db.prepare('UPDATE agents SET last_seen=? WHERE id=?').bind(Date.now(), s.agent).run()
    const res = await s.send('POST', '/daemon/heartbeat/batch', { agents: [{ id: s.agent, status: 'idle' }] }, { 'If-None-Match': etag })
    expect(res.status).toBe(200)
    expect(await res.json()).toMatchObject({ agents: [{ kill: true }] })
  })

  it('refuses every other daemon request while it is on', async () => {
    const s = await setup()
    const calls = () => Promise.all([
      s.send('GET', '/daemon/portal/poll', undefined, { 'X-TSQ-Agent': s.agent }),
      s.send('GET', `/daemon/user/skills?agent_id=${s.agent}`),
    ])
    expect((await calls()).map(r => r.status)).toEqual([200, 200])
    await s.set('agent', true, s.agent)
    expect((await calls()).map(r => r.status)).toEqual([403, 403])
  })

  it("closes the daemon's sessions and leaves its tasks waiting for a reply", async () => {
    const s = await setup()
    const seed = async (status: string, device: string, unread = false) => {
      const id = crypto.randomUUID()
      await db.batch([
        db.prepare("INSERT INTO tasks(id,team_id,agent_id,sender_id,subject,status,created_at) VALUES(?,?,?,?,'s','pending',0)").bind(id, s.team, s.agent, s.user),
        db.prepare("INSERT INTO sessions(id,task_id,agent_id,status,started_at,daemon_device) VALUES(?,?,?,'running',0,?)").bind(id, id, s.agent, device),
        db.prepare("INSERT INTO messages(id,task_id,sender_id,role,body,created_at,delivered_at) VALUES(?,?,?,'user','b',0,?)").bind(id, id, s.user, unread ? null : 1),
        db.prepare('UPDATE tasks SET status=? WHERE id=?').bind(status, id),
      ])
      return id
    }
    await db.prepare('UPDATE agents SET max_parallel_tasks=0,parallel_capable=1 WHERE id=?').bind(s.agent).run()
    const ids = [await seed('running', 'mac'), await seed('waiting_input', 'mac', true), await seed('wrapping_up', 'mac'), await seed('running', 'other')]
    await db.prepare("INSERT INTO portals(id,team_id,agent_id,sender_id,status,created_at) VALUES(?,?,?,?,'running',0)").bind(ids[0], s.team, s.agent, s.user).run()
    await s.set('project', true)
    await s.beat()
    const state = await Promise.all(ids.map(id => db.prepare('SELECT t.status, s.closed_at IS NOT NULL AS closed FROM tasks t JOIN sessions s ON s.task_id=t.id WHERE t.id=?').bind(id).first()))
    expect(state).toEqual([
      { status: 'waiting_input', closed: 1 }, { status: 'pending', closed: 1 }, { status: 'done', closed: 1 }, { status: 'running', closed: 0 },
    ])
    expect(await db.prepare('SELECT status FROM portals WHERE id=?').bind(ids[0]).first('status')).toBe('done')
    expect(await db.prepare('SELECT status FROM agents WHERE id=?').bind(s.agent).first('status')).toBe('offline')
  })
})
