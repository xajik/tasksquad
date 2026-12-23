import { CloudFireAuth } from 'cloudfire-auth'
import { ulid } from 'ulidx'
import type { Env, AuthContext, DaemonContext } from './types.js'
import { authFailureResponse } from './middleware/rateLimit.js'

const CLI_TOKEN_PREFIX = 'tsq_cli_'
// Tokens of daemons, `tsq` and the native Mac app. Others belong to the iOS app and MCP.
const DAEMON_LABEL = 'CLI'
const ACCESS_REVOKED = 'access_revoked'
const CLI_TOKEN_TTL_MS = 90 * 24 * 60 * 60 * 1000 // 90 days

const isRevoked = (signedInAt: number, revokedAt: number | null | undefined) => !!revokedAt && signedInAt < revokedAt

/** Refuses a login from before the user revoked their daemons (revoke-access.ts). */
export async function daemonsRevoked(env: Env, auth: AuthContext): Promise<Response | null> {
  const row = await env.DB.prepare('SELECT daemons_revoked_at FROM users WHERE id=?').bind(auth.userId).first<{ daemons_revoked_at: number | null }>()
  return isRevoked(auth.signedInAt, row?.daemons_revoked_at) ? err(ACCESS_REVOKED, 401) : null
}

/** The same, and also refuses a login from before access to this agent was revoked. */
export async function agentRevoked(env: Env, auth: AuthContext, agentId: string): Promise<Response | null> {
  const row = await env.DB.prepare('SELECT access_revoked_at FROM agents WHERE id=?').bind(agentId).first<{ access_revoked_at: number | null }>()
  return isRevoked(auth.signedInAt, row?.access_revoked_at) ? err(ACCESS_REVOKED, 403) : daemonsRevoked(env, auth)
}

function getAuth(env: Env): CloudFireAuth {
  const serviceAccount = JSON.parse(atob(env.FIREBASE_SERVICE_ACCOUNT_KEY))
  return new CloudFireAuth(serviceAccount, env.JWKS_CACHE)
}

export async function withFirebaseAuth(
  req: Request,
  env: Env
): Promise<AuthContext | Response> {
  const header = req.headers.get('Authorization')
  if (!header?.startsWith('Bearer ')) {
    return new Response(JSON.stringify({ error: 'unauthorized' }), {
      status: 401,
      headers: { 'Content-Type': 'application/json' },
    })
  }

  const token = header.slice(7)

  // Long-lived CLI tokens are handled by a dedicated path — no Firebase call needed.
  if (token.startsWith(CLI_TOKEN_PREFIX)) {
    return withUserTokenAuth(req, token, env)
  }

  let decoded: { uid?: string; sub?: string; email?: string; auth_time?: number }

  try {
    const auth = getAuth(env)
    decoded = await auth.verifyIdToken(token)
  } catch {
    console.warn('[auth] Firebase ID token verification failed')
    const limited = await authFailureResponse(req, env)
    if (limited) return limited
    return new Response(JSON.stringify({ error: 'invalid_token' }), {
      status: 401,
      headers: { 'Content-Type': 'application/json' },
    })
  }

  const firebaseUid = decoded.uid ?? decoded.sub ?? ''
  if (!firebaseUid) return new Response(JSON.stringify({ error: 'invalid_token' }), {
    status: 401,
    headers: { 'Content-Type': 'application/json' },
  })
  const email = decoded.email ?? ''
  const { id: userId, plan } = await upsertUser(env.DB, firebaseUid, email)
  return { uid: firebaseUid, email, userId, plan, signedInAt: (decoded.auth_time ?? 0) * 1000 }
}

