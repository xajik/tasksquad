import { ulid } from 'ulidx'
import { json, err } from '../auth.js'
import type { Env, AuthContext, DaemonContext } from '../types.js'
import { sessionTaskId } from './helpers.js'
import { bumpInboxVersion } from '../inbox_version.js'
import { TaskStatus, MessageType } from '../statuses.js'

async function requireMember(db: D1Database, teamId: string, userId: string): Promise<boolean> {
  const row = await db
    .prepare('SELECT role FROM team_members WHERE team_id = ? AND user_id = ?')
    .bind(teamId, userId)
    .first<{ role: string }>()
  return !!row
}

// ─── Notes ───────────────────────────────────────────────────────────────────

export async function list(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const teamId = url.pathname.split('/')[2] // /teams/:teamId/notes

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const archived = url.searchParams.get('archived') === 'true'
  const limit = Math.min(parseInt(url.searchParams.get('limit') || '20'), 100)
  const offset = Math.max(parseInt(url.searchParams.get('offset') || '0'), 0)
  const archivedBit = archived ? 1 : 0

  const countRow = await env.DB
    .prepare('SELECT COUNT(*) as total FROM notes n WHERE n.team_id = ? AND (? = 1 AND n.archived_at IS NOT NULL OR ? = 0 AND n.archived_at IS NULL)')
    .bind(teamId, archivedBit, archivedBit)
    .first<{ total: number }>()
  const total = countRow?.total ?? 0

  const notes = await env.DB
    .prepare(`
      SELECT n.id, n.team_id, n.author_id, n.agent_id, a.name AS agent_name, n.title, n.content, n.created_at, n.updated_at, n.archived_at,
             json_group_array(t.name) FILTER (WHERE t.name IS NOT NULL) as tags
      FROM notes n
      LEFT JOIN agents a ON a.id = n.agent_id
      LEFT JOIN note_tags nt ON n.id = nt.note_id
      LEFT JOIN tags t ON nt.tag_id = t.id
      WHERE n.team_id = ? AND (? = 1 AND n.archived_at IS NOT NULL OR ? = 0 AND n.archived_at IS NULL)
      GROUP BY n.id
      ORDER BY n.updated_at DESC
      LIMIT ? OFFSET ?
    `)
    .bind(teamId, archivedBit, archivedBit, limit, offset)
    .all()

  const results = notes.results.map((n: any) => ({
    ...n,
    tags: JSON.parse(n.tags || '[]'),
  }))

  return json({ notes: results, total, has_more: offset + results.length < total })
}

export async function create(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const teamId = url.pathname.split('/')[2]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const body = await req.json<{ title: string; content: string; tags?: string[] }>()
  const { title, content, tags } = body
  if (!title) return err('missing_fields', 400)

  const id = ulid()
  const now = Date.now()

  await env.DB.batch([
    env.DB.prepare('INSERT INTO notes (id, team_id, author_id, title, content, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?)')
      .bind(id, teamId, auth.userId, title, content, now, now)
  ])

  await linkTags(env.DB, teamId, id, tags, now)

  return json({ id, title, content, created_at: now, updated_at: now, tags: tags || [] }, 201)
}

async function linkTags(db: D1Database, teamId: string, noteId: string, tags: string[] | undefined, now: number) {
  for (const tagName of tags ?? []) {
    // Upsert tag
    let tagId = ulid()
    try {
      await db.prepare('INSERT INTO tags (id, team_id, name, created_at) VALUES (?, ?, ?, ?)')
        .bind(tagId, teamId, tagName, now)
        .run()
    } catch (e) {
      // Tag exists, fetch ID
      const existing = await db.prepare('SELECT id FROM tags WHERE team_id = ? AND name = ?').bind(teamId, tagName).first<{ id: string }>()
      if (existing) tagId = existing.id
    }
    // Link
    await db.prepare('INSERT INTO note_tags (note_id, tag_id) VALUES (?, ?)').bind(noteId, tagId).run()
  }
}

