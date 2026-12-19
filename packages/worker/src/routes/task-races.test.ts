// Interleavings found by the TLA-ts models in ../../models, replayed against the real
// handlers and a real D1. Each `during` hook runs between a handler's read and its write.
import { describe, it, expect, beforeAll, afterAll } from 'vitest'
import type { AuthContext, DaemonContext, Env } from '../types.js'
import { db, fixture, setupGraphHarness, teardownGraphHarness } from '../graph/test-harness.js'
import { processAgentHeartbeat, sessionClose, sessionNotify, sessionOpen } from './daemon.js'
import { create as createMessage } from './messages.js'
import { browserClose, daemonOpen } from './portals.js'
import { closeTask } from './tasks.js'

beforeAll(setupGraphHarness, 60_000)
afterAll(teardownGraphHarness)

type During = { sql: string; run: () => Promise<unknown> }

/** The real D1, except that `during.run` finishes just before the first statement matching `during.sql` runs. */
function racingDB(during?: During): D1Database {
  let pending = during
  const before = async (sqls: string[]) => {
    if (!pending || !sqls.some(sql => sql.includes(pending!.sql))) return
    const { run } = pending
    pending = undefined
    await run()
  }
  const wrap = (sql: string, real: D1PreparedStatement): D1PreparedStatement => ({
    real,
    sql,
    bind: (...args: unknown[]) => wrap(sql, real.bind(...args)),
    first: async () => { await before([sql]); return real.first() },
    all: async () => { await before([sql]); return real.all() },
    run: async () => { await before([sql]); return real.run() },
  }) as unknown as D1PreparedStatement
  return {
    prepare: (sql: string) => wrap(sql, db.prepare(sql)),
    batch: async (statements: { real: D1PreparedStatement; sql: string }[]) => {
      await before(statements.map(s => s.sql))
      return db.batch(statements.map(s => s.real))
    },
  } as unknown as D1Database
}

const env = (during?: During) => ({ DB: racingDB(during), POLL_CACHE: { put: async () => undefined } }) as unknown as Env
const request = (path: string, body: unknown = {}) =>
  new Request(`https://api.example.com${path}`, { method: 'POST', body: JSON.stringify(body) })

async function seed(status: string, withSession = true) {
  const { team, user, agent } = await fixture()
  const task = crypto.randomUUID()
  const session = crypto.randomUUID()
  await db.prepare('INSERT INTO tasks(id,team_id,agent_id,sender_id,subject,status,created_at) VALUES(?,?,?,?,?,?,0)')
    .bind(task, team, agent, user, 'Subject', status).run()
  if (withSession) {
    await db.prepare("INSERT INTO sessions(id,task_id,agent_id,status,started_at) VALUES(?,?,?,'running',0)")
      .bind(session, task, agent).run()
  }
  const auth = { userId: user, plan: 'pro' } as unknown as AuthContext
  const daemon = { agentId: agent, teamId: team } as unknown as DaemonContext
  return {
    team, user, agent, task, session, auth, daemon,
    close: () => closeTask(request(`/tasks/${task}/close`), env(), {}, auth),
    detach: () => sessionClose(request('/daemon/session/close', { session_id: session, status: 'detached' }), env(), {}, daemon),
    status: async () => (await db.prepare('SELECT status FROM tasks WHERE id=?').bind(task).first<{ status: string }>())?.status,
  }
}

