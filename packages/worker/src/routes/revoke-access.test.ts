import { afterAll, beforeAll, describe, expect, it, vi } from 'vitest'
import worker from '../index.js'
import { mintCliToken, sha256 } from '../auth.js'
import { db, fixture, setupGraphHarness, teardownGraphHarness } from '../graph/test-harness.js'
import type { Env } from '../types.js'

vi.mock('cloudflare:workers', () => ({ DurableObject: class {} }))

beforeAll(setupGraphHarness, 60_000)
afterAll(teardownGraphHarness)

const relays: string[] = []
const env = () => ({
  DB: db, POLL_CACHE: { get: async () => '9999999999999', put: async () => {} },
  TERMINAL_RELAY: { idFromName: (id: string) => id, get: (id: string) => ({ fetch: async (url: string) => { relays.push(id + new URL(url).search); return new Response() } }) },
}) as unknown as Env

async function setup() {
  const { team, user, agent } = await fixture()
  const old = Date.now() - 60_000
  const token = (await mintCliToken(env(), user, old)).token
  const send = async (method: string, path: string, body?: unknown, bearer = token, headers: Record<string, string> = {}) => {
    const waits: Promise<unknown>[] = []
    const res = await worker.fetch(new Request('https://api.example.com' + path, {
      method, headers: { Authorization: 'Bearer ' + bearer, ...headers }, body: body === undefined ? undefined : JSON.stringify(body),
    }), env(), { waitUntil: (p: Promise<unknown>) => { waits.push(p) }, passThroughOnException() {} } as unknown as ExecutionContext)
    await Promise.all(waits)
    return res
  }
  const addAgent = async () => {
    const id = crypto.randomUUID()
    await db.prepare("INSERT INTO agents(id,team_id,name,status,created_at) VALUES(?,?,?,'idle',1)").bind(id, team, id).run()
    return id
  }
  const beat = async (ids = [agent], bearer = token, device = 'mac') => {
    await db.prepare('UPDATE agents SET last_seen=NULL WHERE team_id=?').bind(team).run()
    const res = await send('POST', '/daemon/heartbeat/batch', { agents: ids.map(id => ({ id, status: 'idle', active_tasks: [], daemon_device: device })) }, bearer)
    return { status: res.status, body: await res.json<any>() }
  }
  // The web session that revokes: not a daemon token, so revoking does not sign it out.
  const web = (await mintCliToken(env(), user, old, 'iOS Portal')).token
  const revoke = (scope: string, agent_id?: string, bearer = web) => send('POST', `/teams/${team}/revoke-access`, { scope, agent_id }, bearer)
  const notes = async (bearer = token, id = agent) => (await send('GET', '/daemon/notes', undefined, bearer, { 'X-TSQ-Agent': id })).status
  // A sign-in after the revocation, in a later millisecond.
  const signIn = async () => (await mintCliToken(env(), user, Date.now() + 5)).token
  return { team, user, agent, token, web, send, addAgent, beat, revoke, notes, signIn }
}

