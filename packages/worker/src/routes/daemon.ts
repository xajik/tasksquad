import { extractApprovalRequest } from '../approval.js'
import type { Role } from '../graph/contracts.js'
import { bindStatement, intake, releaseAgentStatements, closeSessionStatements, SESSION_END_STEPS, EXECUTION_ROLES } from '../graph/engine.js'
import { bumpInboxVersion } from '../inbox_version.js'
import { ulid } from 'ulidx'
import { S3Client, PutObjectCommand } from '@aws-sdk/client-s3'
import { getSignedUrl } from '@aws-sdk/s3-request-presigner'
import { closeStepsFor, isSandboxed } from './sandboxes.js'
import { killSwitchOn, stopAgentStatements } from './kill-switch.js'
import { daemonsRevoked, json, err, sandboxAuth, withDaemonBatchAuth, withFirebaseAuth } from '../auth.js'
import type { Env, DaemonContext } from '../types.js'
import { importMasterKey, unwrapDEK, exportKey } from '../crypto.js'
import { sendFCMNotification } from '../fcm.js'
import { getCombinedInboxVersion } from '../inbox_version.js'
import { calculateNextRun, type ConveyorRow } from './conveyors.js'
import { TaskStatus, AgentStatus, SessionStatus, AgentMode, MessageType, TASK_IS_OPEN, TASK_HAS_LIVE_SESSION } from '../statuses.js'
import { onTaskDone } from '../planner/hook.js'
import { readMessageAttachment, fetchAttachmentsForMessages, ATTACHMENT_MAX_PER_MESSAGE, agentKeyPrefix, sanitizeFilename, isAgentUploadKey } from './helpers.js'

function truncate(text: string, maxLen = 80): string {
  return text.slice(0, maxLen) + (text.length > maxLen ? '…' : '')
}

export function injectCaveman(body: string, settings: string | null): string {
  if (!settings) return body
  try {
    const s = JSON.parse(settings)
    if (!s?.save_tokens?.enabled) return body
    const level = s.save_tokens.level ?? 'full'
    return `Instruction: use caveman skill to save tokens. /caveman ${level}.\n\n${body}`
  } catch {
    return body
  }
}

async function notifyTeamMembers(env: Env, taskId: string, title: string, body: string): Promise<void> {
  try {
    const task = await env.DB
      .prepare('SELECT team_id FROM tasks WHERE id = ?')
      .bind(taskId)
      .first<{ team_id: string | null }>()
    if (!task?.team_id) return

    // Notify all members of the team who have registered push tokens
    const { results: tokens } = await env.DB
      .prepare(`
        SELECT t.token
        FROM push_tokens t
        JOIN team_members m ON m.user_id = t.user_id
        WHERE m.team_id = ?
      `)
      .bind(task.team_id)
      .all<{ token: string }>()
    
    if (!tokens.length) return

    await Promise.all(tokens.map(r =>
      sendFCMNotification(env.FIREBASE_SERVICE_ACCOUNT_KEY, env.FIREBASE_PROJECT_ID, r.token, title, body, taskId)
        .catch(e => console.error('[fcm] token push failed:', e))
    ))
  } catch (e) {
    console.error('[fcm] notifyTeamMembers failed:', e)
  }
}


/** Providers whose CLI session the daemon knows how to resume ('gemini': daemons up to 0.3.34). */
const RESUMABLE_PROVIDERS = new Set(['claude-code', 'codex', 'agy', 'gemini', 'opencode', 'pi'])
const RESUME_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$/

/**
 * Validates the provider CLI session a daemon reports for a task. The id ends up
 * on the daemon's command line (`claude --resume <id>`), so only plain ids for
 * known providers are stored; anything else is dropped.
 */
export function parseResume(provider: unknown, sessionId: unknown): { provider: string; session_id: string } | null {
  if (typeof provider !== 'string' || typeof sessionId !== 'string') return null
  if (!RESUMABLE_PROVIDERS.has(provider) || !RESUME_ID_RE.test(sessionId)) return null
  return { provider, session_id: sessionId }
}

const HEARTBEAT_MIN_INTERVAL_MS = 45_000
// Base poll interval + up to 5 s of random jitter to spread agent traffic.
const POLL_BASE_MS = 60_000
const POLL_JITTER_MS = 5_000
// Most follow-ups handed to a live-input daemon in one heartbeat; the rest go next time.
const LIVE_REPLY_BATCH = 20

/** Response with Cache-Control + ETag headers for the polling endpoint. */
function hbJson(data: unknown, version: string, status = 200): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      'Content-Type': 'application/json',
      'Cache-Control': 'private, no-cache',
      'ETag': `"${version}"`,
    },
  })
}

/** 304 Not Modified — inbox version unchanged, daemon reuses cached response. */
function hb304(version: string): Response {
  return new Response(null, {
    status: 304,
    headers: {
      'Cache-Control': 'private, no-cache',
      'ETag': `"${version}"`,
    },
  })
}

/** Per-agent heartbeat logic for the batch handler. */
export async function processAgentHeartbeat(
  env: Env,
  agentId: string,
  teamId: string,
  agentStatus: string,
  agentRow: { last_seen: number | null; reset_pending: number; paused: number } | undefined,
  now: number,
  nextPollMs: number,
  portalActive: boolean,
  daemonUptimeMs: number = 0,
  reportedTask?: string,
  liveInput = false
): Promise<Record<string, unknown>> {
  if (agentRow?.reset_pending) {
    await env.DB.batch([
      env.DB.prepare("UPDATE agents SET reset_pending = 0, status = ? WHERE id = ?").bind(AgentStatus.Offline, agentId),
      env.DB.prepare("UPDATE agent_state SET mode = ?, updated_at = ? WHERE agent_id = ?").bind(AgentMode.Idle, now, agentId),
    ])
    return { agent_id: agentId, ok: true, reset: true }
  }

  if (agentRow?.paused) {
    return { agent_id: agentId, ok: true, stop_pulling: true }
  }

  if (agentStatus === AgentStatus.Running || agentStatus === AgentStatus.WaitingInput || agentStatus === AgentStatus.WrappingUp) {
    const state = reportedTask ? { current_task_id: reportedTask } : await env.DB
      .prepare('SELECT current_task_id FROM agent_state WHERE agent_id = ?')
      .bind(agentId)
      .first<{ current_task_id: string | null }>()

    if (state?.current_task_id) {
      const task = await env.DB
        .prepare('SELECT status, settings, close_steps FROM tasks WHERE id = ? AND agent_id = ?')
        .bind(state.current_task_id, agentId)
        .first<{ status: string; settings: string | null; close_steps: string | null }>()

      if (!task) return { cancel: true }
      {
        if (task.status === TaskStatus.WrappingUp && agentStatus === AgentStatus.WaitingInput) {
          let closeSteps: string[] = []
          try { closeSteps = task.close_steps ? JSON.parse(task.close_steps) : [] } catch { closeSteps = [] }
          return { agent_id: agentId, ok: true, close_steps: closeSteps, next_poll_ms: nextPollMs }
        }
        if (task.status === TaskStatus.Done && agentStatus === AgentStatus.WaitingInput) {
          return { agent_id: agentId, ok: true, close: true, next_poll_ms: nextPollMs }
        }
        if (task.status === TaskStatus.Done || task.status === TaskStatus.Failed || task.status === TaskStatus.Cancelled) {
          return { agent_id: agentId, ok: true, cancel: true, next_poll_ms: nextPollMs }
        }

        // SYNC: if daemon says it's running but DB says it's waiting_input, un-pause.
        if (agentStatus === AgentStatus.Running && task.status === TaskStatus.WaitingInput) {
          await env.DB.prepare(`UPDATE tasks SET status = ? WHERE id = ? AND ${TASK_IS_OPEN} AND ${TASK_HAS_LIVE_SESSION}`)
            .bind(TaskStatus.Running, state.current_task_id)
            .run()
        }
      }

      // Follow-ups the agent has not received yet. A live-input daemon takes them
      // mid-turn too and acks each one (POST /daemon/messages/delivered); until it
      // does, every heartbeat offers them again and the daemon drops ids it already
      // typed. An older daemon only reads one `reply` while waiting for input, so
      // it gets the oldest message, marked delivered here; the rest follow on its
      // next turns instead of being skipped.
      if (agentStatus === AgentStatus.WaitingInput || (liveInput && agentStatus === AgentStatus.Running)) {
        const pending = await env.DB
          .prepare(`
            SELECT id, body FROM messages
            WHERE task_id = ? AND role = 'user' AND delivered_at IS NULL
              AND (scheduled_at IS NULL OR scheduled_at <= ?)
            ORDER BY created_at ASC LIMIT ?
          `)
          .bind(state.current_task_id, now, liveInput ? LIVE_REPLY_BATCH : 1)
          .all<{ id: string; body: string }>()

        if (pending.results.length) {
          const ops: D1PreparedStatement[] = []
          if (agentStatus === AgentStatus.WaitingInput) {
            ops.push(
              env.DB.prepare("UPDATE agents SET status = ? WHERE id = ?").bind(AgentStatus.Running, agentId),
              env.DB.prepare("UPDATE agent_state SET mode = ?, updated_at = ? WHERE agent_id = ?").bind(AgentMode.Running, now, agentId),
              env.DB.prepare(`UPDATE tasks SET status = ? WHERE id = ? AND ${TASK_IS_OPEN} AND ${TASK_HAS_LIVE_SESSION}`).bind(TaskStatus.Running, state.current_task_id),
            )
          }
          if (!liveInput) {
            ops.push(env.DB.prepare('UPDATE messages SET delivered_at = ? WHERE id = ?').bind(now, pending.results[0].id))
          }
          if (ops.length) await env.DB.batch(ops)
          const attachments = await fetchAttachmentsForMessages(env, pending.results.map(m => m.id))

          if (liveInput) {
            return {
              agent_id: agentId,
              ok: true,
              replies: pending.results.map(m => {
                const atts = attachments.get(m.id) ?? []
                return { id: m.id, body: injectCaveman(m.body, task?.settings ?? null), ...(atts.length ? { attachments: atts } : {}) }
              }),
              next_poll_ms: nextPollMs,
            }
          }
          const reply = pending.results[0]
          const replyAttachments = attachments.get(reply.id) ?? []
          return {
            agent_id: agentId,
            ok: true,
            reply: injectCaveman(reply.body, task?.settings ?? null),
            ...(replyAttachments.length ? { reply_attachments: replyAttachments, reply_message_id: reply.id } : {}),
            next_poll_ms: nextPollMs,
          }
        }
      }
    }

    return { agent_id: agentId, ok: true, next_poll_ms: nextPollMs }
  }

  const graphRecoveryGuard = env.ACTION_GRAPH_ENABLED !== undefined ? ' AND NOT EXISTS (SELECT 1 FROM graph_attempts ga WHERE ga.task_id = tasks.id)' : ''
  // Idle: heal tasks left in 'running' or 'wrapping_up' state by a daemon crash/restart.
  // 'running' → reset to 'pending' so the task is retried.
  // 'wrapping_up' → set to 'done': close sequence is the final phase; just complete it.
  await env.DB.batch([
    env.DB.prepare(`
      UPDATE tasks SET
        status = CASE status WHEN ? THEN ? WHEN ? THEN ? END,
        completed_at = CASE status WHEN ? THEN ? ELSE NULL END
      WHERE id = (SELECT current_task_id FROM agent_state WHERE agent_id = ?)
        AND status IN (?, ?) ${graphRecoveryGuard}
    `).bind(TaskStatus.Running, TaskStatus.Pending, TaskStatus.WrappingUp, TaskStatus.Done, TaskStatus.WrappingUp, now, agentId, TaskStatus.Running, TaskStatus.WrappingUp),
    env.DB.prepare("UPDATE agent_state SET current_task_id = NULL, current_session = NULL, updated_at = ? WHERE agent_id = ? AND current_task_id IS NOT NULL")
      .bind(now, agentId),
  ])

  const graphDispatchGuard = env.ACTION_GRAPH_ENABLED !== undefined ? " AND (NOT EXISTS (SELECT 1 FROM graph_attempts ga WHERE ga.task_id=t.id) OR EXISTS (SELECT 1 FROM graph_attempts ga WHERE ga.task_id=t.id AND ga.status='pending'))" : ''
  // Idle: query for pending task
  const task = await env.DB
    .prepare(`SELECT t.id, t.subject, t.settings, t.resume_provider, t.resume_session_id FROM tasks t WHERE t.agent_id = ? AND t.status = ? ${graphDispatchGuard} ORDER BY t.created_at ASC LIMIT 1`)
    .bind(agentId, TaskStatus.Pending)
    .first<{ id: string; subject: string; settings: string | null; resume_provider: string | null; resume_session_id: string | null }>()

  if (task) return taskOffer(env, agentId, teamId, task, now, nextPollMs)
  return portalOffer(env, agentId, nextPollMs, portalActive, daemonUptimeMs)
}