// withUserTokenAuth validates a tsq_cli_* token stored in user_cli_tokens.
async function withUserTokenAuth(req: Request, token: string, env: Env): Promise<AuthContext | Response> {
  const hash = await sha256(token)
  const row = await env.DB.prepare(`
    SELECT t.id, t.user_id, t.expires_at, t.label, COALESCE(t.signed_in_at, t.created_at) AS signed_in_at,
      u.firebase_uid, u.email, u.plan, u.daemons_revoked_at
    FROM user_cli_tokens t
    JOIN users u ON u.id = t.user_id
    WHERE t.token_hash = ?
  `).bind(hash).first<{ id: string; user_id: string; expires_at: number; label: string; signed_in_at: number; firebase_uid: string; email: string; plan: string; daemons_revoked_at: number | null }>()

  if (!row) {
    console.warn('[auth] CLI token not found — invalid or revoked')
    // Expired tokens are not counted: they are known tokens, typically a daemon still polling.
    const limited = await authFailureResponse(req, env)
    if (limited) return limited
    return new Response(JSON.stringify({ error: 'invalid_token' }), {
      status: 401,
      headers: { 'Content-Type': 'application/json' },
    })
  }

  if (row.expires_at < Date.now()) {
    const expiredAgo = Math.round((Date.now() - row.expires_at) / 86400000)
    console.warn(`[auth] CLI token expired ${expiredAgo}d ago for user ${row.user_id}`)
    return new Response(JSON.stringify({ error: 'token_expired' }), {
      status: 401,
      headers: { 'Content-Type': 'application/json' },
    })
  }

  // A daemon's token is worth nothing after a revocation. A heartbeat goes on, so that a kill
  // switch still reaches the daemon; withDaemonBatchAuth refuses it otherwise.
  if (row.label === DAEMON_LABEL && isRevoked(row.signed_in_at, row.daemons_revoked_at)
      && new URL(req.url).pathname !== '/daemon/heartbeat/batch') return err(ACCESS_REVOKED, 401)

  // Update last_used without blocking the response.
  env.DB.prepare('UPDATE user_cli_tokens SET last_used = ? WHERE id = ?')
    .bind(Date.now(), row.id).run().catch(() => {})

  return {
    uid: row.firebase_uid,
    email: row.email,
    userId: row.user_id,
    plan: row.plan === 'pro' ? 'pro' : 'free',
    signedInAt: row.signed_in_at,
  }
}

// mintCliToken creates a new long-lived CLI token for a user and returns the raw value.
// The raw token is returned exactly once — only its hash is stored in the DB.
export async function mintCliToken(
  env: Env,
  userId: string,
  signedInAt = Date.now(),
  label = DAEMON_LABEL,
  ttlMs = CLI_TOKEN_TTL_MS
): Promise<{ token: string; expiresAt: number }> {
  const randomBytes = new Uint8Array(32)
  crypto.getRandomValues(randomBytes)
  const raw = CLI_TOKEN_PREFIX + Array.from(randomBytes)
    .map(b => b.toString(16).padStart(2, '0')).join('')

  const hash = await sha256(raw)
  const id = ulid()
  const expiresAt = Date.now() + ttlMs

  await env.DB.prepare(
    'INSERT INTO user_cli_tokens (id, user_id, token_hash, label, expires_at, created_at, signed_in_at) VALUES (?, ?, ?, ?, ?, ?, ?)'
  ).bind(id, userId, hash, label, expiresAt, Date.now(), signedInAt).run()

  console.log(`[auth] minted CLI token for user ${userId}, expires ${new Date(expiresAt).toISOString()}`)
  return { token: raw, expiresAt }
}

async function upsertUser(db: D1Database, firebaseUid: string, email: string): Promise<{ id: string; plan: 'free' | 'pro' }> {
  const existing = await db
    .prepare('SELECT id, plan FROM users WHERE firebase_uid = ?')
    .bind(firebaseUid)
    .first<{ id: string; plan: string }>()

  if (existing) return { id: existing.id, plan: (existing.plan === 'pro' ? 'pro' : 'free') }

  const id = ulid()
  await db
    .prepare('INSERT INTO users (id, firebase_uid, email, created_at) VALUES (?, ?, ?, ?)')
    .bind(id, firebaseUid, email, Date.now())
    .run()

  return { id, plan: 'free' }
}

export type SandboxContext = Omit<DaemonContext, 'agentId'> & { agentIds: string[]; revokedIds: string[] }