describe('revoke access', () => {
  it('logs daemons out on the next heartbeat, everywhere, until someone signs in again', async () => {
    const s = await setup()
    expect((await s.beat()).status).toBe(200)
    expect(await s.notes()).toBe(200)
    expect(await (await s.revoke('daemons')).json()).toMatchObject({ daemons_revoked_at: expect.any(Number) })
    expect(await s.beat()).toEqual({ status: 401, body: { error: 'access_revoked' } })
    expect(await s.notes()).toBe(401)
    // The token is refused outside daemon routes too, and cannot renew itself.
    expect((await s.send('GET', '/teams')).status).toBe(401)
    expect((await s.send('POST', '/auth/cli-token')).status).toBe(401)
    expect((await s.send('GET', '/teams', undefined, s.web)).status).toBe(200)
    const fresh = await s.signIn()
    expect((await s.beat([s.agent], fresh)).status).toBe(200)
    expect(await s.notes(fresh)).toBe(200)
  })

  it('does not let any other old sign-in become a daemon login', async () => {
    const s = await setup()
    await s.revoke('daemons')
    expect((await s.send('POST', '/auth/cli-token', undefined, s.web)).status).toBe(401)
    expect((await s.beat([s.agent], s.web)).status).toBe(401)
    expect(await (await s.send('GET', '/me/daemon-login', undefined, s.web)).json()).toEqual({ sign_in_again: true })
    expect(await (await s.send('GET', '/me/daemon-login', undefined, await s.signIn())).json()).toEqual({ sign_in_again: false })
  })

  it('refuses one agent and leaves the others of the same daemon alone', async () => {
    const s = await setup()
    const other = await s.addAgent()
    expect((await s.revoke('agent', s.agent)).status).toBe(200)
    const { status, body } = await s.beat([s.agent, other])
    expect(status).toBe(200)
    expect(body.agents[0]).toEqual({ agent_id: s.agent, ok: true, stop_pulling: true })
    expect(body.agents[1].stop_pulling).toBeFalsy()
    expect([await s.notes(), await s.notes(s.token, other)]).toEqual([403, 200])
    // A renewed token is no newer than its sign-in.
    const renewed = (await (await s.send('POST', '/auth/cli-token')).json<{ token: string }>()).token
    expect(await s.notes(renewed)).toBe(403)
    expect(await s.notes(await s.signIn())).toBe(200)
  })

  it('covers every agent of a project, for owners and maintainers only', async () => {
    const s = await setup()
    const other = await s.addAgent()
    const id = crypto.randomUUID()
    await db.batch([
      db.prepare('INSERT INTO users(id,firebase_uid,email,created_at) VALUES(?,?,?,0)').bind(id, id, id),
      db.prepare("INSERT INTO team_members(team_id,user_id,role,joined_at) VALUES(?,?,'member',0)").bind(s.team, id),
    ])
    const member = (await mintCliToken(env(), id, Date.now() - 60_000)).token
    expect((await s.revoke('project', undefined, member)).status).toBe(403)
    expect((await s.revoke('agent', s.agent, member)).status).toBe(403)
    // A member's own revocation leaves the owner's daemons alone.
    expect((await s.revoke('daemons', undefined, member)).status).toBe(200)
    expect((await s.beat()).status).toBe(200)
    await s.revoke('project')
    expect((await s.beat([s.agent, other])).body.agents.map((a: any) => a.stop_pulling)).toEqual([true, true])
  })

  it('rejects what it does not know', async () => {
    const s = await setup()
    expect((await s.revoke('everything')).status).toBe(400)
    expect((await s.revoke('agent')).status).toBe(400)
    expect((await s.revoke('agent', 'nope')).status).toBe(404)
  })

  it('still delivers a kill switch to a revoked daemon', async () => {
    const s = await setup()
    await s.send('PUT', `/teams/${s.team}/kill-switch`, { scope: 'project', enabled: true }, s.web)
    await s.revoke('daemons')
    expect((await s.beat()).body.agents[0].kill).toBe(true)
  })

  it('covers sandboxes, until they are connected again after a new sign-in', async () => {
    const s = await setup()
    const device = crypto.randomUUID(), other = await s.addAgent()
    const box = 'tsq_box_' + crypto.randomUUID()
    await db.prepare('UPDATE agents SET sandbox_id=?,sandbox_owner=?,sandbox_hash=? WHERE id IN (?,?)')
      .bind(device, s.user, await sha256(box), s.agent, other).run()
    expect((await s.beat([s.agent, other], box, device)).status).toBe(200)
    await s.revoke('agent', s.agent)
    expect((await s.beat([s.agent, other], box, device)).body.agents.map((a: any) => !!a.stop_pulling)).toEqual([true, false])
    expect([await s.notes(box), await s.notes(box, other)]).toEqual([403, 200])
    await s.revoke('daemons')
    expect(await s.beat([s.agent, other], box, device)).toEqual({ status: 401, body: { error: 'access_revoked' } })
    expect(await s.notes(box, other)).toBe(401)
    const connect = (bearer: string) => s.send('PUT', `/teams/${s.team}/sandboxes/${s.agent}`, { device }, bearer)
    expect((await connect(s.web)).status).toBe(403)
    await new Promise(r => setTimeout(r, 10))
    const { token } = await (await connect(await s.signIn())).json<{ token: string }>()
    expect((await s.beat([s.agent, other], token, device)).body.agents.map((a: any) => !!a.stop_pulling)).toEqual([false, false])
  })

  it('cuts open terminals: only the caller\'s own when they revoke their daemons', async () => {
    const s = await setup()
    const portal = crypto.randomUUID()
    await db.prepare(`INSERT INTO portals(id,team_id,agent_id,sender_id,session_id,status,created_at) VALUES(?1,?2,?3,?4,?1,'running',1)`).bind(portal, s.team, s.agent, s.user).run()
    await s.revoke('daemons')
    await s.revoke('agent', s.agent)
    expect(relays.filter(r => r.startsWith(portal))).toEqual([`${portal}?user=${s.user}`, portal])
  })
})
