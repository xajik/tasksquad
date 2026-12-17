import { afterAll, beforeAll, expect, it } from 'vitest'
import { db, fixture, setupGraphHarness, teardownGraphHarness } from '../graph/test-harness.js'
import { sql } from '../graph/store.js'
import * as notes from './notes.js'
import * as skills from './skills.js'
import * as memory from './memory.js'
import type { DaemonContext, Env } from '../types.js'

// Agent-session writes arrive through the daemon's /agent/* proxy as daemon
// requests: identity is the DaemonContext, the task is a header that is kept
// only when it belongs to that agent.

beforeAll(setupGraphHarness, 30_000)
afterAll(teardownGraphHarness)

async function setup() {
  const { agent, user, team } = await fixture()
  const task = crypto.randomUUID()
  await sql(db, "INSERT INTO tasks(id,team_id,agent_id,sender_id,subject,status,created_at) VALUES(?,?,?,?,'t','running',0)",
    task, team, agent, user).run()
  const env = { DB: db, POLL_CACHE: { get: async () => null, put: async () => undefined } } as unknown as Env
  const d: DaemonContext = { teamId: team, agentId: agent, userId: user, tokenId: '' }
  const req = (path: string, init: RequestInit & { task?: string } = {}) => new Request(`https://fixture${path}`, {
    ...init,
    headers: { 'Content-Type': 'application/json', ...(init.task ? { 'X-TSQ-Task': init.task } : {}) },
  })
  return { env, d, req, task, agent, user, team }
}

it('records the authoring agent and task on a note created from a session', async () => {
  const { env, d, req, task, agent, user, team } = await setup()
  const res = await notes.daemonCreate(req('/daemon/notes', {
    method: 'POST', task,
    body: JSON.stringify({ title: 'Findings', content: 'body', tags: ['infra', 'infra'], team_id: 'other', agent_id: 'spoof' }),
  }), env, {}, d)
  expect(res.status).toBe(201)
  const { id } = await res.json<{ id: string }>()
  const row = await db.prepare('SELECT team_id, author_id, agent_id, task_id FROM notes WHERE id=?').bind(id).first()
  expect(row).toEqual({ team_id: team, author_id: user, agent_id: agent, task_id: task })

  const got = await (await notes.daemonGet(req(`/daemon/notes/${id}`), env, {}, d)).json<any>()
  expect(got).toMatchObject({ title: 'Findings', agent_id: agent, agent_name: agent, tags: ['infra'] })
  const listed = await (await notes.daemonList(req('/daemon/notes?q=Find'), env, {}, d)).json<any>()
  expect(listed.notes.map((n: any) => n.id)).toContain(id)
})

it('drops a task header that belongs to another agent and scopes reads to the team', async () => {
  const a = await setup()
  const b = await setup()
  const res = await notes.daemonCreate(a.req('/daemon/notes', {
    method: 'POST', task: b.task, body: JSON.stringify({ title: 'x', content: '' }),
  }), a.env, {}, a.d)
  const { id, task_id } = await res.json<{ id: string; task_id: string | null }>()
  expect(task_id).toBeNull()
  expect((await notes.daemonGet(b.req(`/daemon/notes/${id}`), b.env, {}, b.d)).status).toBe(404)
  const listed = await (await notes.daemonList(b.req('/daemon/notes'), b.env, {}, b.d)).json<any>()
  expect(listed.notes.map((n: any) => n.id)).not.toContain(id)
})

it('rejects notes without a title or with bad tags', async () => {
  const { env, d, req } = await setup()
  const post = (body: unknown) => notes.daemonCreate(req('/daemon/notes', { method: 'POST', body: JSON.stringify(body) }), env, {}, d)
  expect((await post({ content: 'no title' })).status).toBe(400)
  expect((await post({ title: 't', tags: 'nope' })).status).toBe(400)
  expect((await post({ title: 't', content: 'x'.repeat(200_001) })).status).toBe(413)
})

it('records the agent on skills and lets the agent read them back by name', async () => {
  const { env, d, req, task, agent } = await setup()
  const res = await skills.daemonUpsert(req('/daemon/skills', {
    method: 'POST', task, body: JSON.stringify({ name: 'tsq-agent-auth-test', description: 'd', content: '# c' }),
  }), env, {}, d)
  expect(res.status).toBe(201)
  const got = await (await skills.daemonList(req('/daemon/skills?name=tsq-agent-auth-test'), env, {}, d)).json<any>()
  expect(got).toMatchObject({ name: 'tsq-agent-auth-test', content: '# c', agent_id: agent, agent_name: agent })
  const row = await db.prepare('SELECT task_id FROM skills WHERE id=?').bind(got.id).first()
  expect(row).toEqual({ task_id: task })
  const listed = await (await skills.daemonList(req('/daemon/skills'), env, {}, d)).json<any>()
  expect(listed.skills.find((s: any) => s.name === 'tsq-agent-auth-test')).not.toHaveProperty('content')
  expect((await skills.daemonList(req('/daemon/skills?name=missing'), env, {}, d)).status).toBe(404)
})

it('records the task on memory pushed from a session', async () => {
  const { env, d, req, task, agent } = await setup()
  const res = await memory.daemonPush(req('/daemon/memory', {
    method: 'POST', task, body: JSON.stringify({ category: 'architecture', title: 'T', content: 'C' }),
  }), env, {}, d)
  expect(res.status).toBe(201)
  const { id } = await res.json<{ id: string }>()
  expect(await db.prepare('SELECT agent_id, task_id FROM memory WHERE id=?').bind(id).first()).toEqual({ agent_id: agent, task_id: task })
})