describe('a task the user closed stays closed', () => {
  it('when the agent finishes its turn before the next heartbeat', async () => {
    const t = await seed('running')
    await t.close()
    const res = await sessionNotify(request('/daemon/session/notify', { session_id: t.session, message: 'Finished' }), env(), {}, t.daemon)
    expect(res.status).toBe(200)
    expect(await t.status()).toBe('done')
    // The daemon is told to end the CLI on its next poll.
    const beat = await processAgentHeartbeat(env(), t.agent, t.team, 'waiting_input', undefined, 1, 60_000, false, 0, t.task, true)
    expect(beat.close).toBe(true)
  })

  it.each(['waiting_input', 'crashed'])('when the daemon reports the session as %s', async (status) => {
    const t = await seed('running')
    await t.close()
    await sessionClose(request('/daemon/session/close', { session_id: t.session, status }), env(), {}, t.daemon)
    expect(await t.status()).toBe('done')
  })

  it('when the daemon opens a session it was offered earlier', async () => {
    const t = await seed('pending', false)
    await t.close()
    await sessionOpen(request('/daemon/session/open', { task_id: t.task }), env(), {}, t.daemon)
    expect(await t.status()).toBe('done')
    const beat = await processAgentHeartbeat(env(), t.agent, t.team, 'running', undefined, 1, 60_000, false, 0, t.task, true)
    expect(beat.cancel).toBe(true)
  })

  it('when it is closed while a reply is being stored', async () => {
    const t = await seed('waiting_input', false)
    const during = { sql: 'INSERT INTO messages', run: t.close }
    await createMessage(request(`/tasks/${t.task}/messages`, { body: 'One more thing' }), env(during), {}, t.auth)
    expect(await t.status()).toBe('done')
  })

  it('when it is closed while a heartbeat syncs its status', async () => {
    const t = await seed('waiting_input')
    const during = { sql: 'UPDATE tasks SET status', run: t.close }
    await processAgentHeartbeat(env(during), t.agent, t.team, 'running', undefined, 1, 60_000, false, 0, t.task, true)
    expect(await t.status()).toBe('done')
  })

  it('when it is closed while the CLI process detaches', async () => {
    const t = await seed('waiting_input')
    const during = { sql: 'UPDATE sessions SET status', run: t.close }
    await sessionClose(request('/daemon/session/close', { session_id: t.session, status: 'detached' }), env(during), {}, t.daemon)
    expect(await t.status()).toBe('done')
  })
})

describe('a reply is never stranded', () => {
  it('reopens the task when the CLI process went away while the reply was being stored', async () => {
    const t = await seed('running')
    const during = { sql: 'INSERT INTO messages', run: t.detach }
    await createMessage(request(`/tasks/${t.task}/messages`, { body: 'Please continue' }), env(during), {}, t.auth)
    expect(await t.status()).toBe('pending')
  })

  it('keeps the task pending when the CLI process goes away while a heartbeat hands the reply out', async () => {
    const t = await seed('waiting_input')
    await db.prepare("INSERT INTO messages(id,task_id,sender_id,role,body,created_at) VALUES(?,?,?,'user','Please continue',0)")
      .bind(crypto.randomUUID(), t.task, t.user).run()
    const during = { sql: 'UPDATE tasks SET status', run: t.detach }
    const beat = await processAgentHeartbeat(env(during), t.agent, t.team, 'waiting_input', undefined, 1, 60_000, false, 0, t.task, true)
    expect(beat.replies).toHaveLength(1)
    expect(await t.status()).toBe('pending')
  })

  it('still shows the task as running when its session is live', async () => {
    const t = await seed('waiting_input')
    await processAgentHeartbeat(env(), t.agent, t.team, 'running', undefined, 1, 60_000, false, 0, t.task, true)
    expect(await t.status()).toBe('running')
  })
})

describe('portals', () => {
  it('stays closed when the browser closes it while the daemon opens it', async () => {
    const t = await seed('pending', false)
    const portal = crypto.randomUUID()
    await db.prepare("INSERT INTO portals(id,team_id,agent_id,sender_id,status,created_at) VALUES(?,?,?,?,'pending',0)")
      .bind(portal, t.team, t.agent, t.user).run()
    const during = { sql: 'UPDATE portals SET status', run: () => browserClose(request(`/portals/${portal}/close`), env(), {}, t.auth) }
    const res = await daemonOpen(request('/daemon/portals/open', { portal_id: portal, session_id: portal }), env(during), {}, t.daemon)
    expect(await res.json()).toEqual({ ok: true, close_now: true })
    const row = await db.prepare('SELECT status FROM portals WHERE id=?').bind(portal).first<{ status: string }>()
    expect(row?.status).toBe('done')
  })
})
