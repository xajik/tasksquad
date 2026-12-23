import { agentRevoked, err, json, sha256 } from '../auth.js'
import type { AuthContext, Env } from '../types.js'
import { detachLostSessions } from './daemon.js'

const busy = `(EXISTS (SELECT 1 FROM sessions WHERE agent_id = agents.id AND closed_at IS NULL)
  OR EXISTS (SELECT 1 FROM portals WHERE agent_id = agents.id AND status = 'running'))`
// A recent heartbeat means a daemon elsewhere runs the agent, unless it came from a sandbox that has
// since released it: DELETE leaves sandbox_seen equal to last_seen, and any other heartbeat clears it.
const available = `sandbox_id IS NULL AND (last_seen IS NULL OR last_seen < ? OR last_seen = sandbox_seen) AND NOT ${busy}`

// A sandbox token may not publish skills (see daemonRoute), so a sandbox agent never gets the
// end-of-session step whose only job is to publish one: it would always end in a 403.
export const SKILL_PUBLISH_STEP = '/tsq-end-session-learning'

export function closeStepsFor(sandboxed: boolean, steps: string[]): string[] {
  return sandboxed ? steps.filter(step => step.trim().split(/\s+/)[0] !== SKILL_PUBLISH_STEP) : steps
}

export async function isSandboxed(db: D1Database, agentId: string): Promise<boolean> {
  return !!(await db.prepare('SELECT 1 AS x FROM agents WHERE id=? AND sandbox_id IS NOT NULL').bind(agentId).first())
}

// GET /teams/:teamId/sandboxes, PUT or DELETE /teams/:teamId/sandboxes/:agentId
export async function manage(req: Request, env: Env, _: unknown, auth: AuthContext) {
  const [, , team, , agent] = new URL(req.url).pathname.split('/')
  const member = await env.DB.prepare(`SELECT 1 FROM team_members WHERE team_id=? AND user_id=?
    AND role IN ('owner','maintainer')`).bind(team, auth.userId).first()
  if (!member) return err('forbidden', 403)
  const cutoff = Date.now() - 300_000
  if (req.method === 'GET') {
    const rows = await env.DB.prepare(`SELECT id,name,last_seen,sandbox_id,sandbox_seen,${busy} AS busy
      FROM agents WHERE team_id=? AND (sandbox_id IS NOT NULL OR (${available})) ORDER BY name`)
      .bind(team, cutoff).all()
    return json({ agents: rows.results })
  }
  const body = await req.json<{ device?: string, takeover?: boolean, join?: boolean }>().catch(() => null)
  const device = body?.device
  if (typeof device !== 'string' || !/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(device)) return err('invalid_device', 400)
  if (req.method === 'DELETE') {
    // An old local record must never release a replacement assignment.
    const assigned = await env.DB.prepare('SELECT 1 FROM agents WHERE id=? AND team_id=? AND sandbox_id=?')
      .bind(agent, team, device).first()
    if (!assigned) return json({ ok: true })
    // The VM is gone and can't report its sessions closed. Left open, they'd keep the agent busy for good.
    await env.DB.batch([
      ...detachLostSessions(env.DB, agent, device, Date.now()),
      env.DB.prepare(`UPDATE portals SET status='done',completed_at=? WHERE agent_id=? AND status='running'
        AND EXISTS (SELECT 1 FROM agents WHERE id=portals.agent_id AND sandbox_id=?)`).bind(Date.now(), agent, device),
      env.DB.prepare(`UPDATE agents SET sandbox_id=NULL,sandbox_owner=NULL,sandbox_hash=NULL,
        sandbox_seen=last_seen,status='offline' WHERE id=? AND team_id=? AND sandbox_id=?`).bind(agent, team, device),
    ])
    return json({ ok: true })
  }
  // Connecting hands out a credential, so a login from before access was revoked may not.
  const revoked = await agentRevoked(env, auth, agent)
  if (revoked) return revoked
  const takeover = body?.takeover === true ? 1 : 0
  if (body?.join === true) {
    // Adds an agent to a sandbox that already runs others. It takes over their credential, so they stay connected.
    const joined = await env.DB.prepare(`UPDATE agents SET sandbox_id=?1,sandbox_owner=?2,sandbox_seen=NULL,
      (sandbox_hash,sandbox_token_at)=(SELECT s.sandbox_hash,s.sandbox_token_at FROM agents s WHERE s.sandbox_id=?1 AND s.sandbox_owner=?2 AND s.team_id=?4 LIMIT 1)
      WHERE id=?3 AND team_id=?4
      AND EXISTS (SELECT 1 FROM agents s WHERE s.sandbox_id=?1 AND s.sandbox_owner=?2 AND s.team_id=?4)
      AND ((${available.replace('?', '?5')} AND (last_seen IS NULL OR ?6=1)) OR (sandbox_id=?1 AND sandbox_owner=?2))`)
      .bind(device, auth.userId, agent, team, cutoff, takeover).run()
    return joined.meta.changes ? json({ joined: true }) : err('agent_unavailable', 409)
  }
  // Repeating a request after an interrupted install rotates the credential for the same owner/device,
  // for every agent in the sandbox at once. A new agent only gets into an occupied sandbox by joining.
  const token = 'tsq_box_' + crypto.randomUUID() + crypto.randomUUID()
  const hash = await sha256(token)
  const now = Date.now()
  const [claim] = await env.DB.batch([
    env.DB.prepare(`UPDATE agents SET sandbox_id=?1,sandbox_owner=?2,sandbox_hash=?7,sandbox_token_at=?8,sandbox_seen=NULL
      WHERE id=?3 AND team_id=?4
      AND ((${available.replace('?', '?5')} AND (last_seen IS NULL OR ?6=1)
          AND NOT EXISTS (SELECT 1 FROM agents s WHERE s.sandbox_id=?1))
        OR (sandbox_id=?1 AND sandbox_owner=?2))`)
      .bind(device, auth.userId, agent, team, cutoff, takeover, hash, now),
    env.DB.prepare(`UPDATE agents SET sandbox_hash=?1,sandbox_token_at=?6,sandbox_seen=NULL
      WHERE sandbox_id=?2 AND sandbox_owner=?3 AND team_id=?4 AND id<>?5
      AND EXISTS (SELECT 1 FROM agents s WHERE s.id=?5 AND s.sandbox_hash=?1)`)
      .bind(hash, device, auth.userId, team, agent, now),
  ])
  if (!claim.meta.changes) return err('agent_unavailable', 409)
  return new Response(JSON.stringify({ token }), {
    headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
  })
}