type OfferedTask = { id: string; subject: string; settings: string | null; resume_provider: string | null; resume_session_id: string | null }

async function taskOffer(env: Env, agentId: string, teamId: string, task: OfferedTask, now: number, nextPollMs: number) {
  const msgRows = await env.DB
    .prepare("SELECT id, role, body FROM messages WHERE task_id = ? AND role IN ('user', 'agent') AND (scheduled_at IS NULL OR scheduled_at <= ?) ORDER BY created_at ASC")
    .bind(task.id, now)
    .all<{ id: string; role: string; body: string }>()
  const attachmentsByMessage = await fetchAttachmentsForMessages(env, msgRows.results.map(m => m.id))
  // Inject caveman instruction into the first user message if save_tokens is enabled
  let firstUserInjected = false
  const messages = msgRows.results.map(m => {
    const attachments = attachmentsByMessage.get(m.id) ?? []
    const withAttachments = attachments.length ? { ...m, attachments } : m
    if (!firstUserInjected && m.role === 'user') {
      firstUserInjected = true
      return { ...withAttachments, body: injectCaveman(m.body, task.settings) }
    }
    return withAttachments
  })

  // The offer carries the whole thread, so every user message in it has reached
  // the agent. Mark exactly the rows sent: a follow-up written after the SELECT
  // stays undelivered and goes out as a live reply instead.
  const sentUserIds = msgRows.results.filter(m => m.role === 'user').map(m => m.id)
  if (sentUserIds.length) {
    await env.DB
      .prepare('UPDATE messages SET delivered_at = ? WHERE delivered_at IS NULL AND id IN (SELECT value FROM json_each(?))')
      .bind(now, JSON.stringify(sentUserIds))
      .run()
  }

  // Auto-inject the team's most recent short-term memory rollup, if memory is
  // enabled — small, bounded-size "recent activity" context, not full long-term
  // memory (which is reachable on demand via `tsq memory search` instead).
  let memoryRollup: string | undefined
  const team = await env.DB
    .prepare('SELECT memory_enabled FROM teams WHERE id = ?')
    .bind(teamId)
    .first<{ memory_enabled: number }>()
  if (team?.memory_enabled) {
    const rollup = await env.DB
      .prepare("SELECT content FROM memory_rollup WHERE team_id = ? AND period = 'daily' ORDER BY period_key DESC LIMIT 1")
      .bind(teamId)
      .first<{ content: string }>()
    if (rollup?.content) memoryRollup = rollup.content
  }

  // A provider CLI session from an earlier spawn of this task: the daemon
  // resumes it instead of replaying the thread as plain text.
  const resume = parseResume(task.resume_provider, task.resume_session_id)

  const graphAssignment = env.ACTION_GRAPH_ENABLED !== undefined ? await env.DB.prepare(`SELECT a.role,t.id AS attempt_id,t.epoch FROM graph_attempts t JOIN graph_assignments a ON a.id=t.assignment_id WHERE t.task_id=? AND t.status='pending'`).bind(task.id).first<{role:string;attempt_id:string;epoch:number}>() : null
  return {
    agent_id: agentId,
    ok: true,
    task: { id: task.id, subject: task.subject, messages, ...(!graphAssignment && resume ? { resume } : {}), ...(graphAssignment ? { graph: { ...graphAssignment, isolation_version: 1 } } : {}) },
    ...(!graphAssignment && memoryRollup ? { memory_rollup: memoryRollup } : {}),
    next_poll_ms: nextPollMs,
  }
}

async function portalOffer(env: Env, agentId: string, nextPollMs: number, portalActive: boolean, daemonUptimeMs: number) {
  // Idle: check for a portal needing attention for this agent.
  // Priority order: close signal (browser-initiated or crash recovery) > new pending portal.
  const activePortal = await env.DB
    .prepare(`SELECT id, status FROM portals WHERE agent_id = ? AND status IN ('pending', 'running') ORDER BY created_at ASC LIMIT 1`)
    .bind(agentId)
    .first<{ id: string; status: string }>()

  if (activePortal) {
    if (activePortal.status === 'running') {
      if (!portalActive) {
        // portalActive=false + running portal. Two cases:
        // 1. Daemon just restarted (uptime < 30s) — portal goroutine hasn't had time to
        //    restart yet. Apply a grace period to avoid marking it as crashed on every deploy.
        // 2. Daemon has been running > 30s with no portal goroutine — genuinely crashed.
        if (daemonUptimeMs < 30_000) {
          return { agent_id: agentId, ok: true, next_poll_ms: nextPollMs }
        }
        return { agent_id: agentId, ok: true, close_portal: { id: activePortal.id, crashed: true }, next_poll_ms: nextPollMs }
      }
      // portalActive=true: daemon is actively running the portal — no action needed.
      return { agent_id: agentId, ok: true, next_poll_ms: nextPollMs }
    }
    // status === 'pending' — dispatch to daemon
    return { agent_id: agentId, ok: true, portal: { id: activePortal.id }, next_poll_ms: nextPollMs }
  }

  return { agent_id: agentId, ok: true, next_poll_ms: nextPollMs }
}

type ActiveTask = { task_id: string; status: string; close_step_idx?: number; tui_blocked?: boolean }
type AgentEntry = { id: string; status: string; close_step_idx?: number; portal_active?: boolean; graph_isolation_version?: number; daemon_uptime_ms?: number; task_id?: string; tui_blocked?: boolean; active_tasks?: ActiveTask[]; daemon_device?: string; live_input?: boolean }
type AgentSettings = { last_seen: number | null; reset_pending: number; paused: number; max_parallel_tasks: number }

// Ends the sessions a device no longer runs: every open one except the tasks in `live`, a JSON array.
export function detachLostSessions(db: D1Database, id: string, device: string | undefined, now: number, live = '[]') {
  // Only recover sessions from this installation. Another device can be polling the same agent.
  const missing = `SELECT task_id FROM sessions WHERE agent_id=?1 AND closed_at IS NULL
    AND (daemon_device=?2 OR daemon_device IS NULL) AND started_at<=?3 AND task_id NOT IN (SELECT value FROM json_each(?4))`
  return [
    // A graph attempt whose session vanished (daemon restart/crash/upgrade) is expired now instead of at
    // its 30-minute deadline: maintenance then times it out and queues reconcile, freeing the slot.
    // Must run before the sessions update below, which closes the rows `missing` selects.
    db.prepare(`UPDATE graph_attempts SET deadline=MIN(deadline,?3) WHERE status='running'
      AND task_id IN (${missing})`).bind(id,device,now,live),
    db.prepare(`UPDATE tasks SET status=CASE status WHEN 'running' THEN 'pending' ELSE 'done' END,
      completed_at=CASE status WHEN 'wrapping_up' THEN ?3 ELSE NULL END WHERE id IN (${missing})
      AND status IN ('running','wrapping_up') AND NOT EXISTS(SELECT 1 FROM graph_attempts ga WHERE ga.task_id=tasks.id)`).bind(id,device,now,live),
    db.prepare(`UPDATE sessions SET closed_at=?3,status='detached' WHERE agent_id=?1 AND (daemon_device=?2 OR daemon_device IS NULL)
      AND closed_at IS NULL AND started_at<=?3 AND task_id NOT IN (SELECT value FROM json_each(?4))`).bind(id,device,now,live),
    db.prepare(`UPDATE agent_state SET current_task_id=NULL,current_session=NULL,mode='idle',updated_at=?
      WHERE agent_id=? AND current_session IN (SELECT id FROM sessions WHERE agent_id=? AND closed_at IS NOT NULL)`).bind(now,id,id),
    db.prepare(`UPDATE graph_attempts SET termination_confirmed_at=? WHERE agent_id=? AND status!='running'
      AND termination_confirmed_at IS NULL AND session_id IN (SELECT id FROM sessions WHERE agent_id=? AND (daemon_device=? OR daemon_device IS NULL) AND closed_at IS NOT NULL)
      AND task_id NOT IN (SELECT value FROM json_each(?))`).bind(now,id,id,device,live),
  ]
}

