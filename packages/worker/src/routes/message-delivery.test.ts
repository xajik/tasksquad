import { describe, it, expect } from 'vitest'
import type { Env, DaemonContext } from '../types.js'
import { processAgentHeartbeat, messagesDelivered } from './daemon.js'
import { parseStatusFrame, statusFrame, STATUS_MAX_CHARS } from '../terminal/relay.js'

function norm(sql: string) { return sql.replace(/\s+/g, ' ').trim() }

type Stmt = { sql: string; args: unknown[] }

// A recording D1 fake: the task row, its undelivered follow-ups and nothing else.
function fakeDB(opts: { taskStatus: string; pending: { id: string; body: string }[] }) {
  const batches: Stmt[][] = []
  const reads: Stmt[] = []
  const db = {
    prepare(sql: string) {
      let args: unknown[] = []
      const stmt = {
        sql: norm(sql),
        get args() { return args },
        bind(...a: unknown[]) { args = a; return stmt },
        async first() {
          if (stmt.sql.startsWith('SELECT status, settings, close_steps FROM tasks')) {
            return { status: opts.taskStatus, settings: null, close_steps: null }
          }
          if (stmt.sql.startsWith('SELECT task_id FROM sessions WHERE id = ? AND agent_id = ?')) {
            return args[0] === 'sess-1' && args[1] === 'agent-1' ? { task_id: 'task-1' } : null
          }
          throw new Error(`FakeDB: unexpected first(): ${stmt.sql}`)
        },
        async all() {
          reads.push({ sql: stmt.sql, args })
          if (stmt.sql.startsWith('SELECT id, body FROM messages')) {
            const limit = args[2] as number
            return { results: opts.pending.slice(0, limit) }
          }
          if (stmt.sql.startsWith('SELECT id, message_id, filename')) return { results: [] }
          throw new Error(`FakeDB: unexpected all(): ${stmt.sql}`)
        },
      }
      return stmt
    },
    async batch(stmts: Stmt[]) {
      batches.push(stmts.map(s => ({ sql: s.sql, args: s.args })))
      return stmts.map(() => ({ meta: { changes: 2 } }))
    },
  }
  return { db, batches, reads }
}

const env = (db: unknown) => ({ DB: db }) as unknown as Env
const follow = [{ id: 'm1', body: 'first' }, { id: 'm2', body: 'second' }, { id: 'm3', body: 'third' }]

describe('heartbeat follow-up delivery', () => {
  it('hands a live-input daemon every undelivered follow-up mid-turn without marking them delivered', async () => {
    const { db, batches } = fakeDB({ taskStatus: 'running', pending: follow })
    const res = await processAgentHeartbeat(env(db), 'agent-1', 'team-1', 'running', undefined, 0, 60_000, false, 0, 'task-1', true)
    expect((res.replies as { id: string }[]).map(r => r.id)).toEqual(['m1', 'm2', 'm3'])
    expect(res.reply).toBeUndefined()
    // Running stays running and delivery waits for the daemon's ack.
    expect(batches).toHaveLength(0)
  })

  it('wakes a waiting live-input agent and still waits for the ack', async () => {
    const { db, batches } = fakeDB({ taskStatus: 'waiting_input', pending: follow })
    const res = await processAgentHeartbeat(env(db), 'agent-1', 'team-1', 'waiting_input', undefined, 0, 60_000, false, 0, 'task-1', true)
    expect(res.replies).toHaveLength(3)
    expect(batches).toHaveLength(1)
    expect(batches[0].some(s => s.sql.startsWith('UPDATE tasks SET status = ?') && s.args[0] === 'running')).toBe(true)
    expect(batches[0].some(s => s.sql.includes('delivered_at'))).toBe(false)
  })

  it('gives an older daemon the oldest follow-up only, marked delivered, so the rest follow on later turns', async () => {
    const { db, batches } = fakeDB({ taskStatus: 'waiting_input', pending: follow })
    const res = await processAgentHeartbeat(env(db), 'agent-1', 'team-1', 'waiting_input', undefined, 0, 60_000, false, 0, 'task-1', false)
    expect(res.reply).toBe('first')
    expect(res.replies).toBeUndefined()
    const mark = batches[0].find(s => s.sql.startsWith('UPDATE messages SET delivered_at'))
    expect(mark?.args).toEqual([0, 'm1'])
  })

  it('never hands an older daemon a follow-up while it is running', async () => {
    const { db, reads } = fakeDB({ taskStatus: 'running', pending: follow })
    const res = await processAgentHeartbeat(env(db), 'agent-1', 'team-1', 'running', undefined, 0, 60_000, false, 0, 'task-1', false)
    expect(res.reply).toBeUndefined()
    expect(res.replies).toBeUndefined()
    expect(reads.some(r => r.sql.startsWith('SELECT id, body FROM messages'))).toBe(false)
  })
})

describe('messagesDelivered', () => {
  const daemon = { agentId: 'agent-1', teamId: 'team-1' } as unknown as DaemonContext
  const post = (db: unknown, body: unknown) => messagesDelivered(
    new Request('https://api.example.com/daemon/messages/delivered', { method: 'POST', body: JSON.stringify(body) }), env(db), {}, daemon)

  it('marks only this task\'s messages and shows the task as running', async () => {
    const { db, batches } = fakeDB({ taskStatus: 'running', pending: [] })
    const res = await post(db, { session_id: 'sess-1', message_ids: ['m1', 'm2'] })
    expect(res.status).toBe(200)
    const [mark, task] = batches[0]
    expect(mark.sql).toContain('WHERE task_id = ?2')
    expect(mark.args).toEqual([expect.any(Number), 'task-1', '["m1","m2"]'])
    expect(task.sql.startsWith('UPDATE tasks SET status = ?')).toBe(true)
    expect(task.args.slice(0, 2)).toEqual(['running', 'task-1'])
  })

  it('refuses another agent\'s session and empty acks', async () => {
    const { db, batches } = fakeDB({ taskStatus: 'running', pending: [] })
    expect((await post(db, { session_id: 'sess-other', message_ids: ['m1'] })).status).toBe(404)
    expect((await post(db, { session_id: 'sess-1', message_ids: [] })).status).toBe(400)
    expect(batches).toHaveLength(0)
  })
})

describe('relay status frames', () => {
  it('reads a daemon status frame and caps its length', () => {
    expect(parseStatusFrame('{"t":"status","text":"Editing api.ts"}')).toBe('Editing api.ts')
    expect(parseStatusFrame('{"t":"status","text":""}')).toBe('')
    expect(parseStatusFrame(JSON.stringify({ t: 'status', text: 'x'.repeat(500) }))?.length).toBe(STATUS_MAX_CHARS)
  })

  it('ignores anything that is not a status frame', () => {
    expect(parseStatusFrame('__ping__')).toBeNull()
    expect(parseStatusFrame('{"t":"msg","id":"m1","body":"hi"}')).toBeNull()
    expect(parseStatusFrame('{"t":"status","text":42}')).toBeNull()
  })

  it('tells viewers whether the daemon is connected', () => {
    expect(JSON.parse(statusFrame('Thinking…', true))).toMatchObject({ t: 'status', text: 'Thinking…', live: true })
  })
})