export async function get(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const noteId = parts[4]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const note = await env.DB
    .prepare(`
      SELECT n.*, a.name AS agent_name, json_group_array(t.name) FILTER (WHERE t.name IS NOT NULL) as tags
      FROM notes n
      LEFT JOIN agents a ON a.id = n.agent_id
      LEFT JOIN note_tags nt ON n.id = nt.note_id
      LEFT JOIN tags t ON nt.tag_id = t.id
      WHERE n.id = ? AND n.team_id = ?
      GROUP BY n.id
    `)
    .bind(noteId, teamId)
    .first<any>()

  if (!note) return err('not_found', 404)

  note.tags = JSON.parse(note.tags || '[]')
  return json(note)
}

export async function update(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const noteId = parts[4]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const body = await req.json<{ title?: string; content?: string; tags?: string[] }>()
  const now = Date.now()

  const existing = await env.DB.prepare('SELECT id FROM notes WHERE id = ? AND team_id = ?').bind(noteId, teamId).first()
  if (!existing) return err('not_found', 404)

  if (body.title !== undefined || body.content !== undefined || body.tags !== undefined) {
    await env.DB.prepare('UPDATE notes SET title = coalesce(?, title), content = coalesce(?, content), updated_at = ? WHERE id = ?')
      .bind(body.title ?? null, body.content ?? null, now, noteId)
      .run()
  }

  if (body.tags) {
    // Replace tags: delete existing links, insert new
    await env.DB.prepare('DELETE FROM note_tags WHERE note_id = ?').bind(noteId).run()
    
    for (const tagName of body.tags) {
      let tagId = ulid()
      try {
        await env.DB.prepare('INSERT INTO tags (id, team_id, name, created_at) VALUES (?, ?, ?, ?)')
          .bind(tagId, teamId, tagName, now)
          .run()
      } catch {
        const row = await env.DB.prepare('SELECT id FROM tags WHERE team_id = ? AND name = ?').bind(teamId, tagName).first<{ id: string }>()
        if (row) tagId = row.id
      }
      await env.DB.prepare('INSERT INTO note_tags (note_id, tag_id) VALUES (?, ?)').bind(noteId, tagId).run()
    }
  }

  return json({ ok: true })
}

export async function remove(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const noteId = parts[4]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  await env.DB.prepare('DELETE FROM notes WHERE id = ? AND team_id = ?').bind(noteId, teamId).run()
  return new Response(null, { status: 204 })
}

export async function archive(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const noteId = parts[4]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const result = await env.DB
    .prepare('UPDATE notes SET archived_at = ? WHERE id = ? AND team_id = ? AND archived_at IS NULL')
    .bind(Date.now(), noteId, teamId)
    .run()

  if (!result.meta?.changes) return err('not_found', 404)
  return json({ ok: true })
}

export async function unarchive(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const noteId = parts[4]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const result = await env.DB
    .prepare('UPDATE notes SET archived_at = NULL WHERE id = ? AND team_id = ? AND archived_at IS NOT NULL')
    .bind(noteId, teamId)
    .run()

  if (!result.meta?.changes) return err('not_found', 404)
  return json({ ok: true })
}

// ─── Comments ─────────────────────────────────────────────────────────────────

// Comment routes take the note id from the URL; membership of the URL's team only
// counts if the note actually belongs to that team.
async function noteInTeam(db: D1Database, noteId: string, teamId: string): Promise<boolean> {
  return !!(await db.prepare('SELECT 1 FROM notes WHERE id = ? AND team_id = ?').bind(noteId, teamId).first())
}

export async function listComments(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const noteId = parts[4]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)
  if (!(await noteInTeam(env.DB, noteId, teamId))) return err('not_found', 404)

  const comments = await env.DB
    .prepare('SELECT * FROM note_comments WHERE note_id = ? ORDER BY created_at ASC')
    .bind(noteId)
    .all()

  return json({ comments: comments.results })
}