// A sandbox's credential stands for every agent in it whose access was not revoked since.
// If its owner revoked their daemons, only a heartbeat gets through, marked `revoked`.
export async function sandboxAuth(req: Request, env: Env): Promise<SandboxContext | Response | null> {
  const header = req.headers.get('Authorization')
  if (!header?.startsWith('Bearer tsq_box_')) return null
  const { results } = await env.DB.prepare(`SELECT a.id,a.team_id,a.sandbox_id,a.sandbox_owner,
      COALESCE(a.sandbox_token_at,0) AS token_at,a.access_revoked_at,u.daemons_revoked_at FROM agents a
    JOIN users u ON u.id=a.sandbox_owner
    JOIN team_members m ON a.team_id=m.team_id AND a.sandbox_owner=m.user_id
    WHERE a.sandbox_hash=? AND m.role IN ('owner','maintainer')`)
    .bind(await sha256(header.slice(7))).all<{ id: string, team_id: string, sandbox_id: string, sandbox_owner: string, token_at: number, access_revoked_at: number | null, daemons_revoked_at: number | null }>()
  const row = results[0]
  if (!row) return err('invalid_token', 401)
  const revoked = results.some(r => isRevoked(r.token_at, r.daemons_revoked_at))
  if (revoked && new URL(req.url).pathname !== '/daemon/heartbeat/batch') return err(ACCESS_REVOKED, 401)
  const [open, revokedIds] = [false, true].map(want => results.filter(r => isRevoked(r.token_at, r.access_revoked_at) === want).map(r => r.id))
  return { agentIds: open, revokedIds, revoked, teamId: row.team_id, userId: row.sandbox_owner, tokenId: row.sandbox_id }
}

// withDaemonAgentAuth authenticates a daemon request using a Firebase ID token
// (Authorization: Bearer) and validates that the agent in X-TSQ-Agent header
// belongs to one of the authenticated user's teams.
export async function withDaemonAgentAuth(
  req: Request,
  env: Env
): Promise<DaemonContext | Response> {
  const box = await sandboxAuth(req, env)
  if (box instanceof Response) return box
  if (box) {
    const { agentIds, revokedIds, ...rest } = box
    const agentId = req.headers.get('X-TSQ-Agent')
    if (agentId && revokedIds.includes(agentId)) return err(ACCESS_REVOKED, 403)
    return agentId && agentIds.includes(agentId) ? { ...rest, agentId } : err('forbidden', 403)
  }
  const firebaseResult = await withFirebaseAuth(req, env)
  if (firebaseResult instanceof Response) return firebaseResult

  const agentId = req.headers.get('X-TSQ-Agent')
  if (!agentId) {
    return new Response(JSON.stringify({ error: 'missing_agent_id' }), {
      status: 400,
      headers: { 'Content-Type': 'application/json' },
    })
  }

  // Verify the agent belongs to a team the user is a member of.
  const row = await env.DB
    .prepare(`
      SELECT a.team_id, a.access_revoked_at, u.daemons_revoked_at
      FROM agents a
      JOIN team_members m ON m.team_id = a.team_id
      JOIN users u ON u.id = m.user_id
      WHERE a.id = ? AND m.user_id = ? AND a.sandbox_id IS NULL
    `)
    .bind(agentId, firebaseResult.userId)
    .first<{ team_id: string; access_revoked_at: number | null; daemons_revoked_at: number | null }>()

  if (!row) {
    return new Response(JSON.stringify({ error: 'forbidden' }), {
      status: 403,
      headers: { 'Content-Type': 'application/json' },
    })
  }

  if (isRevoked(firebaseResult.signedInAt, row.daemons_revoked_at)) return err(ACCESS_REVOKED, 401)
  if (isRevoked(firebaseResult.signedInAt, row.access_revoked_at)) return err(ACCESS_REVOKED, 403)

  return { teamId: row.team_id, agentId, userId: firebaseResult.userId, tokenId: '' }
}

