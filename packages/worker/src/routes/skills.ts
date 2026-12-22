import { ulid } from 'ulidx'
import { json, err } from '../auth.js'
import type { Env, AuthContext, DaemonContext } from '../types.js'
import { requireMember, requireMaintainer, contentEtag, validResourceName, sessionTaskId, INVALID_NAME, MAINTAINER_REQUIRED } from './helpers.js'
import { parseSkillFiles, encodeSkillFiles, unpackSkill, withFiles } from '../skill-files.js'

// Reads the optional files of a request body. Omitted files mean "leave them as they
// are", so clients that only know about content never wipe a skill's scripts.
async function readFiles(input: unknown): Promise<{ json: string; etag: string } | null | Response> {
  if (input === undefined) return null
  const parsed = parseSkillFiles(input)
  return 'error' in parsed ? err(parsed.error, 400) : encodeSkillFiles(parsed.files)
}

// ─── Skills ──────────────────────────────────────────────────────────────────

export async function list(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const teamId = url.pathname.split('/')[2] // /teams/:teamId/skills

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const rows = await env.DB
    .prepare(`
      SELECT id, team_id, name, description, author_id, agent_id,
             (SELECT a.name FROM agents a WHERE a.id = skills.agent_id) AS agent_name,
             etag, files_etag, json_array_length(files) AS file_count, is_default, auto_install, created_at, updated_at
      FROM skills
      WHERE team_id = ? OR is_default = 1
      ORDER BY is_default ASC, name ASC
    `)
    .bind(teamId)
    .all()

  return json({ skills: rows.results })
}

export async function create(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const teamId = url.pathname.split('/')[2]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const body = await req.json<{ name: string; description: string; content: string; auto_install?: boolean; files?: unknown }>()
  const { name, description, content, auto_install } = body
  if (!name || !content) return err('missing_fields', 400)
  if (!validResourceName(name)) return err(INVALID_NAME, 400)
  const files = await readFiles(body.files)
  if (files instanceof Response) return files

  const now = Date.now()
  const etag = await contentEtag(content)
  const autoInstallVal = auto_install ? 1 : 0

  // Check if skill already exists for this team
  const existing = await env.DB
    .prepare('SELECT id, version, auto_install FROM skills WHERE team_id = ? AND name = ?')
    .bind(teamId, name)
    .first<{ id: string; version: number; auto_install: number }>()

  if ((auto_install || existing?.auto_install) && !(await requireMaintainer(env.DB, teamId, auth.userId))) {
    return err(MAINTAINER_REQUIRED, 403)
  }

  if (existing) {
    // Update existing skill
    await env.DB
      .prepare(`
        UPDATE skills SET
          description = ?,
          content = ?,
          author_id = ?,
          agent_id = NULL,
          task_id = NULL,
          etag = ?,
          files = coalesce(?, files),
          files_etag = coalesce(?, files_etag),
          auto_install = ?,
          version = version + 1,
          updated_at = ?
        WHERE id = ?
      `)
      .bind(description ?? '', content, auth.userId, etag, files?.json ?? null, files?.etag ?? null, autoInstallVal, now, existing.id)
      .run()
    return json({ id: existing.id, name, etag, version: existing.version + 1 }, 200)
  }

  // Insert new skill
  const id = ulid()
  await env.DB
    .prepare(`
      INSERT INTO skills (id, team_id, name, description, content, author_id, etag, is_default, auto_install, version, created_at, updated_at, files, files_etag)
      VALUES (?, ?, ?, ?, ?, ?, ?, 0, ?, 1, ?, ?, ?, ?)
    `)
    .bind(id, teamId, name, description ?? '', content, auth.userId, etag, autoInstallVal, now, now, files?.json ?? '[]', files?.etag ?? '')
    .run()

  return json({ id, name, etag, version: 1 }, 201)
}

export async function get(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const skillId = parts[4]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const skill = await env.DB
    .prepare('SELECT * FROM skills WHERE id = ? AND (team_id = ? OR is_default = 1)')
    .bind(skillId, teamId)
    .first()

  if (!skill) return err('not_found', 404)
  return json(withFiles(skill))
}