export async function createComment(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const noteId = parts[4]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)
  if (!(await noteInTeam(env.DB, noteId, teamId))) return err('not_found', 404)

  const body = await req.json<{ content: string }>()
  if (!body.content) return err('content_required', 400)

  const id = ulid()
  const now = Date.now()

  await env.DB.prepare('INSERT INTO note_comments (id, note_id, author_id, content, created_at) VALUES (?, ?, ?, ?, ?)')
    .bind(id, noteId, auth.userId, body.content, now)
    .run()

  return json({ id, content: body.content, author_id: auth.userId, created_at: now }, 201)
}

export async function deleteComment(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const noteId = parts[4]
  const commentId = parts[6] // /teams/:teamId/notes/:noteId/comments/:commentId

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)
  if (!(await noteInTeam(env.DB, noteId, teamId))) return err('not_found', 404)

  const comment = await env.DB.prepare('SELECT author_id FROM note_comments WHERE id = ? AND note_id = ?').bind(commentId, noteId).first<{ author_id: string }>()
  if (!comment) return err('not_found', 404)
  if (comment.author_id !== auth.userId) return err('forbidden', 403)

  await env.DB.prepare('DELETE FROM note_comments WHERE id = ?').bind(commentId).run()
  return new Response(null, { status: 204 })
}

// ─── Tasks linked to a note ───────────────────────────────────────────────────

export async function listLinkedTasks(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const noteId = parts[4]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const tasks = await env.DB
    .prepare(`
      SELECT DISTINCT t.id, t.subject, t.status, t.created_at, t.agent_id, a.name as agent_name
      FROM tasks t
      JOIN messages m ON m.task_id = t.id
      LEFT JOIN agents a ON a.id = t.agent_id
      WHERE t.team_id = ?
        AND m.type IN (?, ?)
        AND m.role = 'system'
        AND json_extract(m.json_payload, '$.note_id') = ?
      ORDER BY t.created_at DESC
    `)
    .bind(teamId, noteId, MessageType.NoteToInbox, MessageType.NoteCritique)
    .all()

  return json({ tasks: tasks.results })
}

// ─── Critique with Agent ──────────────────────────────────────────────────────

