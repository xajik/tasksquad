import { err, json, sha256 } from '../auth.js'
import type { AuthContext, Env } from '../types.js'

const available = `sandbox_id IS NULL AND (last_seen IS NULL OR last_seen < ?)
  AND NOT EXISTS (SELECT 1 FROM sessions WHERE agent_id = agents.id AND closed_at IS NULL)
  AND NOT EXISTS (SELECT 1 FROM portals WHERE agent_id = agents.id AND status = 'running')`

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
    const rows = await env.DB.prepare(`SELECT id,name,last_seen,sandbox_id,sandbox_seen
      FROM agents WHERE team_id=? AND (sandbox_id IS NOT NULL OR (${available})) ORDER BY name`)
      .bind(team, cutoff).all()
    return json({ agents: rows.results })
  }
  const body = await req.json<{ device?: string, takeover?: boolean }>().catch(() => null)
  const device = body?.device
  if (typeof device !== 'string' || !/^[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}$/i.test(device)) return err('invalid_device', 400)
  if (req.method === 'DELETE') {
    // An old local record must never release a replacement assignment.
    await env.DB.prepare(`UPDATE agents SET sandbox_id=NULL,sandbox_owner=NULL,sandbox_hash=NULL,
      sandbox_seen=NULL,status='offline' WHERE id=? AND team_id=? AND sandbox_id=?`)
      .bind(agent, team, device).run()
    return json({ ok: true })
  }
  // Repeating a request after an interrupted install rotates the credential for the same owner/device.
  const token = 'tsq_box_' + crypto.randomUUID() + crypto.randomUUID()
  const claim = await env.DB.prepare(`UPDATE agents SET sandbox_id=?,sandbox_owner=?,sandbox_hash=?,sandbox_seen=NULL
    WHERE id=? AND team_id=? AND ((${available} AND (last_seen IS NULL OR ?=1))
      OR (sandbox_id=? AND sandbox_owner=?))`)
    .bind(device, auth.userId, await sha256(token), agent, team, cutoff, body?.takeover === true ? 1 : 0,
      device, auth.userId).run()
  if (!claim.meta.changes) return err('agent_unavailable', 409)
  return new Response(JSON.stringify({ token }), {
    headers: { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
  })
}