export async function update(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const skillId = parts[4]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const existing = await env.DB
    .prepare('SELECT id, is_default, team_id, auto_install FROM skills WHERE id = ?')
    .bind(skillId)
    .first<{ id: string; is_default: number; team_id: string | null; auto_install: number }>()
  if (!existing) return err('not_found', 404)
  if (existing.is_default) return err('cannot_modify_default', 403)
  if (existing.team_id !== teamId) return err('not_found', 404)

  const body = await req.json<{ name?: string; description?: string; content?: string; auto_install?: boolean; files?: unknown }>()
  if (body.name !== undefined && !validResourceName(body.name)) return err(INVALID_NAME, 400)
  if ((existing.auto_install || body.auto_install) && !(await requireMaintainer(env.DB, teamId, auth.userId))) {
    return err(MAINTAINER_REQUIRED, 403)
  }
  const files = await readFiles(body.files)
  if (files instanceof Response) return files
  const now = Date.now()

  let etag: string | undefined
  if (body.content !== undefined) {
    etag = await contentEtag(body.content)
  }

  await env.DB
    .prepare(`
      UPDATE skills
      SET name         = coalesce(?, name),
          description  = coalesce(?, description),
          content      = coalesce(?, content),
          etag         = coalesce(?, etag),
          files        = coalesce(?, files),
          files_etag   = coalesce(?, files_etag),
          auto_install = coalesce(?, auto_install),
          version      = CASE WHEN ? IS NOT NULL THEN version + 1 ELSE version END,
          updated_at   = ?
      WHERE id = ?
    `)
    .bind(
      body.name ?? null,
      body.description ?? null,
      body.content ?? null,
      etag ?? null,
      files?.json ?? null,
      files?.etag ?? null,
      body.auto_install !== undefined ? (body.auto_install ? 1 : 0) : null,
      body.content ?? files?.json ?? null, // drives version increment — only bumps when content or files change
      now,
      skillId,
    )
    .run()

  return json({ ok: true })
}

export async function remove(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const skillId = parts[4]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const existing = await env.DB
    .prepare('SELECT is_default, team_id, auto_install FROM skills WHERE id = ?')
    .bind(skillId)
    .first<{ is_default: number; team_id: string | null; auto_install: number }>()
  if (!existing) return err('not_found', 404)
  if (existing.is_default) return err('cannot_delete_default', 403)
  if (existing.team_id !== teamId) return err('not_found', 404)
  if (existing.auto_install && !(await requireMaintainer(env.DB, teamId, auth.userId))) return err(MAINTAINER_REQUIRED, 403)

  await env.DB.prepare('DELETE FROM skills WHERE id = ?').bind(skillId).run()
  return new Response(null, { status: 204 })
}

// ─── Daemon list (for sync) ───────────────────────────────────────────────────

// GET /daemon/user/skills?agent_id=XXX
// Returns auto_install skills + default skills for the agent's team.
// Uses Firebase auth (called by daemon's hourly sync via api.Get).
export async function userSkills(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const agentId = url.searchParams.get('agent_id')
  if (!agentId) return err('agent_id_required', 400)

  // Resolve teamId from agentId
  const agent = await env.DB
    .prepare('SELECT team_id FROM agents WHERE id = ?')
    .bind(agentId)
    .first<{ team_id: string }>()
  if (!agent) return err('not_found', 404)

  const teamId = agent.team_id
  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const rows = await env.DB
    .prepare(`
      SELECT id, team_id, name, description, author_id, etag, files_etag, json_array_length(files) AS file_count, is_default, auto_install, created_at, updated_at
      FROM skills AS resource
      WHERE (team_id = ? AND auto_install = 1)
         OR (is_default = 1 AND NOT EXISTS (
           SELECT 1 FROM skills AS override
           WHERE override.team_id = ? AND override.name = resource.name AND override.is_default = 0
         ))
      ORDER BY name ASC, id ASC
    `)
    .bind(teamId, teamId)
    .all()

  return json({ skills: rows.results })
}

// ─── Daemon skill fetch ────────────────────────────────────────────────────────

// GET /daemon/skills/:skillId
// Returns the full skill (including content) for a skill the user can access:
// default skills (is_default = 1) or skills belonging to a team the user is a member of.
export async function daemonSkillGet(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const skillId = url.pathname.split('/').pop() ?? ''
  if (!skillId) return err('skill_id_required', 400)

  const skill = await env.DB
    .prepare('SELECT * FROM skills WHERE id = ?')
    .bind(skillId)
    .first<Record<string, unknown> & { team_id: string | null; is_default: number; etag: string; files_etag: string }>()

  if (!skill) return err('not_found', 404)

  // Allow access for default skills (no team ownership check needed)
  if (!skill.is_default) {
    if (!skill.team_id) return err('not_found', 404)
    if (!(await requireMember(env.DB, skill.team_id as string, auth.userId))) return err('not_found', 404)
  }

  // Conditional GET: return 304 if client already has the current version
  const ifNoneMatch = req.headers.get('If-None-Match')
  if (ifNoneMatch && ifNoneMatch === skill.etag + skill.files_etag) {
    return new Response(null, { status: 304 })
  }

  return json(withFiles(skill))
}

// ─── Daemon upsert ─────────────────────────────────────────────────────────────


