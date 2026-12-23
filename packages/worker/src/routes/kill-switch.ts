import { json, err } from '../auth.js'
import { AgentMode, AgentStatus, TaskStatus } from '../statuses.js'
import type { AuthContext, Env } from '../types.js'
import { detachLostSessions } from './daemon.js'

// A kill switch covers one agent, one project, or one account (every daemon signed in
// as that user, sandboxes they own included). A daemon runs all of its agents in one
// process, so a switch on any of them stops the whole daemon.

/**
 * Whether a daemon of `userId` that runs `agentIds` must stop. `assigned` leaves out agents
 * the daemon only still lists because they moved to a sandbox: their own switch is for the
 * sandbox's daemon.
 */
export async function killSwitchOn(db: D1Database, userId: string, agentIds: string[], assigned = agentIds): Promise<boolean> {
  return !!(await db.prepare(`SELECT 1 AS x FROM users WHERE id=?1 AND kill_switch=1
    UNION ALL SELECT 1 FROM agents WHERE kill_switch=1 AND id IN (SELECT value FROM json_each(?3))
    UNION ALL SELECT 1 FROM teams WHERE kill_switch=1
      AND id IN (SELECT team_id FROM agents WHERE id IN (SELECT value FROM json_each(?2)))
    LIMIT 1`).bind(userId, JSON.stringify(agentIds), JSON.stringify(assigned)).first())
}

/**
 * Records what a killed daemon stops running, since it exits without reporting. As when a CLI
 * dies (sessionDetach), a task stays open and waits for a reply, so nothing resumes by itself
 * once the switch is off.
 */
export function stopAgentStatements(db: D1Database, agentId: string, device: string | undefined, now: number): D1PreparedStatement[] {
  const dev = device ?? '' // a daemon too old to name its device opened sessions without one
  return [
    db.prepare(`UPDATE tasks SET completed_at=NULL, status=CASE WHEN EXISTS (
        SELECT 1 FROM messages m WHERE m.task_id=tasks.id AND m.role='user' AND m.delivered_at IS NULL
        AND (m.scheduled_at IS NULL OR m.scheduled_at<=?3)) THEN ?4 ELSE ?5 END
      WHERE status IN (?5,?6) AND id IN (SELECT task_id FROM sessions WHERE agent_id=?1 AND closed_at IS NULL
        AND (daemon_device=?2 OR daemon_device IS NULL))
      AND NOT EXISTS (SELECT 1 FROM graph_attempts ga WHERE ga.task_id=tasks.id)`)
      .bind(agentId, dev, now, TaskStatus.Pending, TaskStatus.WaitingInput, TaskStatus.Running),
    ...detachLostSessions(db, agentId, dev, now),
    db.prepare("UPDATE portals SET status='done',completed_at=? WHERE agent_id=? AND status IN ('pending','running')").bind(now, agentId),
    db.prepare('UPDATE agents SET status=?,reset_pending=0 WHERE id=?').bind(AgentStatus.Offline, agentId),
    db.prepare('UPDATE agent_state SET mode=?,updated_at=? WHERE agent_id=?').bind(AgentMode.Idle, now, agentId),
  ]
}

async function read(env: Env, teamId: string, userId: string, canManage: boolean) {
  const [account, project, agents] = await env.DB.batch<Record<string, unknown>>([
    env.DB.prepare('SELECT kill_switch FROM users WHERE id=?').bind(userId),
    env.DB.prepare('SELECT kill_switch FROM teams WHERE id=?').bind(teamId),
    env.DB.prepare('SELECT id,name,kill_switch FROM agents WHERE team_id=? ORDER BY created_at').bind(teamId),
  ])
  return json({
    account: account.results[0]?.kill_switch === 1,
    project: project.results[0]?.kill_switch === 1,
    agents: agents.results.map(a => ({ id: a.id, name: a.name, enabled: a.kill_switch === 1 })),
    can_manage: canManage,
  })
}

// GET, PUT /teams/:teamId/kill-switch. PUT takes { scope: 'account' | 'project' | 'agent', agent_id?, enabled }.
// Any member may stop their own account; the project and its agents need an owner or maintainer.
export async function handle(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const teamId = new URL(req.url).pathname.split('/')[2]
  const member = await env.DB.prepare('SELECT role FROM team_members WHERE team_id=? AND user_id=?')
    .bind(teamId, auth.userId).first<{ role: string }>()
  if (!member) return err('not_found', 404)
  const canManage = member.role === 'owner' || member.role === 'maintainer'

  if (req.method === 'PUT') {
    const body = await req.json<{ scope?: string; agent_id?: string; enabled?: boolean }>().catch(() => null)
    if (typeof body?.enabled !== 'boolean') return err('missing_fields', 400)
    const on = body.enabled ? 1 : 0
    if (body.scope === 'account') {
      await env.DB.prepare('UPDATE users SET kill_switch=? WHERE id=?').bind(on, auth.userId).run()
    } else if (body.scope === 'project' || body.scope === 'agent') {
      if (!canManage) return err('forbidden', 403)
      if (body.scope === 'project') {
        await env.DB.prepare('UPDATE teams SET kill_switch=? WHERE id=?').bind(on, teamId).run()
      } else {
        if (typeof body.agent_id !== 'string') return err('missing_fields', 400)
        const changed = await env.DB.prepare('UPDATE agents SET kill_switch=? WHERE id=? AND team_id=?')
          .bind(on, body.agent_id, teamId).run()
        if (!changed.meta.changes) return err('not_found', 404)
      }
    } else return err('invalid_scope', 400)
    console.log(JSON.stringify({ event: 'kill_switch', scope: body.scope, enabled: body.enabled, team_id: teamId, agent_id: body.agent_id, user_id: auth.userId }))
  }
  return read(env, teamId, auth.userId, canManage)
}