export async function parallelHeartbeat(env: Env, entry: AgentEntry, teamId: string, settings: AgentSettings, now: number, nextPollMs: number) {
  const { id, active_tasks: active = [], daemon_device: device } = entry
  const liveInput = entry.live_input === true
  if (settings.reset_pending) return processAgentHeartbeat(env,id,teamId,entry.status,settings,now,nextPollMs,false)
  const live = JSON.stringify(active.map(t => t.task_id))
  await env.DB.batch(detachLostSessions(env.DB, id, device, now, live))
  // An unchanged running session needs no per-task reads. Limit control lookups to sessions
  // with an actual change so the steady-state heartbeat cost is independent of concurrency.
  const actionable = await env.DB.prepare(`SELECT json_extract(j.value,'$.task_id') AS task_id,
      json_extract(j.value,'$.status') AS status FROM json_each(?1) j
    LEFT JOIN tasks t ON t.id=json_extract(j.value,'$.task_id') AND t.agent_id=?2
    WHERE t.id IS NULL OR t.status IN ('done','cancelled','failed')
      OR (t.status='waiting_input' AND json_extract(j.value,'$.status')='running')
      OR (json_extract(j.value,'$.status')='waiting_input' AND t.status='wrapping_up')
      OR ((json_extract(j.value,'$.status')='waiting_input' OR (?4 AND json_extract(j.value,'$.status')='running')) AND EXISTS (
        SELECT 1 FROM messages m WHERE m.task_id=t.id AND m.role='user' AND m.delivered_at IS NULL
        AND (m.scheduled_at IS NULL OR m.scheduled_at<=?3)))`)
    .bind(JSON.stringify(active),id,now,liveInput ? 1 : 0).all<ActiveTask>()
  const updates = []
  for (const task of actionable.results) {
    const control = await processAgentHeartbeat(env,id,teamId,task.status,undefined,now,nextPollMs,false,0,task.task_id,liveInput)
    if (control.reply || control.replies || control.cancel || control.close || control.close_steps) updates.push({ ...control, task_id: task.task_id })
  }
  const count = await env.DB.prepare(`SELECT COUNT(*) AS n FROM sessions WHERE agent_id=? AND closed_at IS NULL
    AND task_id NOT IN (SELECT value FROM json_each(?))`).bind(id,live).first<{ n: number }>()
  const room = settings.paused ? 0 : settings.max_parallel_tasks === 0 ? 8 :
    Math.min(8, Math.max(0, settings.max_parallel_tasks - active.length - (count?.n ?? 0)))
  // Page offers per poll to bound message hydration. Unlimited sessions can accumulate across polls.
  const pending = room ? (await env.DB.prepare(`SELECT t.id,t.subject,t.settings,t.resume_provider,t.resume_session_id
    FROM tasks t WHERE t.agent_id=? AND t.status='pending' AND t.id NOT IN (SELECT value FROM json_each(?))
    AND NOT EXISTS(SELECT 1 FROM sessions s WHERE s.task_id=t.id AND s.closed_at IS NULL)
    AND NOT EXISTS(SELECT 1 FROM graph_attempts ga WHERE ga.task_id=t.id AND ga.status!='pending')
    ORDER BY t.created_at,t.id LIMIT ?`).bind(id,live,room).all<OfferedTask>()).results : []
  const offers = await Promise.all(pending.map(task => taskOffer(env,id,teamId,task,now,nextPollMs)))
  const portal = !active.length && !offers.length && !settings.paused
    ? await portalOffer(env,id,nextPollMs,!!entry.portal_active,entry.daemon_uptime_ms ?? 0) : {}
  return { ...portal, agent_id: id, next_poll_ms: nextPollMs, offers, task_updates: updates }
}