export async function daemonUpsert(req: Request, env: Env, _ctx: unknown, daemon: DaemonContext): Promise<Response> {
  let body = await req.json<{ name: string; description?: string; content: string; files?: unknown; archive?: unknown }>()
  // An archive is the whole skill: it replaces the content and every file of an existing one.
  const isArchive = body.archive !== undefined
  if (isArchive) {
    const skill = unpackSkill(body.archive)
    if ('error' in skill) return err(skill.error, 400)
    body = { name: body.name || skill.name, description: body.description || skill.description, content: skill.content, files: skill.files }
  }
  const { name, description, content } = body
  const fileCount = isArchive ? { file_count: (body.files as unknown[]).length } : {}

  if (!name || !content) return err('missing_fields', 400)
  if (!name.startsWith('tsq-')) return err('name_must_start_with_tsq', 400)
  if (!validResourceName(name)) return err(INVALID_NAME, 400)
  const files = await readFiles(body.files)
  if (files instanceof Response) return files

  const { teamId, agentId } = daemon
  const now = Date.now()
  const etag = await contentEtag(content)
  const taskId = await sessionTaskId(req, env.DB, teamId, agentId)

  // If a team-scoped skill with this name already exists, update it.
  const existing = await env.DB
    .prepare('SELECT id, version, auto_install FROM skills WHERE name = ? AND team_id = ?')
    .bind(name, teamId)
    .first<{ id: string; version: number; auto_install: number }>()

  if (existing) {
    // Auto-install skills reach every teammate's machine; only maintainers may change them.
    if (!daemon.tokenId && existing.auto_install && !(await requireMaintainer(env.DB, teamId, daemon.userId))) return err(MAINTAINER_REQUIRED, 403)

    // A sandbox may only edit its own optional skills, even when its owner is a maintainer.
    // Check at write time in case ownership or auto-install changed after lookup.
    const result = await env.DB
      .prepare(`
        UPDATE skills SET
          description = ?,
          content     = ?,
          etag        = ?,
          files       = coalesce(?, files),
          files_etag  = coalesce(?, files_etag),
          agent_id    = ?,
          task_id     = ?,
          version     = version + 1,
          updated_at  = ?
        WHERE id = ? AND team_id = ? AND name = ?
          AND (? = 0 OR (agent_id = ? AND auto_install = 0 AND is_default = 0))
      `)
      .bind(description ?? '', content, etag, files?.json ?? null, files?.etag ?? null, agentId, taskId, now, existing.id, teamId, name, daemon.tokenId ? 1 : 0, agentId)
      .run()
    if (!result.meta.changes) return err('forbidden', 403)
    return json({ id: existing.id, name, etag, version: existing.version + 1, agent_id: agentId, ...fileCount }, 200)
  }

  // Check for collision with a global default — can't overwrite those.
  const defaultCollision = await env.DB
    .prepare('SELECT id FROM skills WHERE name = ? AND is_default = 1 LIMIT 1')
    .bind(name)
    .first<{ id: string }>()

  // Renaming would make every push of the same archive a new skill.
  if (defaultCollision && isArchive) return err(`"${name}" is a built-in skill. Choose another name.`, 409)
  const finalName = defaultCollision ? `${name}-${now}` : name
  if (!validResourceName(finalName)) return err(INVALID_NAME, 400)

  const id = ulid()
  await env.DB
    .prepare(`
      INSERT INTO skills (id, team_id, name, description, content, author_id, agent_id, task_id, etag, is_default, auto_install, version, created_at, updated_at, files, files_etag)
      VALUES (?, ?, ?, ?, ?, NULL, ?, ?, ?, 0, 0, 1, ?, ?, ?, ?)
    `)
    .bind(id, teamId, finalName, description ?? '', content, agentId, taskId, etag, now, now, files?.json ?? '[]', files?.etag ?? '')
    .run()

  return json({ id, name: finalName, etag, version: 1, agent_id: agentId, ...fileCount }, 201)
}

// GET /daemon/skills[?name=] — read by `tsq skill list|get` through the daemon's
// /agent/skills proxy. Team comes from the authenticated agent. Without a name it
// lists metadata for the team's and the default skills; with one it returns that
// skill, preferring the team's copy over a default of the same name.
export async function daemonList(req: Request, env: Env, _ctx: unknown, d: DaemonContext): Promise<Response> {
  const name = new URL(req.url).searchParams.get('name')?.trim()
  const columns = `s.id, s.team_id, s.name, s.description, s.author_id, s.agent_id, a.name AS agent_name,
    s.is_default, s.auto_install, s.version, s.created_at, s.updated_at`
  if (name) {
    const skill = await env.DB
      .prepare(`SELECT ${columns}, s.content, s.files FROM skills s LEFT JOIN agents a ON a.id = s.agent_id
        WHERE s.name = ? AND (s.team_id = ? OR s.is_default = 1)
        ORDER BY s.is_default ASC LIMIT 1`)
      .bind(name, d.teamId)
      .first()
    return skill ? json(withFiles(skill)) : err('not_found', 404)
  }
  const rows = await env.DB
    .prepare(`SELECT ${columns} FROM skills s LEFT JOIN agents a ON a.id = s.agent_id
      WHERE s.team_id = ? OR s.is_default = 1
      ORDER BY s.is_default ASC, s.name ASC`)
    .bind(d.teamId)
    .all()
  return json({ skills: rows.results })
}
