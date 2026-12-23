import { json, err } from '../auth.js'
import type { AuthContext, Env } from '../types.js'

// Revoking access makes daemon logins invalid until someone signs in again. It stops no
// process: that is the kill switch (kill-switch.ts), which still reaches a revoked daemon.
// - daemons: every daemon and sandbox signed in as the caller. The next heartbeat answers
//   401 access_revoked, and the daemon deletes its login.
// - agent, project: the server refuses the current logins for those agents only, whoever
//   signed them in. Their daemons keep running their other agents.
// The checks are in auth.ts. Web, iOS and MCP sign-ins are not affected.

async function read(env: Env, teamId: string, userId: string, canManage: boolean) {
  const [user, agents] = await env.DB.batch<Record<string, unknown>>([
    env.DB.prepare('SELECT daemons_revoked_at FROM users WHERE id=?').bind(userId),
    env.DB.prepare('SELECT id,name,access_revoked_at FROM agents WHERE team_id=? ORDER BY created_at').bind(teamId),
  ])
  return json({
    daemons_revoked_at: user.results[0]?.daemons_revoked_at ?? null,
    agents: agents.results.map(a => ({ id: a.id, name: a.name, revoked_at: a.access_revoked_at ?? null })),
    can_manage: canManage,
  })
}

/**
 * Cuts open terminals, which are authorized only when they connect: all of these agents', or
 * only those of `userId`'s daemons, since a daemon doesn't connect a lost terminal again.
 */
async function closeRelays(env: Env, agentIds: string[], userId?: string): Promise<void> {
  const { results } = await env.DB.prepare(`SELECT s.id FROM sessions s WHERE s.closed_at IS NULL AND s.agent_id IN (SELECT value FROM json_each(?1))
    UNION SELECT p.session_id FROM portals p WHERE p.status='running' AND p.session_id=p.id AND p.agent_id IN (SELECT value FROM json_each(?1))`)
    .bind(JSON.stringify(agentIds)).all<{ id: string }>()
  for (let i = 0; i < results.length; i += 20) {
    await Promise.all(results.slice(i, i + 20).map(({ id }) =>
      env.TERMINAL_RELAY.get(env.TERMINAL_RELAY.idFromName(id)).fetch('https://relay/internal/close' + (userId ? '?user=' + encodeURIComponent(userId) : ''), { method: 'POST' })
        .catch(e => console.error('[revoke-access] relay close failed', id, e))))
  }
}

// GET, POST /teams/:teamId/revoke-access. POST takes { scope: 'daemons' | 'project' | 'agent', agent_id? }.
// Any member may revoke their own daemons; agents need an owner or maintainer.
export async function handle(req: Request, env: Env, ctx: ExecutionContext, auth: AuthContext): Promise<Response> {
  const teamId = new URL(req.url).pathname.split('/')[2]
  const member = await env.DB.prepare('SELECT role FROM team_members WHERE team_id=? AND user_id=?')
    .bind(teamId, auth.userId).first<{ role: string }>()
  if (!member) return err('not_found', 404)
  const canManage = member.role === 'owner' || member.role === 'maintainer'

  if (req.method === 'POST') {
    const body = await req.json<{ scope?: string; agent_id?: string }>().catch(() => null)
    const now = Date.now()
    let agents: { id: string }[]
    if (body?.scope === 'daemons') {
      await env.DB.prepare('UPDATE users SET daemons_revoked_at=? WHERE id=?').bind(now, auth.userId).run()
      agents = (await env.DB.prepare('SELECT a.id FROM agents a JOIN team_members m ON m.team_id=a.team_id WHERE m.user_id=?')
        .bind(auth.userId).all<{ id: string }>()).results
    } else if (body?.scope === 'project' || body?.scope === 'agent') {
      if (!canManage) return err('forbidden', 403)
      if (body.scope === 'agent' && typeof body.agent_id !== 'string') return err('missing_fields', 400)
      agents = (await env.DB.prepare(`UPDATE agents SET access_revoked_at=?1,status='offline'
        WHERE team_id=?2 AND (?3 IS NULL OR id=?3) RETURNING id`)
        .bind(now, teamId, body.scope === 'agent' ? body.agent_id! : null).all<{ id: string }>()).results
      if (body.scope === 'agent' && !agents.length) return err('not_found', 404)
    } else return err('invalid_scope', 400)
    ctx.waitUntil(closeRelays(env, agents.map(a => a.id), body.scope === 'daemons' ? auth.userId : undefined))
    console.log(JSON.stringify({ event: 'access_revoked', scope: body.scope, team_id: teamId, agent_id: body.agent_id, user_id: auth.userId }))
  }
  return read(env, teamId, auth.userId, canManage)
}