async function processConveyors(env: Env, teamIds: string[], now: number) {
  const CONVEYOR_CHECK_INTERVAL = 5 * 60 * 1000 // 5 minutes

  // Fast-path: check KV to skip teams processed in the last 5m (avoids a D1 read per heartbeat)
  const kvValues = await Promise.all(teamIds.map(id => env.POLL_CACHE.get(`cv:lr:${id}`)))
  const dueTeams = teamIds.filter((_, i) => {
    const v = kvValues[i]
    return v === null || now - parseInt(v) >= CONVEYOR_CHECK_INTERVAL
  })
  if (!dueTeams.length) return

  for (const teamId of dueTeams) {
    // Find conveyors due within the next window
    const { results: dueConveyors } = await env.DB
      .prepare(`
        SELECT * FROM conveyors
        WHERE team_id = ?
          AND next_run_at <= ?
          AND (repeat_count IS NULL OR repeat_counter < repeat_count)
          AND (end_date IS NULL OR next_run_at <= end_date)
          AND paused = 0
      `)
      .bind(teamId, now + CONVEYOR_CHECK_INTERVAL)
      .all<ConveyorRow>()

    for (const conveyor of dueConveyors) {
      const taskId = ulid()
      const msgId = ulid()

      const nextRun = calculateNextRun(
        conveyor.next_run_at,
        conveyor.frequency,
        conveyor.day_of_week,
        conveyor.day_of_month,
        conveyor.hour,
        conveyor.minute ?? 0,
        conveyor.timezone ?? 'UTC'
      )

      await env.DB.batch([
        env.DB.prepare('INSERT INTO tasks (id, team_id, agent_id, sender_id, subject, status, created_at, auto_close, close_steps) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)')
          .bind(taskId, teamId, conveyor.agent_id, conveyor.sender_id, conveyor.subject, TaskStatus.Scheduled, now, conveyor.auto_close ?? 0, JSON.stringify(['/tsq-cleanup'])),
        env.DB.prepare('INSERT INTO messages (id, task_id, sender_id, role, type, body, created_at, scheduled_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
          .bind(msgId, taskId, conveyor.sender_id, 'user', MessageType.Conveyor, conveyor.body, now, conveyor.next_run_at),
        env.DB.prepare('UPDATE conveyors SET repeat_counter = repeat_counter + 1, next_run_at = ? WHERE id = ?')
          .bind(nextRun, conveyor.id),
      ])
    }

    // Persist last-run timestamp: KV for fast heartbeat skipping, D1 for durability
    await Promise.all([
      env.POLL_CACHE.put(`cv:lr:${teamId}`, String(now), { expirationTtl: 7200 }),
      env.DB.prepare('UPDATE teams SET last_conveyor_run = ? WHERE id = ?').bind(now, teamId).run(),
    ])
  }
}

/**
 * POST /daemon/heartbeat/batch
 *
 * Single request carrying all agent tokens + statuses for a daemon process.
 * Returns per-agent responses; uses a combined ETag so a 304 can short-circuit
 * the entire batch when all agents are idle and nothing has changed.
 */
export async function batchHeartbeat(req: Request, env: Env, _ctx: unknown): Promise<Response> {

  const body = await req
    .json<{ agents?: Array<AgentEntry> }>()
    .catch(() => ({} as { agents?: Array<AgentEntry> }))

  const original = body.agents

  if (!original?.length) return err('missing_fields', 400)

  for (const entry of original) {
    if (entry.active_tasks !== undefined && (!Array.isArray(entry.active_tasks) || typeof entry.daemon_device !== 'string' || !entry.daemon_device.length || entry.daemon_device.length > 128 ||
        entry.active_tasks.some(t => !t?.task_id || !['running','wrapping_up','waiting_input'].includes(t.status)))) return err('invalid_active_tasks',400)
  }
  const requested = original.map(e => e.id)
  const contexts = await withDaemonBatchAuth(req, requested, env)
  if (contexts instanceof Response) return contexts
  if (contexts.some((c, i) => c.tokenId && original[i].daemon_device !== c.tokenId)) return err('wrong_device', 403)
  // Before the rate limit and the ETag: a daemon that has just started must stop too.
  const own = original.filter((_, i) => !contexts[i].reserved)
  if (await killSwitchOn(env.DB, contexts[0].userId, requested, own.map(e => e.id))) {
    const now = Date.now()
    const statements = own.flatMap(e => stopAgentStatements(env.DB, e.id, e.daemon_device, now))
    if (statements.length) await env.DB.batch(statements)
    // A daemon that doesn't know `kill` still obeys `reset`: it ends its sessions and gets no work.
    return json({ agents: requested.map(id => ({ agent_id: id, ok: true, kill: true, reset: true, stop_pulling: true })) })
  }
  if (contexts.some(c => c.revoked)) return err('access_revoked', 401)
  // Old hosts may still poll several agents. Preserve response positions while
  // excluding reassigned agents from all state updates and task delivery.
  const blocked = (id: string) => ({ agent_id: id, ok: true, stop_pulling: true })
  const authResult = contexts.filter(c => !c.reserved)
  const agentEntries = original.filter((_, i) => !contexts[i].reserved)
  if (!agentEntries.length) return json({ agents: requested.map(blocked) })
  const agentIds = agentEntries.map(e => e.id)
  const statuses = agentEntries.map(e => e.active_tasks?.find(t => t.status === 'running')?.status ?? e.active_tasks?.[0]?.status ?? e.status ?? AgentStatus.Idle)
  const closeStepIdxs = agentEntries.map(e => e.close_step_idx ?? -1)
  const portalActives = agentEntries.map(e => e.portal_active ?? false)
  const daemonUptimesMs = agentEntries.map(e => e.daemon_uptime_ms ?? 0)
  const taskIdsForTui = agentEntries.map(e => e.task_id ?? null)
  const tuiBlockedFlags = agentEntries.map(e => e.tui_blocked ?? false)

  const now = Date.now()
  if (env.ACTION_GRAPH_ENABLED !== undefined) {
    const capable = agentEntries.filter(e => e.graph_isolation_version === 1)
    if (capable.length) await env.DB.batch(capable.map(e => {
      const active = (e.active_tasks ?? []).map(({ task_id, status, close_step_idx }) => ({ task_id, status, close_step_idx }))
      return env.DB.prepare(`INSERT INTO graph_agent_capabilities(agent_id,version,seen_at,active_tasks) VALUES(?,1,?,?)
        ON CONFLICT(agent_id) DO UPDATE SET version=1,seen_at=excluded.seen_at,active_tasks=excluded.active_tasks
        WHERE excluded.seen_at>=graph_agent_capabilities.seen_at`).bind(e.id,now,JSON.stringify(active))
    }))
    // The daemon clears its task id on returning to idle, so an idle heartbeat carries none. An idle agent has no
    // live process, which confirms termination of every attempt already closed out (completed/timeout/cancelled).
    const idle = agentEntries.filter(e => !e.active_tasks && e.status === AgentStatus.Idle)
    if (idle.length) await env.DB.batch(idle.map(e => env.DB.prepare("UPDATE graph_attempts SET termination_confirmed_at=? WHERE agent_id=? AND session_id IS NOT NULL AND termination_confirmed_at IS NULL AND status!='running'").bind(now,e.id)))
  }
  const nextPollMs = POLL_BASE_MS + Math.floor(Math.random() * POLL_JITTER_MS)

  // Run conveyor check once per hour per team
  const teamsToCheck = [...new Set(authResult.map(c => c.teamId))]
  await processConveyors(env, teamsToCheck, now)

  // Deliver any scheduled messages that are now due for this batch of agents.
  // Doing this before processing means the daemon picks up delivered tasks in
  // the same request — no extra round-trip needed.
  const placeholders = agentIds.map(() => '?').join(',')
  const dueMessages = await env.DB
    .prepare(`
      SELECT m.id, m.task_id, t.agent_id, t.status AS task_status
      FROM messages m
      JOIN tasks t ON m.task_id = t.id
      WHERE m.scheduled_at IS NOT NULL
        AND m.scheduled_at <= ?
        AND m.role = 'user'
        AND t.agent_id IN (${placeholders})
    `)
    .bind(now, ...agentIds)
    .all<{ id: string; task_id: string; agent_id: string; task_status: string }>()

  for (const msg of dueMessages.results) {
    const agentIdx = agentIds.indexOf(msg.agent_id)
    const agentCurrentStatus = agentIdx >= 0 ? statuses[agentIdx] : AgentStatus.Idle

    // If the agent is mid-run on this exact task, leave the message scheduled so it
    // is not lost.  It will be picked up on the next heartbeat after the agent
    // finishes or transitions to waiting_input.
    if (agentCurrentStatus === AgentStatus.Running && msg.task_status === TaskStatus.Running) {
      continue
    }

    // Don't deliver to terminal tasks — message stays in DB undelivered.
    if (msg.task_status === TaskStatus.Done || msg.task_status === TaskStatus.Failed) {
      continue
    }

    await env.DB
      .prepare('UPDATE messages SET scheduled_at = NULL WHERE id = ?')
      .bind(msg.id)
      .run()

    // Reset task to pending so the agent picks it up on the next heartbeat.
    // Skip if already pending (no-op), or if the agent is in waiting_input —
    // in that case the reply-detection query will find the message directly.
    if (msg.task_status !== TaskStatus.Pending && msg.task_status !== TaskStatus.Running) {
      await env.DB
        .prepare("UPDATE tasks SET status = ?, completed_at = NULL WHERE id = ?")
        .bind(TaskStatus.Pending, msg.task_id)
        .run()
    }
  }

  const allIdle = statuses.every(s => s === AgentStatus.Idle)

  // Fetch agent rows for rate-limit check + control flags (single D1 batch)
  const agentRowResults = await env.DB.batch(
    agentIds.map(id =>
      env.DB.prepare('SELECT last_seen, reset_pending, paused, max_parallel_tasks FROM agents WHERE id = ?').bind(id)
    )
  )
  const agentRows = agentRowResults.map(
    r => r.results[0] as AgentSettings
  )

  // Enforce per-agent rate limit; reject the whole batch if any agent fires too fast
  for (let i = 0; i < agentIds.length; i++) {
    const row = agentRows[i]
    if (row?.last_seen != null && now - row.last_seen < HEARTBEAT_MIN_INTERVAL_MS) {
      return err('too_many_requests', 429)
    }
  }

  // Update status + last_seen for all agents, and close_steps_active_idx when wrapping up.
  // Compare the assignment again at write time to close the race with provisioning.
  const writes = await env.DB.batch(agentIds.map((id, i) =>
    env.DB.prepare(`UPDATE agents SET status=?, last_seen=?, parallel_capable=?,
      sandbox_seen=CASE WHEN sandbox_id IS NULL THEN NULL ELSE ? END
      WHERE id=? AND sandbox_id IS ?`).bind(statuses[i], now, agentEntries[i].active_tasks ? 1 : 0,
        now, id, authResult[i].tokenId || null)
  ))
  if (writes.some(w => !w.meta.changes)) return err('assignment_changed', 409)
  await env.DB.batch(
    agentIds.flatMap((id, i) => {
      const stmts = [
        env.DB.prepare('UPDATE agent_state SET mode = ?, updated_at = ? WHERE agent_id = ?').bind(statuses[i], now, id),
      ]
      if (agentEntries[i].active_tasks) {
        const active = JSON.stringify(agentEntries[i].active_tasks)
        stmts.push(env.DB.prepare(`UPDATE tasks SET tui_blocked=COALESCE(json_extract(j.value,'$.tui_blocked'),0),
          close_steps_active_idx=COALESCE(json_extract(j.value,'$.close_step_idx'),close_steps_active_idx)
          FROM json_each(?) j WHERE tasks.id=json_extract(j.value,'$.task_id') AND tasks.agent_id=?`).bind(active,id))
      }
      if (!agentEntries[i].active_tasks && statuses[i] === AgentStatus.WrappingUp && closeStepIdxs[i] >= 0) {
        stmts.push(
          env.DB.prepare('UPDATE tasks SET close_steps_active_idx = ? WHERE agent_id = ? AND status = ?')
            .bind(closeStepIdxs[i], id, TaskStatus.WrappingUp)
        )
      }
      // Targeted by task id (not agent_id + status like close_steps_active_idx
      // above) — tasks.status can flip away from 'running' via a separate,
      // synchronous call before the next heartbeat tick, and a status-gated
      // write would silently no-op after that, leaving tui_blocked stuck at 1.
      if (taskIdsForTui[i]) {
        stmts.push(
          env.DB.prepare('UPDATE tasks SET tui_blocked = ? WHERE id = ? AND agent_id = ?')
            .bind(tuiBlockedFlags[i] ? 1 : 0, taskIdsForTui[i], id)
        )
      }
      return stmts
    })
  )

  // Combined ETag short-circuit — only valid when ALL agents are idle
  let combinedVersion: string | undefined
  if (allIdle && original.length === agentEntries.length) {
    combinedVersion = await getCombinedInboxVersion(env, agentIds)
    const clientEtag = req.headers.get('If-None-Match')
    if (clientEtag === `"${combinedVersion}"` && !agentRows.some(row => row?.reset_pending)) {
      // A queue larger than the last offer page can remain pending after every task in
      // that page has finished. An unchanged inbox version alone cannot certify idle.
      const parallel = agentEntries.filter(e => e.active_tasks).map(e => e.id)
      const waiting = parallel.length && await env.DB.prepare(`SELECT 1 FROM tasks WHERE status='pending' AND agent_id IN (SELECT value FROM json_each(?1))
        UNION ALL SELECT 1 FROM sessions WHERE closed_at IS NULL AND agent_id IN (SELECT value FROM json_each(?1))
        UNION ALL SELECT 1 FROM graph_attempts WHERE session_id IS NOT NULL AND termination_confirmed_at IS NULL AND status!='running'
        AND agent_id IN (SELECT value FROM json_each(?1)) LIMIT 1`).bind(JSON.stringify(parallel)).first()
      if (!waiting) return hb304(combinedVersion)
    }
  }

  // Process each agent independently (in parallel)
  const agentResponses = await Promise.all(
    agentIds.map((agentId, i) =>
      agentEntries[i].active_tasks ? parallelHeartbeat(env,agentEntries[i],authResult[i].teamId,agentRows[i],now,nextPollMs) :
      processAgentHeartbeat(env, agentId, authResult[i].teamId, statuses[i], agentRows[i], now, nextPollMs, portalActives[i], daemonUptimesMs[i], undefined, agentEntries[i].live_input === true)
    )
  )

  if (!combinedVersion) {
    combinedVersion = await getCombinedInboxVersion(env, agentIds)
  }

  if (original.length !== agentEntries.length) {
    let next = 0
    return json({ agents: contexts.map(c => c.reserved ? blocked(c.agentId) : agentResponses[next++]) })
  }
  return hbJson({ agents: agentResponses }, combinedVersion)
}

export async function sessionOpen(req: Request, env: Env, _ctx: unknown, daemon: DaemonContext): Promise<Response> {
  const body = await req.json<{ task_id?: string; tmux_session?: string; daemon_device?: string }>().catch(() => ({} as { task_id?: string; tmux_session?: string; daemon_device?: string }))
  const { task_id, tmux_session } = body
  const agentId = daemon.agentId
  if (!task_id) return err('missing_fields', 400)

  const task = await env.DB
    .prepare('SELECT t.id, t.subject, t.started_at, a.name as agent_name FROM tasks t JOIN agents a ON a.id = t.agent_id WHERE t.id = ? AND t.team_id = ? AND t.agent_id = ?')
    .bind(task_id, daemon.teamId, agentId)
    .first<{ id: string; subject: string; started_at: number | null; agent_name: string }>()
  if (!task) return err('not_found', 404)

  const sessionId = ulid()
  const now = Date.now()

  const openOps: D1PreparedStatement[] = [
    env.DB.prepare('INSERT INTO sessions (id, task_id, agent_id, status, started_at, daemon_device) VALUES (?, ?, ?, ?, ?, ?)')
      .bind(sessionId, task_id, agentId, SessionStatus.Running, now, body.daemon_device ?? null),
    // Closed since it was offered: it stays closed and the next heartbeat cancels this session.
    env.DB.prepare(`UPDATE tasks SET status = ?, started_at = ? WHERE id = ? AND ${TASK_IS_OPEN}`)
      .bind(TaskStatus.Running, now, task_id),
    env.DB.prepare('UPDATE agent_state SET current_task_id = ?, current_session = ?, mode = ?, tmux_session = ?, updated_at = ? WHERE agent_id = ?')
      .bind(task_id, sessionId, AgentMode.Accumulating, tmux_session ?? null, now, agentId),
    env.DB.prepare('UPDATE agents SET status = ? WHERE id = ?')
      .bind(AgentStatus.Running, agentId),
  ]
  // Only insert "Task started." on the first session — not on re-opens triggered by
  // scheduled messages (which create a second session for the same task).
  if (!task.started_at) {
    openOps.push(
      env.DB.prepare('INSERT INTO messages (id, task_id, sender_id, role, body, created_at) VALUES (?, ?, ?, ?, ?, ?)')
        .bind(ulid(), task_id, null, 'system', 'Task started.', now)
    )
  }

  try {
    if (env.ACTION_GRAPH_ENABLED !== undefined) openOps.push(...await bindStatement(env.DB, task_id, agentId, sessionId))
    await env.DB.batch(openOps)
  } catch (error) {
    if (String(error).includes('Unexpected graph run') || String(error).includes('agent capacity or task changed')) return err('agent_capacity_or_task_changed', 409)
    throw error
  }

  await notifyTeamMembers(env, task_id, `${task.agent_name} picked up a task`, task.subject)
  return json({ session_id: sessionId }, 201)
}

export async function sessionClose(req: Request, env: Env, _ctx: unknown, daemon: DaemonContext): Promise<Response> {
  const body = await req.json<{
    session_id?: string
    status?: string
    final_text?: string
    resume_failed?: boolean
  }>().catch(() => ({} as { session_id?: string; status?: string; final_text?: string; resume_failed?: boolean }))
  const { session_id, status = SessionStatus.Closed, final_text } = body
  const agentId = daemon.agentId
  if (!session_id) return err('missing_fields', 400)
  const graphResult = await captureGraphResult(env, session_id, agentId, final_text ?? '', status)
  if (graphResult) return graphResult

  if (status === SessionStatus.Detached) {
    return sessionDetach(env, daemon, session_id, body.resume_failed === true)
  }

  const session = await env.DB
    .prepare('SELECT s.task_id, t.subject, t.auto_close, a.name as agent_name FROM sessions s JOIN tasks t ON t.id = s.task_id JOIN agents a ON a.id = s.agent_id WHERE s.id = ? AND s.agent_id = ?')
    .bind(session_id, agentId)
    .first<{ task_id: string; subject: string; auto_close: number; agent_name: string }>()
  if (!session) return err('not_found', 404)

  // If auto_close is set and the agent finished its first turn (waiting_input), close automatically
  // A reply that asks the owner for approval is never auto-closed: whoever owns the follow-up closes it.
  // Graph tasks are the exception for the CLI session (the agent must be freed); the graph holds their
  // inbox task at waiting_input itself (syncInboxStatus) until the answer is accepted.
  const asksOwner = status === SessionStatus.WaitingInput && session.auto_close && !!extractApprovalRequest(final_text) &&
    !(await env.DB.prepare('SELECT 1 AS x FROM graph_attempts WHERE task_id = ? LIMIT 1').bind(session.task_id).first())
  const effectiveStatus = (status === SessionStatus.WaitingInput && session.auto_close && !asksOwner) ? SessionStatus.Closed : status

  const taskStatus = effectiveStatus === SessionStatus.Closed ? TaskStatus.Done
    : effectiveStatus === SessionStatus.WaitingInput ? TaskStatus.WaitingInput
    : TaskStatus.Failed

  const agentStatus = taskStatus === TaskStatus.WaitingInput ? AgentStatus.WaitingInput : AgentStatus.Idle
  const now = Date.now()
  const msgId = ulid()

  const ops = [
    env.DB.prepare('UPDATE sessions SET status = ?, closed_at = ? WHERE id = ?')
      .bind(effectiveStatus, now, session_id),
    env.DB.prepare(`UPDATE tasks SET status = ?, completed_at = ? WHERE id = ? AND ${TASK_IS_OPEN}`)
      .bind(taskStatus, now, session.task_id),
    env.DB.prepare('UPDATE agents SET status = ? WHERE id = ?')
      .bind(agentStatus, agentId),
    env.DB.prepare('UPDATE agent_state SET current_task_id = ?, current_session = ?, mode = ?, updated_at = ? WHERE agent_id = ?')
      .bind(null, null, agentStatus === AgentStatus.Idle ? AgentMode.Idle : AgentMode.WaitingInput, now, agentId),
  ]

  if (final_text) {
    ops.push(
      env.DB.prepare('INSERT INTO messages (id, task_id, sender_id, role, body, created_at) VALUES (?, ?, ?, ?, ?, ?)')
        .bind(msgId, session.task_id, null, 'agent', final_text, now)
    )
  }

  await env.DB.batch(ops)

  const agentName = session.agent_name ?? 'Agent'

  // If this is a note-critique task that just completed, post agent response as note comment
  if (taskStatus === TaskStatus.Done && final_text) {
    const critiqueMsg = await env.DB
      .prepare("SELECT json_payload FROM messages WHERE task_id = ? AND type = ? AND role = 'system' LIMIT 1")
      .bind(session.task_id, MessageType.NoteCritique)
      .first<{ json_payload: string }>()

    if (critiqueMsg) {
      try {
        const payload = JSON.parse(critiqueMsg.json_payload) as { note_id: string; agent_name: string }
        await env.DB
          .prepare('INSERT INTO note_comments (id, note_id, author_id, agent_id, agent_name, content, created_at) VALUES (?, ?, NULL, ?, ?, ?, ?)')
          .bind(ulid(), payload.note_id, agentId, payload.agent_name ?? agentName, final_text, now)
          .run()
      } catch {}
    }
  }
  const notifTitle = taskStatus === TaskStatus.Done ? `${agentName} completed a task`
    : taskStatus === TaskStatus.WaitingInput ? (asksOwner ? `${agentName} needs your approval` : `${agentName} needs your input`)
    : `${agentName} failed`
  const notifBody = taskStatus === TaskStatus.WaitingInput && final_text
    ? `${session.subject} · ${truncate(final_text)}`
    : session.subject
  await notifyTeamMembers(env, session.task_id, notifTitle, notifBody)

  // Planner hook — errors are logged but must not fail the daemon response
  if (taskStatus === TaskStatus.Done) {
    try {
      await onTaskDone(env.DB, session.task_id)
    } catch (e) {
      console.error('[planner] onTaskDone failed for task', session.task_id, e)
    }
  }

  return json({ ok: true, session_id, message_id: final_text ? msgId : null })
}

/**
 * The task's CLI process went away without finishing the task: it died while
 * waiting for input, or a resumed process failed before its first turn. The
 * agent goes idle but the task stays open. It goes back to `pending` when a user
 * message is still unanswered, so the next heartbeat re-spawns it right away;
 * otherwise it stays in `waiting_input` until the user replies. resumeFailed
 * drops the stored provider session so that re-spawn replays the thread instead.
 */
async function sessionDetach(env: Env, daemon: DaemonContext, sessionId: string, resumeFailed: boolean): Promise<Response> {
  const agentId = daemon.agentId
  const session = await env.DB
    .prepare('SELECT s.task_id, t.status AS task_status FROM sessions s JOIN tasks t ON t.id = s.task_id WHERE s.id = ? AND s.agent_id = ?')
    .bind(sessionId, agentId)
    .first<{ task_id: string; task_status: string }>()
  if (!session) return err('not_found', 404)

  const now = Date.now()
  const ops = [
    env.DB.prepare('UPDATE sessions SET status = ?, closed_at = ? WHERE id = ?')
      .bind(SessionStatus.Detached, now, sessionId),
    env.DB.prepare('UPDATE agents SET status = ? WHERE id = ?').bind(AgentStatus.Idle, agentId),
    env.DB.prepare('UPDATE agent_state SET current_task_id = NULL, current_session = NULL, mode = ?, updated_at = ? WHERE agent_id = ?')
      .bind(AgentMode.Idle, now, agentId),
  ]
  // A task the user already closed or cancelled stays that way.
  const open = [TaskStatus.Pending, TaskStatus.Running, TaskStatus.WaitingInput, TaskStatus.WrappingUp] as string[]
  if (open.includes(session.task_status)) {
    ops.push(env.DB.prepare(`
      UPDATE tasks SET
        status = CASE WHEN EXISTS (
          SELECT 1 FROM messages
          WHERE task_id = ?1 AND role = 'user' AND delivered_at IS NULL AND (scheduled_at IS NULL OR scheduled_at <= ?2)
        ) THEN ?3 ELSE ?4 END,
        completed_at = NULL
      WHERE id = ?1 AND ${TASK_IS_OPEN}
    `).bind(session.task_id, now, TaskStatus.Pending, TaskStatus.WaitingInput))
  }
  if (resumeFailed) {
    ops.push(env.DB.prepare('UPDATE tasks SET resume_provider = NULL, resume_session_id = NULL WHERE id = ?').bind(session.task_id))
  }
  await env.DB.batch(ops)
  return json({ ok: true, session_id: sessionId })
}

export async function complete(req: Request, env: Env, _ctx: unknown, daemon: DaemonContext): Promise<Response> {
  const body = await req.json<{ session_id?: string; output?: string }>().catch(() => ({} as { session_id?: string; output?: string }))
  const { session_id, output } = body
  const agentId = daemon.agentId
  if (!session_id) return err('missing_fields', 400)

  const session = await env.DB
    .prepare('SELECT s.task_id, t.subject FROM sessions s JOIN tasks t ON t.id = s.task_id WHERE s.id = ? AND s.agent_id = ?')
    .bind(session_id, agentId)
    .first<{ task_id: string; subject: string }>()
  if (!session) return err('not_found', 404)

  const now = Date.now()
  const msgId = ulid()

  const ops = [
    env.DB.prepare("UPDATE sessions SET status = ?, closed_at = ? WHERE id = ?").bind(SessionStatus.Closed, now, session_id),
    env.DB.prepare("UPDATE tasks SET status = ?, completed_at = ? WHERE id = ?").bind(TaskStatus.Done, now, session.task_id),
    env.DB.prepare("UPDATE agents SET status = ? WHERE id = ?").bind(AgentStatus.Idle, agentId),
    env.DB.prepare("UPDATE agent_state SET current_task_id = NULL, current_session = NULL, mode = ?, updated_at = ? WHERE agent_id = ?").bind(AgentMode.Idle, now, agentId),
  ]

  if (output) {
    ops.push(
      env.DB.prepare('INSERT INTO messages (id, task_id, sender_id, role, body, created_at) VALUES (?, ?, ?, ?, ?, ?)')
        .bind(msgId, session.task_id, null, 'agent', output, now)
    )
  }

  await env.DB.batch(ops)

  // If this is a note-critique task, post agent output as a note comment
  if (output) {
    const critiqueMsg = await env.DB
      .prepare("SELECT json_payload FROM messages WHERE task_id = ? AND type = ? AND role = 'system' LIMIT 1")
      .bind(session.task_id, MessageType.NoteCritique)
      .first<{ json_payload: string }>()

    if (critiqueMsg) {
      try {
        const payload = JSON.parse(critiqueMsg.json_payload) as { note_id: string; agent_name: string }
        await env.DB
          .prepare('INSERT INTO note_comments (id, note_id, author_id, agent_id, agent_name, content, created_at) VALUES (?, ?, NULL, ?, ?, ?, ?)')
          .bind(ulid(), payload.note_id, agentId, payload.agent_name, output, now)
          .run()
      } catch {}
    }
  }

  await notifyTeamMembers(env, session.task_id, 'Task completed', `Completed: ${session.subject}`)

  // Planner hook — errors are logged but must not fail the daemon response
  try {
    await onTaskDone(env.DB, session.task_id)
  } catch (e) {
    console.error('[planner] onTaskDone failed for task', session.task_id, e)
  }

  return json({ ok: true, session_id, message_id: output ? msgId : null })
}

export async function sessionNotify(req: Request, env: Env, _ctx: unknown, daemon: DaemonContext): Promise<Response> {
  const body = await req.json<{ session_id?: string; agent_id?: string; message?: string; provider?: string; provider_session_id?: string; close_steps?: boolean }>()
    .catch(() => ({} as { session_id?: string; agent_id?: string; message?: string; provider?: string; provider_session_id?: string; close_steps?: boolean }))
  const { session_id, message } = body
  const resume = parseResume(body.provider, body.provider_session_id)
  const agentId = daemon.agentId
  if (!session_id || !message) return err('missing_fields', 400)
  const graphResult = await captureGraphResult(env, session_id, agentId, message, SessionStatus.Closed, body.close_steps === true)
  if (graphResult) return graphResult

  const session = await env.DB
    .prepare('SELECT s.task_id, t.subject, t.auto_close, a.name as agent_name FROM sessions s JOIN tasks t ON t.id = s.task_id JOIN agents a ON a.id = s.agent_id WHERE s.id = ? AND s.agent_id = ?')
    .bind(session_id, agentId)
    .first<{ task_id: string; subject: string; auto_close: number; agent_name: string }>()
  if (!session) return err('not_found', 404)

  const now = Date.now()
  const msgId = ulid()
  const agentName = session.agent_name ?? 'Agent'

  if (session.auto_close) {
    await env.DB.batch([
      env.DB.prepare('INSERT INTO messages (id, task_id, sender_id, role, body, created_at) VALUES (?, ?, ?, ?, ?, ?)')
        .bind(msgId, session.task_id, null, 'agent', message, now),
      env.DB.prepare("UPDATE sessions SET status = ?, closed_at = ? WHERE id = ?").bind(SessionStatus.Closed, now, session_id),
      env.DB.prepare("UPDATE tasks SET status = ?, completed_at = ? WHERE id = ?").bind(TaskStatus.Done, now, session.task_id),
      env.DB.prepare("UPDATE agents SET status = ? WHERE id = ?").bind(AgentStatus.Idle, agentId),
      env.DB.prepare("UPDATE agent_state SET current_task_id = NULL, current_session = NULL, mode = ?, updated_at = ? WHERE agent_id = ?").bind(AgentMode.Idle, now, agentId),
    ])

    // If this is a note-critique task, post agent response as note comment
    const critiqueMsg = await env.DB
      .prepare("SELECT json_payload FROM messages WHERE task_id = ? AND type = ? AND role = 'system' LIMIT 1")
      .bind(session.task_id, MessageType.NoteCritique)
      .first<{ json_payload: string }>()
    if (critiqueMsg) {
      try {
        const payload = JSON.parse(critiqueMsg.json_payload) as { note_id: string; agent_name: string }
        await env.DB
          .prepare('INSERT INTO note_comments (id, note_id, author_id, agent_id, agent_name, content, created_at) VALUES (?, ?, NULL, ?, ?, ?, ?)')
          .bind(ulid(), payload.note_id, agentId, payload.agent_name ?? agentName, message, now)
          .run()
      } catch {}
    }

    await notifyTeamMembers(env, session.task_id, `${agentName} completed a task`, session.subject)
    return json({ ok: true, close: true, session_id, message_id: msgId })
  }

  await env.DB.batch([
    env.DB.prepare('INSERT INTO messages (id, task_id, sender_id, role, body, created_at) VALUES (?, ?, ?, ?, ?, ?)')
      .bind(msgId, session.task_id, null, 'agent', message, now),
    env.DB.prepare("UPDATE agents SET status = ? WHERE id = ?").bind(AgentStatus.WaitingInput, agentId),
    // The user may have closed the task mid-turn; the next heartbeat then ends this session.
    env.DB.prepare(`UPDATE tasks SET status = ? WHERE id = ? AND ${TASK_IS_OPEN}`).bind(TaskStatus.WaitingInput, session.task_id),
    env.DB.prepare("UPDATE agent_state SET mode = ?, updated_at = ? WHERE agent_id = ?").bind(AgentMode.WaitingInput, now, agentId),
    ...(resume ? [
      env.DB.prepare('UPDATE tasks SET resume_provider = ?, resume_session_id = ? WHERE id = ?')
        .bind(resume.provider, resume.session_id, session.task_id),
    ] : []),
  ])

  await notifyTeamMembers(env, session.task_id, `${agentName} needs your input`, `${session.subject} · ${truncate(message)}`)

  return json({ ok: true, session_id, message_id: msgId })
}

/**
 * POST /daemon/session/message
 *
 * Post an intermediate agent message to the thread without changing task status.
 * Used for: thinking, tool_call, tool_result, output.
 * Only sessionNotify (type=final) transitions the task to waiting_input.
 */
export async function sessionMessage(req: Request, env: Env, _ctx: unknown, daemon: DaemonContext): Promise<Response> {
  const body = await req.json<{
    session_id?: string
    type?: 'thinking' | 'tool_call' | 'tool_result' | 'output'
    message?: string
  }>().catch(() => ({} as { session_id?: string; type?: 'thinking' | 'tool_call' | 'tool_result' | 'output'; message?: string }))

  const { session_id, type, message } = body
  const agentId = daemon.agentId
  if (!session_id || !message) return err('missing_fields', 400)

  const VALID_TYPES = ['thinking', 'tool_call', 'tool_result', 'output'] as const
  if (type && !VALID_TYPES.includes(type)) return err('invalid_type', 400)

  const session = await env.DB
    .prepare('SELECT s.task_id FROM sessions s WHERE s.id = ? AND s.agent_id = ?')
    .bind(session_id, agentId)
    .first<{ task_id: string }>()
  if (!session) return err('not_found', 404)

  const msgId = ulid()
  const now = Date.now()

  await env.DB
    .prepare('INSERT INTO messages (id, task_id, sender_id, role, body, type, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)')
    .bind(msgId, session.task_id, null, 'agent', message, type ?? null, now)
    .run()

  return json({ ok: true, message_id: msgId }, 201)
}

/**
 * POST /daemon/messages/delivered
 *
 * A live-input daemon typed these user messages into the task's CLI session
 * (pushed over the terminal relay or handed out by a heartbeat). Marks them
 * delivered so no later heartbeat offers them again, and shows the task as
 * running: the agent is working on them now, even if it had been waiting.
 */
export async function messagesDelivered(req: Request, env: Env, _ctx: unknown, daemon: DaemonContext): Promise<Response> {
  const body = await req.json<{ session_id?: string; message_ids?: unknown }>()
    .catch(() => ({} as { session_id?: string; message_ids?: unknown }))
  const ids = Array.isArray(body.message_ids) ? body.message_ids.filter((id): id is string => typeof id === 'string' && id.length > 0 && id.length <= 64) : []
  if (!body.session_id || !ids.length) return err('missing_fields', 400)
  if (ids.length > 100) return err('too_many_messages', 400)

  const session = await env.DB
    .prepare('SELECT task_id FROM sessions WHERE id = ? AND agent_id = ?')
    .bind(body.session_id, daemon.agentId)
    .first<{ task_id: string }>()
  if (!session) return err('not_found', 404)

  const now = Date.now()
  const [marked] = await env.DB.batch([
    env.DB.prepare(`UPDATE messages SET delivered_at = ?1 WHERE task_id = ?2 AND role = 'user' AND delivered_at IS NULL
      AND id IN (SELECT value FROM json_each(?3))`).bind(now, session.task_id, JSON.stringify(ids)),
    env.DB.prepare('UPDATE tasks SET status = ?, completed_at = NULL WHERE id = ? AND status IN (?, ?)')
      .bind(TaskStatus.Running, session.task_id, TaskStatus.Pending, TaskStatus.WaitingInput),
  ])
  return json({ ok: true, delivered: marked.meta.changes ?? 0 })
}

export async function presignUpload(req: Request, env: Env, _ctx: unknown, daemon: DaemonContext): Promise<Response> {
  const body = await req.json<{ session_id: string; filename: string }>().catch(() => ({} as { session_id: string; filename: string }))
  const { session_id, filename } = body
  const agentId = daemon.agentId
  if (!session_id || !filename) return err('missing_fields', 400)

  const session = await env.DB
    .prepare('SELECT s.id FROM sessions s JOIN agents a ON s.agent_id = a.id WHERE s.id = ? AND a.id = ? AND a.team_id = ?')
    .bind(session_id, agentId, daemon.teamId)
    .first<{ id: string }>()
  if (!session) return err('not_found', 404)

  // Fetch and unwrap the agent's DEK
  let dekB64: string | null = null
  if (env.R2_LOGS_MASTER_KEY) {
    try {
      const agent = await env.DB
        .prepare('SELECT encrypted_dek FROM agents WHERE id = ?')
        .bind(agentId)
        .first<{ encrypted_dek: string | null }>()
      
      if (agent?.encrypted_dek) {
        const masterKey = await importMasterKey(env.R2_LOGS_MASTER_KEY)
        const dek = await unwrapDEK(agent.encrypted_dek, masterKey)
        dekB64 = await exportKey(dek)
      }
    } catch (e) {
      console.error(`[presignUpload] dek unwrap failed: ${e}`)
    }
  }

  const key = `${agentKeyPrefix(agentId)}${session_id}/${sanitizeFilename(filename, 'file')}`

  const s3 = new S3Client({
    region: 'auto',
    endpoint: `https://${env.CLOUDFLARE_ACCOUNT_ID}.r2.cloudflarestorage.com`,
    credentials: {
      accessKeyId: env.R2_ACCESS_KEY_ID,
      secretAccessKey: env.R2_SECRET_ACCESS_KEY,
    },
  })

  let upload_url: string
  try {
    upload_url = await getSignedUrl(
      s3,
      new PutObjectCommand({
        Bucket: env.R2_BUCKET_NAME,
        Key: key,
        ContentType: 'application/octet-stream',
      }),
      { expiresIn: 300 }
    )
  } catch (e) {
    console.error(`[presignUpload] failed: ${e}`)
    return err('presign_failed', 500)
  }

  return json({ ok: true, upload_url, key, dek: dekB64 })
}

export async function messageAttach(req: Request, env: Env, _ctx: unknown, daemon: DaemonContext): Promise<Response> {
  const url = new URL(req.url)
  const msgId = url.pathname.split('/')[3]
  const body = await req.json<{ transcript_key?: string; image_key?: string; filename?: string; mime_type?: string }>()
    .catch(() => ({} as { transcript_key?: string; image_key?: string; filename?: string; mime_type?: string }))
  if (!body.transcript_key && !body.image_key) return err('missing_key', 400)

  // Verify message belongs to a task assigned to this agent (within the agent's team)
  const msg = await env.DB
    .prepare('SELECT m.id FROM messages m JOIN tasks t ON m.task_id = t.id WHERE m.id = ? AND t.team_id = ? AND t.agent_id = ?')
    .bind(msgId, daemon.teamId, daemon.agentId)
    .first()
  if (!msg) return err('not_found', 404)

  // Only keys presignUpload issued to this agent may be recorded.
  for (const key of [body.transcript_key, body.image_key]) {
    if (key && !(await isAgentUploadKey(env.DB, daemon.agentId, key))) return err('invalid_key', 400)
  }

  if (body.transcript_key) {
    await env.DB.prepare('UPDATE messages SET transcript_key = ? WHERE id = ?')
      .bind(body.transcript_key, msgId)
      .run()
  }
  if (body.image_key) {
    if (!body.filename || !body.mime_type) return err('missing_fields', 400)

    const count = await env.DB
      .prepare('SELECT COUNT(*) as n FROM message_attachments WHERE message_id = ?')
      .bind(msgId)
      .first<{ n: number }>()
    if ((count?.n ?? 0) >= ATTACHMENT_MAX_PER_MESSAGE) return err('too_many_attachments', 400)

    // The image bytes were already written to R2 by the daemon via a
    // presigned PUT (see presignUpload above) — this just records the
    // metadata. Size is read back from the object rather than trusted from
    // the client.
    const obj = await env.LOGS.head(body.image_key)
    const size = obj?.size ?? 0

    await env.DB
      .prepare('INSERT INTO message_attachments (id, message_id, r2_key, mime_type, filename, size, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)')
      .bind(ulid(), msgId, body.image_key, body.mime_type, body.filename, size, Date.now())
      .run()
  }

  return json({ ok: true })
}

// GET /daemon/messages/:msgId/attachments/:attachmentId — lets the daemon
// download an image a user or supervisor attached to a message it needs to
// materialize locally (e.g. into the assigned agent's working directory
// before the CLI tool sees the prompt). Mirrors messages.ts's
// getMessageAttachment but scoped by daemon.agentId/teamId instead of
// requireMember, since this is called by the daemon, not the portal.
export async function getAttachmentForDaemon(req: Request, env: Env, _ctx: unknown, daemon: DaemonContext): Promise<Response> {
  const parts = new URL(req.url).pathname.split('/')
  const msgId = parts[3]
  const attachmentId = parts[5]

  const msg = await env.DB
    .prepare('SELECT m.id FROM messages m JOIN tasks t ON m.task_id = t.id WHERE m.id = ? AND t.team_id = ? AND t.agent_id = ?')
    .bind(msgId, daemon.teamId, daemon.agentId)
    .first()
  if (!msg) return err('not_found', 404)

  const attachment = await readMessageAttachment(env, attachmentId, msgId, daemon.agentId)
  if (!attachment) return err('not_found', 404)

  return new Response(attachment.bytes, {
    headers: { 'Content-Type': attachment.mimeType },
  })
}

export async function sessionAttach(req: Request, env: Env, _ctx: unknown, daemon: DaemonContext): Promise<Response> {
  const url = new URL(req.url)
  const sessionId = url.pathname.split('/')[3]
  const body = await req.json<{ r2_log_key?: string }>().catch(() => ({} as { r2_log_key?: string }))
  if (!body.r2_log_key) return err('missing_key', 400)

  const session = await env.DB
    .prepare('SELECT s.id FROM sessions s JOIN agents a ON s.agent_id = a.id WHERE s.id = ? AND a.id = ? AND a.team_id = ?')
    .bind(sessionId, daemon.agentId, daemon.teamId)
    .first()
  if (!session) return err('not_found', 404)
  if (!body.r2_log_key.startsWith(`${agentKeyPrefix(daemon.agentId)}${sessionId}/`) ||
      !(await isAgentUploadKey(env.DB, daemon.agentId, body.r2_log_key))) return err('invalid_key', 400)

  await env.DB.prepare('UPDATE sessions SET r2_log_key = ? WHERE id = ?')
    .bind(body.r2_log_key, sessionId)
    .run()

  return json({ ok: true })
}

/**
 * POST /daemon/permission/request
 *
 * Called by the daemon hook script when Claude Code fires a PermissionRequest event.
 * Creates a permission_request message in the task thread and transitions the task to
 * waiting_input so the portal user can reply. The existing batch heartbeat delivers
 * the reply back to the daemon (no new polling mechanism needed).
 */
export async function permissionRequest(req: Request, env: Env, _ctx: unknown, daemon: DaemonContext): Promise<Response> {
  const body = await req.json<{
    session_id?: string
    tool_name?: string
    tool_input?: unknown
    options?: string[]
  }>().catch(() => ({} as { session_id?: string; tool_name?: string; tool_input?: unknown; options?: string[] }))

  const { session_id, tool_name, tool_input, options } = body
  const agentId = daemon.agentId
  if (!session_id || !tool_name || tool_input === undefined) return err('missing_fields', 400)

  const session = await env.DB
    .prepare('SELECT s.task_id, t.subject, a.name AS agent_name FROM sessions s JOIN tasks t ON t.id = s.task_id JOIN agents a ON a.id = s.agent_id WHERE s.id = ? AND s.agent_id = ?')
    .bind(session_id, agentId)
    .first<{ task_id: string; subject: string; agent_name: string }>()
  if (!session) return err('not_found', 404)

  const optionsArr = Array.isArray(options) ? options.filter(o => typeof o === 'string') : []
  const payload: Record<string, unknown> = { tool_name, tool_input }
  if (optionsArr.length) payload.options = optionsArr
  const jsonPayload = JSON.stringify(payload)

  const msgId = ulid()
  const now = Date.now()
  const agentName = session.agent_name ?? 'Agent'
  const msgBody = `${agentName} needs permission to run ${tool_name}`

  await env.DB.batch([
    env.DB.prepare('INSERT INTO messages (id, task_id, sender_id, role, body, type, json_payload, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
      .bind(msgId, session.task_id, null, 'agent', msgBody, MessageType.PermissionRequest, jsonPayload, now),
    env.DB.prepare("UPDATE tasks SET status = ? WHERE id = ?").bind(TaskStatus.WaitingInput, session.task_id),
    env.DB.prepare("UPDATE agents SET status = ? WHERE id = ?").bind(AgentStatus.WaitingInput, agentId),
    env.DB.prepare("UPDATE agent_state SET mode = ?, updated_at = ? WHERE agent_id = ?").bind(AgentMode.WaitingInput, now, agentId),
  ])

  await notifyTeamMembers(env, session.task_id, `${agentName} needs permission`, `${session.subject} · ${tool_name}`)

  return json({ id: msgId }, 201)
}

/**
 * POST /daemon/supervisor/report
 *
 * Called by the local supervisor after its CLI session completes.
 * Inserts a message with role='supervisor' into the task thread so the
 * portal can display the supervisor's findings inline.
 */
export async function supervisorReport(req: Request, env: Env, _ctx: unknown, daemon: DaemonContext): Promise<Response> {
  const body = await req.json<{ task_id?: string; body?: string; type?: 'progress' | 'report' }>()
    .catch(() => ({} as { task_id?: string; body?: string; type?: 'progress' | 'report' }))
  const { task_id, body: msgBody, type } = body
  const agentId = daemon.agentId

  if (!task_id || !msgBody?.trim()) return err('missing_fields', 400)

  // Verify the task belongs to this agent so a rogue daemon can't inject
  // supervisor messages into arbitrary tasks.
  const task = await env.DB
    .prepare('SELECT id FROM tasks WHERE id = ? AND agent_id = ?')
    .bind(task_id, agentId)
    .first<{ id: string }>()
  if (!task) return err('not_found', 404)

  const msgId = ulid()
  const now = Date.now()

  // "progress" type: minimal message when task is running well (no push notification)
  // "report" type (default): full findings from supervisor intervention
  // Both insert a message with role='supervisor' so portal can display it inline.
  const msgType = type === 'progress' ? 'progress' : 'report'

  await env.DB
    .prepare('INSERT INTO messages (id, task_id, sender_id, role, body, type, created_at) VALUES (?, ?, ?, ?, ?, ?, ?)')
    .bind(msgId, task_id, null, 'supervisor', msgBody.trim(), msgType, now)
    .run()

  return json({ ok: true, message_id: msgId }, 201)
}

/**
 * GET /daemon/user/agents
 *
 * Returns all teams and their agents for the authenticated user.
 * Used by `tsq init` to discover which agents to configure on the machine.
 */
export async function userAgents(req: Request, env: Env, _ctx: unknown): Promise<Response> {
  const firebaseResult = await withFirebaseAuth(req, env)
  if (firebaseResult instanceof Response) return firebaseResult
  const revoked = await daemonsRevoked(env, firebaseResult)
  if (revoked) return revoked

  const { results: agents } = await env.DB
    .prepare(`
      SELECT a.id, a.name, a.team_id, t.name AS team_name
      FROM agents a
      JOIN teams t ON t.id = a.team_id
      JOIN team_members m ON m.team_id = a.team_id
      WHERE m.user_id = ?
      ORDER BY t.name, a.name
    `)
    .bind(firebaseResult.userId)
    .all<{ id: string; name: string; team_id: string; team_name: string }>()

  return json({ agents })
}

/**
 * POST /daemon/session/state
 *
 * Request:  { "sessions": ["sessionID1", "sessionID2", ...] }
 * Response: { "states": { "sessionID1": { "task_id": "...", "task_status": "done", "session_status": "closed" }, ... } }
 *
 * Used by orphan cleanup to detect stale tmux sessions.
 * Only sessions of agents in the caller's teams are returned; any other id is
 * omitted, exactly like an unknown one.
 */
export async function sessionState(req: Request, env: Env, _ctx: unknown): Promise<Response> {
  const body = await req.json<{ sessions?: string[] }>().catch(() => ({} as { sessions?: string[] }))
  const sessions = body.sessions ?? []
  if (!Array.isArray(sessions) || !sessions.length) return err('missing_fields', 400)
  // D1 binds at most 100 parameters per statement; one is the user id.
  if (sessions.length > 99 || sessions.some(id => typeof id !== 'string')) return err('invalid_sessions', 400)

  const box = await sandboxAuth(req, env)
  if (box instanceof Response) return box
  const authResult = box ?? await withFirebaseAuth(req, env)
  if (authResult instanceof Response) return authResult
  const revoked = 'signedInAt' in authResult ? await daemonsRevoked(env, authResult) : null
  if (revoked) return revoked
  if (box && sessions.length > 98) return err('invalid_sessions', 400)

  const placeholders = sessions.map(() => '?').join(',')
  const rows = await env.DB.prepare(`
    SELECT s.id, s.task_id, s.status AS session_status, t.status AS task_status
    FROM sessions s
    JOIN tasks t ON t.id = s.task_id
    JOIN agents a ON a.id = s.agent_id
    JOIN team_members m ON m.team_id = a.team_id AND m.user_id = ?
    WHERE s.id IN (${placeholders}) ${box ? 'AND s.agent_id IN (SELECT value FROM json_each(?))' : ''}
  `).bind(authResult.userId, ...sessions, ...(box ? [JSON.stringify(box.agentIds)] : [])).all<{ id: string; task_id: string; session_status: string; task_status: string }>()

  const states: Record<string, { task_id: string; task_status: string; session_status: string }> = {}
  for (const row of rows.results) {
    states[row.id] = {
      task_id: row.task_id,
      task_status: row.task_status,
      session_status: row.session_status,
    }
  }

  return json({ states })
}


/** Graph finals never flow through ordinary completion hooks or learning exports. */
async function captureGraphResult(env: Env, sessionId: string, agentId: string, text: string, status: string, canRunCloseSteps = false): Promise<Response | null> {
  if (env.ACTION_GRAPH_ENABLED === undefined) return null
  const attempt = await env.DB.prepare(`SELECT t.id,t.status,t.task_id,a.graph_id,a.role,g.team_id,s.status AS session_status
    FROM graph_attempts t JOIN graph_assignments a ON a.id=t.assignment_id JOIN graphs g ON g.id=a.graph_id
    LEFT JOIN sessions s ON s.id=t.session_id
    WHERE t.session_id=? AND t.agent_id=?`).bind(sessionId,agentId).first<{id:string;status:string;task_id:string;graph_id:string;role:Role;team_id:string;session_status:string|null}>()
  if (!attempt) return null
  const coordinator = () => env.GRAPH_COORDINATOR.get(env.GRAPH_COORDINATOR.idFromName(attempt.team_id))
  // The result is already recorded and the session was kept open for its end-of-session steps: this is the daemon
  // closing the session after the last of them. Free the agent now.
  if (attempt.status === 'completed' && attempt.session_status === 'running') {
    await env.DB.batch(closeSessionStatements(env.DB, agentId, sessionId, attempt.task_id, Date.now()))
    await bumpInboxVersion(env, agentId)
    try { await coordinator().command(attempt.graph_id,'tick',{team_id:attempt.team_id}) } catch(error) {console.error(JSON.stringify({event:'graph_close_wake_failed',graph_id:attempt.graph_id,error:String(error)}))}
    return json({ok:true,close:true,session_id:sessionId,graph_result:true})
  }
  if (status !== SessionStatus.Closed && status !== SessionStatus.WaitingInput) {
    // A failed launch has no grader output. Keep its diagnostic on the inbox task and let
    // maintenance handle retries/reconciliation. Repeated closes must never create a result.
    const now = Date.now()
    const diagnostic = status === 'crashed' && text.startsWith('Task could not start:')
    await env.DB.batch([
      ...(diagnostic ? [env.DB.prepare(`INSERT INTO messages(id,task_id,role,body,created_at)
        SELECT ?,task_id,'system',?,? FROM sessions WHERE id=? AND status='running'`)
        .bind(ulid(), text.slice(0, 4000), now, sessionId)] : []),
      env.DB.prepare("UPDATE sessions SET status=?,closed_at=? WHERE id=? AND status='running'").bind(status, now, sessionId),
      env.DB.prepare("UPDATE graph_attempts SET deadline=MIN(deadline,?) WHERE id=? AND status='running'").bind(now, attempt.id),
      ...releaseAgentStatements(env.DB, agentId, sessionId, now)
    ])
    await bumpInboxVersion(env, agentId)
    await coordinator().command(attempt.graph_id,'tick',{team_id:attempt.team_id})
    return json({ok:true,close:true,session_id:sessionId,graph_reconciliation:true})
  }
  const hold = canRunCloseSteps && (EXECUTION_ROLES as readonly string[]).includes(attempt.role)
  const graphId = await intake(env,sessionId,agentId,text,hold)

  if (graphId) {
    try { await env.GRAPH_COORDINATOR.get(env.GRAPH_COORDINATOR.idFromName(attempt.team_id)).command(graphId,'tick',{team_id:attempt.team_id}) } catch(error) {console.error(JSON.stringify({event:'graph_result_wake_failed',graph_id:graphId,error:String(error)}))}
  }
  const result=await env.DB.prepare('SELECT id FROM graph_results WHERE attempt_id=?').bind(attempt.id).first<{id:string}>()
  // Held open: the daemon runs the end-of-session steps one by one, then closes the session itself.
  const held = hold && !!(await env.DB.prepare("SELECT 1 AS x FROM sessions WHERE id=? AND status='running'").bind(sessionId).first())
    && !!(await env.DB.prepare("SELECT 1 AS x FROM graph_attempts WHERE id=? AND status='completed'").bind(attempt.id).first())
  if (held) return json({ok:true,close:false,close_steps:closeStepsFor(await isSandboxed(env.DB,agentId),SESSION_END_STEPS),session_id:sessionId,message_id:result?.id??null,graph_result:true})
  return json({ok:true,close:true,session_id:sessionId,message_id:result?.id??null,graph_result:true})
}