export async function critique(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const noteId = parts[4]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const note = await env.DB.prepare('SELECT * FROM notes WHERE id = ? AND team_id = ?').bind(noteId, teamId).first<{ title: string; content: string }>()
  if (!note) return err('not_found', 404)

  const body = await req.json<{ agent_id: string; context?: string; include_comments?: boolean }>()
  const { agent_id, context, include_comments } = body
  if (!agent_id) return err('agent_required', 400)

  const agentRow = await env.DB.prepare('SELECT id, name FROM agents WHERE id = ? AND team_id = ?').bind(agent_id, teamId).first<{ id: string; name: string }>()
  if (!agentRow) return err('agent_not_found', 404)

  // Build prompt: Context → Note → Comments (per spec)
  const sections: string[] = [`# ${note.title}`]

  if (context?.trim()) {
    sections.push(`\n## Context\n${context.trim()}`)
  }

  sections.push(`\n## Content\n${note.content}`)

  if (include_comments) {
    const comments = await env.DB
      .prepare(`
        SELECT nc.content, nc.agent_name,
               COALESCE(u.email, nc.agent_name, 'Unknown') as author_label
        FROM note_comments nc
        LEFT JOIN users u ON u.id = nc.author_id
        WHERE nc.note_id = ?
        ORDER BY nc.created_at ASC
      `)
      .bind(noteId)
      .all<{ content: string; author_label: string }>()

    if (comments.results.length > 0) {
      const commentLines = comments.results.map(c => `${c.author_label}:\n"${c.content}"`).join('\n\n')
      sections.push(`\n## Comments\n${commentLines}`)
    }
  }

  const agentBody = sections.join('\n')
  const taskId = ulid()
  const now = Date.now()
  const payload = JSON.stringify({ note_id: noteId, note_title: note.title, agent_id, agent_name: agentRow.name })

  await env.DB.batch([
    env.DB.prepare('INSERT INTO tasks (id, team_id, agent_id, sender_id, subject, status, created_at, auto_close, close_steps) VALUES (?, ?, ?, ?, ?, ?, ?, 1, ?)')
      .bind(taskId, teamId, agent_id, auth.userId, `Critique: ${note.title}`, TaskStatus.Pending, now, JSON.stringify(['/tsq-cleanup'])),
    // System message — tracks this as a critique task and stores note reference
    env.DB.prepare('INSERT INTO messages (id, task_id, sender_id, role, type, body, json_payload, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
      .bind(ulid(), taskId, auth.userId, 'system', MessageType.NoteCritique, `Critique requested for "${note.title}"`, payload, now),
    // User message — the formatted prompt delivered to the agent
    env.DB.prepare('INSERT INTO messages (id, task_id, sender_id, role, type, body, json_payload, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
      .bind(ulid(), taskId, auth.userId, 'user', MessageType.NoteCritique, agentBody, payload, now),
  ])

  await bumpInboxVersion(env, agent_id)

  return json({ task_id: taskId })
}

// ─── Convert to Inbox ─────────────────────────────────────────────────────────

export async function convertToInbox(req: Request, env: Env, _ctx: unknown, auth: AuthContext): Promise<Response> {
  const url = new URL(req.url)
  const parts = url.pathname.split('/')
  const teamId = parts[2]
  const noteId = parts[4]

  if (!(await requireMember(env.DB, teamId, auth.userId))) return err('not_found', 404)

  const note = await env.DB.prepare('SELECT * FROM notes WHERE id = ? AND team_id = ?').bind(noteId, teamId).first<{ title: string; content: string }>()
  if (!note) return err('not_found', 404)

  const body = await req.json<{ agent_id: string; include_comments?: boolean; instructions?: string; auto_close?: boolean }>()
  const { agent_id, include_comments, instructions, auto_close } = body
  if (!agent_id) return err('agent_required', 400)

  // Verify agent belongs to this team
  const agentRow = await env.DB.prepare('SELECT id FROM agents WHERE id = ? AND team_id = ?').bind(agent_id, teamId).first()
  if (!agentRow) return err('agent_not_found', 404)

  let noteContent = note.content
  if (include_comments) {
    const comments = await env.DB.prepare('SELECT content FROM note_comments WHERE note_id = ? ORDER BY created_at ASC').bind(noteId).all<{ content: string }>()
    if (comments.results.length > 0) {
      noteContent += '\n\n---\n**Comments:**\n' + comments.results.map(c => `- ${c.content}`).join('\n')
    }
  }

  // Format the body the agent will receive as its prompt
  const agentBody = [
    `# Note: ${note.title}`,
    '',
    noteContent,
    ...(instructions?.trim() ? ['', '---', `**Instructions:** ${instructions.trim()}`] : []),
  ].join('\n')

  const taskId = ulid()
  const now = Date.now()
  const payload = JSON.stringify({ note_id: noteId, note_title: note.title, instructions: instructions || '' })

  const autoCloseVal = auto_close ? 1 : 0

  await env.DB.batch([
    // Task
    env.DB.prepare('INSERT INTO tasks (id, team_id, agent_id, sender_id, subject, status, created_at, auto_close, close_steps) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)')
      .bind(taskId, teamId, agent_id, auth.userId, `Note: ${note.title}`, TaskStatus.Pending, now, autoCloseVal, JSON.stringify(['/tsq-cleanup'])),
    // System message — portal displays this as a pill showing the conversion event
    env.DB.prepare('INSERT INTO messages (id, task_id, sender_id, role, type, body, json_payload, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
      .bind(ulid(), taskId, auth.userId, 'system', MessageType.NoteToInbox, `Note "${note.title}" sent to inbox`, payload, now),
    // User message — this is what the daemon delivers to the agent
    env.DB.prepare('INSERT INTO messages (id, task_id, sender_id, role, type, body, json_payload, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)')
      .bind(ulid(), taskId, auth.userId, 'user', MessageType.NoteToInbox, agentBody, payload, now),
  ])

  await bumpInboxVersion(env, agent_id)

  return json({ task_id: taskId })
}

// ─── Daemon (agent session) routes ───────────────────────────────────────────
// Reached through the daemon's /agent/notes proxy, which authenticates the
// calling session and sends X-TSQ-Agent for it. Team and agent come from the
// DaemonContext, never from the body; the note's author_id is the user whose
// daemon made the call, agent_id the agent that wrote it.

const MAX_AGENT_NOTE_BYTES = 200_000
const MAX_AGENT_NOTE_TAGS = 20

export async function daemonCreate(req: Request, env: Env, _ctx: unknown, d: DaemonContext): Promise<Response> {
  const body = await req.json<{ title?: unknown; content?: unknown; tags?: unknown }>().catch(() => null)
  const title = typeof body?.title === 'string' ? body.title.trim() : ''
  const content = typeof body?.content === 'string' ? body.content : ''
  if (!title) return err('missing_fields', 400)
  if (title.length > 300 || new TextEncoder().encode(content).length > MAX_AGENT_NOTE_BYTES) return err('too_large', 413)
  const rawTags = body?.tags ?? []
  if (!Array.isArray(rawTags) || rawTags.length > MAX_AGENT_NOTE_TAGS ||
      rawTags.some(t => typeof t !== 'string' || !t.trim() || t.length > 50)) return err('invalid_tags', 400)
  const tags = [...new Set((rawTags as string[]).map(t => t.trim()))]

  const id = ulid()
  const now = Date.now()
  const taskId = await sessionTaskId(req, env.DB, d.teamId, d.agentId)
  await env.DB
    .prepare('INSERT INTO notes (id, team_id, author_id, agent_id, task_id, title, content, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)')
    .bind(id, d.teamId, d.userId, d.agentId, taskId, title, content, now, now)
    .run()
  await linkTags(env.DB, d.teamId, id, tags, now)

  return json({ id, title, content, tags, agent_id: d.agentId, task_id: taskId, created_at: now, updated_at: now }, 201)
}

export async function daemonList(req: Request, env: Env, _ctx: unknown, d: DaemonContext): Promise<Response> {
  const url = new URL(req.url)
  const limit = Math.min(Math.max(parseInt(url.searchParams.get('limit') || '20') || 20, 1), 100)
  const q = url.searchParams.get('q')?.trim()
  const like = q ? `%${q}%` : null
  const rows = await env.DB
    .prepare(`
      SELECT n.id, n.title, substr(n.content, 1, 280) AS excerpt, n.author_id, n.agent_id, a.name AS agent_name,
             n.created_at, n.updated_at
      FROM notes n
      LEFT JOIN agents a ON a.id = n.agent_id
      WHERE n.team_id = ? AND n.archived_at IS NULL
        AND (? IS NULL OR n.title LIKE ? OR n.content LIKE ?)
      ORDER BY n.updated_at DESC
      LIMIT ?
    `)
    .bind(d.teamId, like, like, like, limit)
    .all()
  return json({ notes: rows.results })
}

export async function daemonGet(req: Request, env: Env, _ctx: unknown, d: DaemonContext): Promise<Response> {
  const noteId = new URL(req.url).pathname.split('/')[3] // /daemon/notes/:noteId
  const note = await env.DB
    .prepare(`
      SELECT n.id, n.title, n.content, n.author_id, n.agent_id, a.name AS agent_name, n.task_id,
             n.created_at, n.updated_at, n.archived_at,
             json_group_array(t.name) FILTER (WHERE t.name IS NOT NULL) as tags
      FROM notes n
      LEFT JOIN agents a ON a.id = n.agent_id
      LEFT JOIN note_tags nt ON n.id = nt.note_id
      LEFT JOIN tags t ON nt.tag_id = t.id
      WHERE n.id = ? AND n.team_id = ?
      GROUP BY n.id
    `)
    .bind(noteId, d.teamId)
    .first<any>()
  if (!note) return err('not_found', 404)
  note.tags = JSON.parse(note.tags || '[]')
  return json(note)
}