// withDaemonBatchAuth authenticates a batch heartbeat using a Firebase ID token
// and validates that all supplied agent IDs belong to the authenticated user's teams.
export async function withDaemonBatchAuth(
  req: Request,
  agentIds: string[],
  env: Env
): Promise<DaemonContext[] | Response> {
  const box = await sandboxAuth(req, env)
  if (box instanceof Response) return box
  if (box) {
    // An agent that was deleted or removed from the sandbox stays in its config until the daemon
    // restarts. Tell that one to stop, without taking the others offline.
    const { agentIds: members, revokedIds, ...rest } = box
    if (!agentIds.some(id => members.includes(id) || revokedIds.includes(id))) return err('forbidden', 403)
    return agentIds.map(agentId => ({ ...rest, agentId, reserved: !members.includes(agentId) }))
  }
  const firebaseResult = await withFirebaseAuth(req, env)
  if (firebaseResult instanceof Response) return firebaseResult

  if (!agentIds.length) {
    return new Response(JSON.stringify({ error: 'forbidden' }), {
      status: 403,
      headers: { 'Content-Type': 'application/json' },
    })
  }

  // Verify all agents belong to teams the user is a member of (single batch query).
  const batchResults = await env.DB.batch(
    agentIds.map(id =>
      env.DB.prepare(`
        SELECT a.id, a.team_id, a.sandbox_id, a.access_revoked_at, u.daemons_revoked_at
        FROM agents a
        JOIN team_members m ON m.team_id = a.team_id
        JOIN users u ON u.id = m.user_id
        WHERE a.id = ? AND m.user_id = ?
      `).bind(id, firebaseResult.userId)
    )
  )
  type Row = { id: string; team_id: string; sandbox_id: string | null; access_revoked_at: number | null; daemons_revoked_at: number | null }
  const rows = batchResults.map(r => r.results[0] as Row | undefined)

  if (rows.some(r => !r)) {
    return new Response(JSON.stringify({ error: 'forbidden' }), {
      status: 403,
      headers: { 'Content-Type': 'application/json' },
    })
  }

  return (rows as Row[]).map(r => ({
    reserved: !!r.sandbox_id || isRevoked(firebaseResult.signedInAt, r.access_revoked_at),
    revoked: isRevoked(firebaseResult.signedInAt, r.daemons_revoked_at),
    teamId: r.team_id,
    agentId: r.id,
    userId: firebaseResult.userId,
    tokenId: '',
  }))
}

export async function sha256(text: string): Promise<string> {
  const buf = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text))
  return Array.from(new Uint8Array(buf))
    .map(b => b.toString(16).padStart(2, '0'))
    .join('')
}

// revokeCliToken deletes the CLI token used in the current request.
// Called by `tsq logout` — the token is deleted immediately and any subsequent
// request using it will receive 401 invalid_token.
export async function revokeCliToken(req: Request, env: Env): Promise<Response> {
  const header = req.headers.get('Authorization')
  const token = header?.startsWith('Bearer ') ? header.slice(7) : null
  if (!token?.startsWith(CLI_TOKEN_PREFIX)) return err('invalid_token', 401)

  const hash = await sha256(token)
  const result = await env.DB
    .prepare('DELETE FROM user_cli_tokens WHERE token_hash = ?')
    .bind(hash)
    .run()

  if (!result.meta.changes) return err('invalid_token', 401)
  return json({ ok: true })
}

// Used by SSE routes where EventSource cannot send Authorization header
export async function verifyTokenString(token: string, env: Env): Promise<AuthContext | null> {
  try {
    const auth = getAuth(env)
    const decoded = await auth.verifyIdToken(token) as { uid?: string; sub?: string; email?: string; auth_time?: number }
    const firebaseUid = decoded.uid ?? decoded.sub ?? ''
    if (!firebaseUid) return null
    const email = decoded.email ?? ''
    const { id: userId, plan } = await upsertUser(env.DB, firebaseUid, email)
    return { uid: firebaseUid, email, userId, plan, signedInAt: (decoded.auth_time ?? 0) * 1000 }
  } catch {
    return null
  }
}

export function json(data: unknown, status = 200): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: { 'Content-Type': 'application/json' },
  })
}

export function err(message: string, status: number): Response {
  return json({ error: message }, status)
}
