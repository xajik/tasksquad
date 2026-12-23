import { getToken } from './firebase'
import { trackEvent } from './analytics'
import { MessageType } from './messageTypes'
import type { SkillFile } from './skillFiles'

const BASE = import.meta.env.VITE_API_BASE_URL

function del(path: string) {
  return request<{ ok: boolean }>(path, { method: 'DELETE' })
}

export async function request<T>(path: string, init: RequestInit = {}, rawText = false): Promise<T> {
  const token = await getToken()
  const res = await fetch(BASE + path, {
    ...init,
    headers: {
      'Content-Type': 'application/json',
      'Authorization': token ? `Bearer ${token}` : '',
      ...init.headers,
    },
  })
  if (!res.ok) {
    const err = await res.json()
    trackEvent('api_error', { path, status: res.status, error: err.error || err.message || 'Unknown' })
    throw err
  }
  return rawText ? res.text() as Promise<T> : res.json() as Promise<T>
}

// Binary fetch (e.g. an image attachment) — a bare `<img src>` can't carry
// an Authorization header, so callers fetch the blob and render it via
// URL.createObjectURL instead.
async function requestBlob(path: string): Promise<Blob> {
  const token = await getToken()
  const res = await fetch(BASE + path, {
    headers: { 'Authorization': token ? `Bearer ${token}` : '' },
  })
  if (!res.ok) {
    trackEvent('api_error', { path, status: res.status, error: 'Unknown' })
    throw new Error(`Failed to fetch ${path}: ${res.status}`)
  }
  return res.blob()
}

// Multipart POST — used when a compose/reply submission includes attached
// image files. No 'Content-Type' header is set explicitly so the browser
// fills in the multipart boundary itself.
async function requestFormData<T>(path: string, form: FormData): Promise<T> {
  const token = await getToken()
  const res = await fetch(BASE + path, {
    method: 'POST',
    headers: { 'Authorization': token ? `Bearer ${token}` : '' },
    body: form,
  })
  if (!res.ok) {
    const err = await res.json()
    trackEvent('api_error', { path, status: res.status, error: err.error || err.message || 'Unknown' })
    throw err
  }
  return res.json() as Promise<T>
}

export interface NameCount { name: string; count: number }
export interface AgentStats {
  agent_id: string; name: string
  tasks: number; started: number; done: number; failed: number; cancelled: number; in_progress: number
  success_rate: number | null; median_completion_ms: number | null
  grades_up: number; grades_down: number
  sessions_reported: number; active_ms: number; turns: number
  input_tokens: number; output_tokens: number; tool_calls: number; tool_errors: number
}
export interface TeamStats {
  range: { from: number; to: number }
  totals: {
    created: number; started: number; done: number; failed: number; cancelled: number; in_progress: number; scheduled: number
    grades_up: number; grades_down: number; success_rate: number | null; median_completion_ms: number | null
  }
  daily: { date: string; created: number; done: number; failed: number }[]
  usage: {
    sessions_reported: number; active_ms: number; turns: number; input_tokens: number; output_tokens: number
    cache_read_tokens: number; cache_write_tokens: number; tool_calls: number; tool_errors: number
    models: { name: string; sessions: number }[]
  }
  tools: NameCount[]
  skills: NameCount[]
  agents: AgentStats[]
}

export interface KillSwitchState {
  account: boolean
  project: boolean
  agents: { id: string; name: string; enabled: boolean }[]
  can_manage: boolean
}
export interface AccessStatus {
  daemons_revoked_at: number | null
  agents: { id: string; name: string; revoked_at: number | null }[]
  can_manage: boolean
}
export type RevokeScope = { scope: 'daemons' | 'project' } | { scope: 'agent'; agent_id: string }
export type KillSwitchChange =
  | { scope: 'account' | 'project'; enabled: boolean }
  | { scope: 'agent'; agent_id: string; enabled: boolean }

export const api = {
  me: () => request<UserProfile>('/me'),
  /** Whether a daemon needs a newer sign-in than this one, because access was revoked. */
  daemonLogin: () => request<{ sign_in_again: boolean }>('/me/daemon-login'),
  stats: {
    team: (teamId: string, params: { from: number; to: number; agentId?: string }) => {
      const query = new URLSearchParams({ from: String(params.from), to: String(params.to), tz: String(new Date().getTimezoneOffset()) })
      if (params.agentId) query.set('agent_id', params.agentId)
      return request<TeamStats>(`/teams/${teamId}/stats?${query}`)
    },
  },
  teams: {
    list: () => request<{ teams: Team[] }>('/teams'),
    create: (name: string) =>
      request<{ id: string; name: string }>('/teams', {
        method: 'POST',
        body: JSON.stringify({ name }),
      }),
    updateSettings: (teamId: string, body: { learn_from_session?: boolean; memory_enabled?: boolean }) =>
      request<{ ok: boolean }>(`/teams/${teamId}`, {
        method: 'PATCH',
        body: JSON.stringify(body),
      }),
    delete: (teamId: string) =>
      request<{ ok: boolean }>(`/teams/${teamId}`, { method: 'DELETE' }),
  },
  revokeAccess: {
    get: (teamId: string) => request<AccessStatus>(`/teams/${teamId}/revoke-access`),
    revoke: (teamId: string, scope: RevokeScope) =>
      request<AccessStatus>(`/teams/${teamId}/revoke-access`, { method: 'POST', body: JSON.stringify(scope) }),
  },
  killSwitch: {
    get: (teamId: string) => request<KillSwitchState>(`/teams/${teamId}/kill-switch`),
    set: (teamId: string, change: KillSwitchChange) =>
      request<KillSwitchState>(`/teams/${teamId}/kill-switch`, { method: 'PUT', body: JSON.stringify(change) }),
  },
  members: {
    list: (teamId: string) =>
      request<{ members: Member[] }>(`/teams/${teamId}/members`),
    add: (teamId: string, email: string, role: 'member' | 'maintainer' = 'member') =>
      request<{ ok: boolean }>(`/teams/${teamId}/members`, {
        method: 'POST',
        body: JSON.stringify({ email, role }),
      }),
    updateRole: (teamId: string, userId: string, role: 'member' | 'maintainer') =>
      request<{ ok: boolean }>(`/teams/${teamId}/members/${userId}`, {
        method: 'PATCH',
        body: JSON.stringify({ role }),
      }),
    remove: (teamId: string, userId: string) =>
      del(`/teams/${teamId}/members/${userId}`),
  },
  agents: {
    list: (teamId: string) =>
      request<{ agents: Agent[] }>(`/teams/${teamId}/agents`),
    create: (teamId: string, body: { name: string; role?: string }) =>
      request<Agent>(`/teams/${teamId}/agents`, { method: 'POST', body: JSON.stringify(body) }),
    update: (teamId: string, agentId: string, changes: { role?: string; max_parallel_tasks?: number }) =>
      request<{ ok: boolean }>(`/teams/${teamId}/agents/${agentId}`, {
        method: 'PATCH',
        body: JSON.stringify(changes),
      }),
    createToken: (teamId: string, agentId: string, label: string) =>
      request<{ id: string; token: string; label: string }>(`/teams/${teamId}/tokens`, {
        method: 'POST',
        body: JSON.stringify({ label, agent_id: agentId }),
      }),
    reset: (teamId: string, agentId: string) =>
      request<{ ok: boolean }>(`/teams/${teamId}/agents/${agentId}/reset`, { method: 'POST' }),
    pause: (teamId: string, agentId: string, paused: boolean) =>
      request<{ ok: boolean; paused: boolean }>(`/teams/${teamId}/agents/${agentId}/pause`, {
        method: 'POST',
        body: JSON.stringify({ paused }),
      }),
    delete: (teamId: string, agentId: string) =>
      request<{ ok: boolean }>(`/teams/${teamId}/agents/${agentId}`, { method: 'DELETE' }),
  },
  tasks: {
    list: (teamId: string) => request<{ tasks: Task[] }>(`/tasks?team_id=${teamId}`),
    get: (id: string) => request<Task>(`/tasks/${id}`),
    create: (body: { agent_id: string; subject: string; team_id: string; body?: string; scheduled_at?: number; auto_close?: boolean; save_tokens?: { enabled: boolean; level: 'lite' | 'full' | 'ultra' }; close_steps?: string[] }, images?: File[]) => {
      if (images && images.length > 0) {
        const form = new FormData()
        form.set('agent_id', body.agent_id)
        form.set('subject', body.subject)
        form.set('team_id', body.team_id)
        if (body.body) form.set('body', body.body)
        if (body.scheduled_at) form.set('scheduled_at', String(body.scheduled_at))
        if (body.auto_close !== undefined) form.set('auto_close', String(body.auto_close))
        if (body.save_tokens) form.set('save_tokens', JSON.stringify(body.save_tokens))
        if (body.close_steps) form.set('close_steps', JSON.stringify(body.close_steps))
        for (const img of images) form.append('images', img)
        return requestFormData<{ id: string; status: string; attachments: MessageAttachment[] }>('/tasks', form)
      }
      return request<{ id: string; status: string }>('/tasks', { method: 'POST', body: JSON.stringify(body) })
    },
    update: (taskId: string, body: { status: string }) =>
      request<{ ok: boolean }>(`/tasks/${taskId}`, { method: 'PUT', body: JSON.stringify(body) }),
    updateSettings: (taskId: string, settings: TaskSettings) =>
      request<{ ok: boolean }>(`/tasks/${taskId}/settings`, { method: 'PATCH', body: JSON.stringify(settings) }),
    grade: (taskId: string, grade: number | null) =>
      request<{ ok: boolean }>(`/tasks/${taskId}/grade`, { method: 'PATCH', body: JSON.stringify({ grade }) }),
    close: (taskId: string) =>
      request<{ ok: boolean }>(`/tasks/${taskId}/close`, { method: 'POST' }),
    delete: (taskId: string) =>
      request<{ ok: boolean }>(`/tasks/${taskId}`, { method: 'DELETE' }),
    logs: (taskId: string) => request<{ logs: TaskLog[] }>(`/tasks/${taskId}/logs`),
    forward: (taskId: string, agentId: string, instructions?: string) =>
      request<{ task_id: string }>(`/tasks/${taskId}/forward`, {
        method: 'POST',
        body: JSON.stringify({ agent_id: agentId, instructions }),
      }),
  },
  conveyors: {
    list: (teamId: string) => request<{ conveyors: Conveyor[] }>(`/teams/${teamId}/conveyors`),
    create: (teamId: string, body: {
      agent_id: string;
      subject: string;
      body: string;
      frequency: string;
      hour: number;
      minute?: number;
      day_of_week?: number;
      day_of_month?: number;
      repeat_count?: number;
      end_date?: number;
      timezone?: string;
      auto_close?: boolean;
    }) =>
      request<{ id: string; next_run_at: number }>(`/teams/${teamId}/conveyors`, {
        method: 'POST',
        body: JSON.stringify(body),
      }),
    update: (teamId: string, conveyorId: string, body: {
      agent_id?: string;
      subject?: string;
      body?: string;
      frequency?: string;
      hour?: number;
      minute?: number;
      day_of_week?: number | null;
      day_of_month?: number | null;
      repeat_count?: number | null;
      end_date?: number | null;
      timezone?: string;
      auto_close?: boolean;
    }) =>
      request<{ id: string; next_run_at: number }>(`/teams/${teamId}/conveyors/${conveyorId}`, {
        method: 'PUT',
        body: JSON.stringify(body),
      }),
    delete: (teamId: string, conveyorId: string) =>
      del(`/teams/${teamId}/conveyors/${conveyorId}`),
    pause: (teamId: string, conveyorId: string, paused: boolean) =>
      request<{ id: string; next_run_at: number; paused: boolean }>(
        `/teams/${teamId}/conveyors/${conveyorId}`,
        { method: 'PUT', body: JSON.stringify({ paused }) }
      ),
    tasks: (teamId: string, conveyorId: string) =>
      request<{ tasks: Task[] }>(`/teams/${teamId}/conveyors/${conveyorId}/tasks`),
  },
  messages: {
    list: (taskId: string) => request<{ messages: Message[] }>(`/tasks/${taskId}/messages`),
    transcript: (taskId: string, msgId: string) =>
      request<string>(`/tasks/${taskId}/messages/${msgId}/transcript`, {}, true),
    attachment: (taskId: string, msgId: string, attachmentId: string) =>
      requestBlob(`/tasks/${taskId}/messages/${msgId}/attachments/${attachmentId}`),
    create: (taskId: string, body: string, scheduledAt?: number, images?: File[]) => {
      if (images && images.length > 0) {
        const form = new FormData()
        form.set('body', body)
        if (scheduledAt) form.set('scheduled_at', String(scheduledAt))
        for (const img of images) form.append('images', img)
        return requestFormData<Message>(`/tasks/${taskId}/messages`, form)
      }
      return request<Message>(`/tasks/${taskId}/messages`, {
        method: 'POST',
        body: JSON.stringify({ body, scheduled_at: scheduledAt }),
      })
    },
    update: (taskId: string, msgId: string, body?: string, scheduledAt?: number) =>
      request<Message>(`/tasks/${taskId}/messages/${msgId}`, {
        method: 'PUT',
        body: JSON.stringify({ body, scheduled_at: scheduledAt }),
      }),
    delete: (taskId: string, msgId: string) =>
      request<void>(`/tasks/${taskId}/messages/${msgId}`, {
        method: 'DELETE',
      }),
    grade: (taskId: string, msgId: string, grade: number | null) =>
      request<{ ok: boolean }>(`/tasks/${taskId}/messages/${msgId}/grade`, { method: 'PATCH', body: JSON.stringify({ grade }) }),
  },
  notes: {
    list: (teamId: string, params?: { archived?: boolean; limit?: number; offset?: number }) => {
      const qs = new URLSearchParams()
      if (params?.archived) qs.set('archived', 'true')
      if (params?.limit != null) qs.set('limit', String(params.limit))
      if (params?.offset != null) qs.set('offset', String(params.offset))
      const q = qs.toString()
      return request<{ notes: Note[]; total: number; has_more: boolean }>(`/teams/${teamId}/notes${q ? '?' + q : ''}`)
    },
    create: (teamId: string, body: { title: string; content: string; tags?: string[] }) =>
      request<Note>(`/teams/${teamId}/notes`, { method: 'POST', body: JSON.stringify(body) }),
    get: (teamId: string, noteId: string) => request<Note>(`/teams/${teamId}/notes/${noteId}`),
    update: (teamId: string, noteId: string, body: { title?: string; content?: string; tags?: string[] }) =>
      request<{ ok: boolean }>(`/teams/${teamId}/notes/${noteId}`, { method: 'PUT', body: JSON.stringify(body) }),
    delete: (teamId: string, noteId: string) =>
      del(`/teams/${teamId}/notes/${noteId}`),
    archive: (teamId: string, noteId: string) =>
      request<{ ok: boolean }>(`/teams/${teamId}/notes/${noteId}/archive`, { method: 'POST' }),
    unarchive: (teamId: string, noteId: string) =>
      request<{ ok: boolean }>(`/teams/${teamId}/notes/${noteId}/archive`, { method: 'DELETE' }),
    listComments: (teamId: string, noteId: string) =>
      request<{ comments: NoteComment[] }>(`/teams/${teamId}/notes/${noteId}/comments`),
    createComment: (teamId: string, noteId: string, content: string) =>
      request<NoteComment>(`/teams/${teamId}/notes/${noteId}/comments`, {
        method: 'POST',
        body: JSON.stringify({ content }),
      }),
    deleteComment: (teamId: string, noteId: string, commentId: string) =>
      request<void>(`/teams/${teamId}/notes/${noteId}/comments/${commentId}`, { method: 'DELETE' }),
    convertToInbox: (teamId: string, noteId: string, body: { agent_id: string; include_comments?: boolean; instructions?: string; auto_close?: boolean }) =>
      request<{ task_id: string }>(`/teams/${teamId}/notes/${noteId}/convert`, {
        method: 'POST',
        body: JSON.stringify(body),
      }),
    critique: (teamId: string, noteId: string, body: { agent_id: string; context?: string; include_comments?: boolean }) =>
      request<{ task_id: string }>(`/teams/${teamId}/notes/${noteId}/critique`, {
        method: 'POST',
        body: JSON.stringify(body),
      }),
    listLinkedTasks: (teamId: string, noteId: string) =>
      request<{ tasks: LinkedTask[] }>(`/teams/${teamId}/notes/${noteId}/tasks`),
  },
  skills: {
    list: (teamId: string) => request<{ skills: Skill[] }>(`/teams/${teamId}/skills`),
    get: (teamId: string, skillId: string) => request<Skill>(`/teams/${teamId}/skills/${skillId}`),
    create: (teamId: string, body: { name: string; description: string; content: string; auto_install?: boolean; files?: SkillFile[] }) =>
      request<{ id: string; name: string; etag: string }>(`/teams/${teamId}/skills`, { method: 'POST', body: JSON.stringify(body) }),
    update: (teamId: string, skillId: string, body: { name?: string; description?: string; content?: string; auto_install?: boolean; files?: SkillFile[] }) =>
      request<{ ok: boolean }>(`/teams/${teamId}/skills/${skillId}`, { method: 'PUT', body: JSON.stringify(body) }),
    delete: (teamId: string, skillId: string) => del(`/teams/${teamId}/skills/${skillId}`),
  },
  subAgents: {
    list: (teamId: string) => request<{ sub_agents: SubAgent[] }>(`/teams/${teamId}/sub-agents`),
    get: (teamId: string, id: string) => request<SubAgent>(`/teams/${teamId}/sub-agents/${id}`),
    create: (teamId: string, body: { name: string; description: string; content: string; auto_install?: boolean }) =>
      request<{ id: string; name: string; etag: string }>(`/teams/${teamId}/sub-agents`, { method: 'POST', body: JSON.stringify(body) }),
    update: (teamId: string, id: string, body: { name?: string; description?: string; content?: string; auto_install?: boolean }) =>
      request<{ ok: boolean }>(`/teams/${teamId}/sub-agents/${id}`, { method: 'PUT', body: JSON.stringify(body) }),
    delete: (teamId: string, id: string) => del(`/teams/${teamId}/sub-agents/${id}`),
  },
  commands: {
    list: (teamId: string) => request<{ commands: Command[] }>(`/teams/${teamId}/commands`),
    get: (teamId: string, id: string) => request<Command>(`/teams/${teamId}/commands/${id}`),
    create: (teamId: string, body: { name: string; description: string; content: string; auto_install?: boolean }) =>
      request<{ id: string; name: string; etag: string }>(`/teams/${teamId}/commands`, { method: 'POST', body: JSON.stringify(body) }),
    update: (teamId: string, id: string, body: { name?: string; description?: string; content?: string; auto_install?: boolean }) =>
      request<{ ok: boolean }>(`/teams/${teamId}/commands/${id}`, { method: 'PUT', body: JSON.stringify(body) }),
    delete: (teamId: string, id: string) => del(`/teams/${teamId}/commands/${id}`),
  },
  memory: {
    list: (teamId: string, category?: MemoryCategory) => {
      const qs = category ? `?category=${category}` : ''
      return request<{ memory: Memory[] }>(`/teams/${teamId}/memory${qs}`)
    },
    get: (teamId: string, memoryId: string) => request<Memory>(`/teams/${teamId}/memory/${memoryId}`),
    delete: (teamId: string, memoryId: string) => del(`/teams/${teamId}/memory/${memoryId}`),
    rollups: (teamId: string, period: MemoryRollupPeriod = 'daily') =>
      request<{ rollups: MemoryRollup[] }>(`/teams/${teamId}/rollups?period=${period}`),
  },
  tags: {
    list: (teamId: string) => request<{ tags: Tag[] }>(`/teams/${teamId}/tags`),
  },
  planners: {
    list: (teamId: string) =>
      request<{ planners: Planner[] }>(`/teams/${teamId}/planners`),
    get: (teamId: string, id: string) =>
      request<Planner>(`/teams/${teamId}/planners/${id}`),
    create: (teamId: string, body: {
      name: string
      description?: string
      max_retries?: number
      auto_close?: boolean
      default_sub_agent_id?: string
      default_harness_agent_id?: string
      phases: Array<{
        name: string
        sub_agent_id?: string
        harness_agent_id?: string
        max_retries?: number
        auto_close?: boolean
      }>
    }) =>
      request<{ id: string; status: PlannerStatus; first_task_id: string | null }>(
        `/teams/${teamId}/planners`, { method: 'POST', body: JSON.stringify(body) },
      ),
    update: (teamId: string, id: string, body: { paused?: boolean; planner_verdict?: 0 | 1 | null }) =>
      request<{ ok: boolean }>(`/teams/${teamId}/planners/${id}`, { method: 'PATCH', body: JSON.stringify(body) }),
    delete: (teamId: string, id: string) =>
      del(`/teams/${teamId}/planners/${id}`),
  },
  portals: {
    list: (teamId: string) =>
      request<{ portals: Portal[] }>(`/portals?team_id=${teamId}`),
    get: (portalId: string) =>
      request<Portal>(`/portals/${portalId}`),
    create: (body: { team_id: string; agent_id: string }) =>
      request<{ id: string; status: string }>('/portals', { method: 'POST', body: JSON.stringify(body) }),
    close: (portalId: string) =>
      request<{ ok: boolean }>(`/portals/${portalId}/close`, { method: 'POST' }),
  },
  terminal: {
    ticket: (sessionId: string) =>
      request<{ ticket: string }>('/terminal/ticket', {
        method: 'POST',
        body: JSON.stringify({ session_id: sessionId }),
      }),
  },
}

export interface UserProfile {
  id: string
  email: string
  plan: 'free' | 'pro'
}

export interface Member {
  id: string
  email: string
  role: string
  joined_at: number
}

export interface Agent {
  max_parallel_tasks?: number
  id: string
  name: string
  role: string | null
  status: string
  last_seen: number | null
  created_at: number
  paused: boolean
  reset_pending: boolean
}

export interface Team {
  id: string
  name: string
  role: string
  learn_from_session: boolean
  memory_enabled: boolean
}

export interface Skill {
  id: string
  team_id: string | null
  name: string
  description: string
  content?: string
  author_id: string | null
  /** Set when an agent wrote the skill from its session (`tsq skill push`). */
  agent_id?: string | null
  agent_name?: string | null
  etag: string
  file_count?: number // in lists
  files?: SkillFile[] // in details
  is_default: number
  auto_install: number
  created_at: number
  updated_at: number
}

export interface SubAgent {
  id: string
  team_id: string | null
  name: string
  description: string
  content?: string
  author_id: string | null
  etag: string
  is_default: number
  auto_install: number
  version: number
  created_at: number
  updated_at: number
}

export interface Command {
  id: string
  team_id: string | null
  name: string
  description: string
  content?: string
  author_id: string | null
  etag: string
  is_default: number
  auto_install: number
  version: number
  created_at: number
  updated_at: number
}

export type MemoryCategory = 'personal' | 'preferences' | 'structure' | 'architecture' | 'events'

export interface Memory {
  id: string
  team_id: string
  agent_id: string | null
  category: MemoryCategory
  title: string
  /** Omitted in list responses (perf) — present when fetched via `api.memory.get`. */
  content?: string
  tags: string[]
  /** Owner/maintainer, or the memory was pushed by one of the viewer's own agents. */
  can_delete?: boolean
  created_at: number
  updated_at: number
}

export type MemoryRollupPeriod = 'daily' | 'weekly'

export interface MemoryRollup {
  id: string
  team_id: string
  period: MemoryRollupPeriod
  /** 'YYYY-MM-DD' for daily, 'YYYY-Www' (ISO week) for weekly. */
  period_key: string
  content: string
  created_at: number
}

export interface Tag {
  id: string
  team_id: string
  name: string
  created_at: number
}

export interface Conveyor {
  id: string
  team_id: string
  agent_id: string
  sender_id: string
  subject: string
  body: string
  frequency: 'hourly' | 'daily' | 'weekly' | 'monthly'
  hour: number
  minute: number
  day_of_week: number | null
  day_of_month: number | null
  repeat_count: number | null
  repeat_counter: number
  end_date: number | null
  next_run_at: number
  created_at: number
  paused: boolean
  auto_close: boolean
}

export interface TaskSettings {
  save_tokens?: { enabled: boolean; level: 'lite' | 'full' | 'ultra' }
}

export interface GraphInboxContext {
  graph_id: string
  team_id: string
  assignment_id: string
  node_id: string | null
  edge_id: string | null
  role: string
  status: string
  latest: boolean
  can_manage: boolean
  can_reply: boolean
}

export interface Task {
  graph?: GraphInboxContext | null
  id: string
  agent_id: string
  sender_id: string
  subject: string
  status: string
  created_at: number
  started_at: number | null
  completed_at: number | null
  first_message_role?: 'user' | 'agent' | 'system'
  first_message_type?: string | null
  scheduled_at?: number | null
  /** Count of legit supervisor findings/escalations (type='report'); excludes routine 'working_fine' pings. */
  supervisor_report_count?: number
  last_supervisor_at?: number | null
  auto_close?: boolean
  settings?: TaskSettings | null
  close_steps?: string[] | null
  close_steps_active_idx?: number
  grade?: number | null
  planner_id?: string | null
  conveyor_id?: string | null
  session_id?: string | null
  /** True while the agent's CLI is blocked on an interactive TUI prompt (e.g. AskUserQuestion) — distinct from status='waiting_input'. */
  tui_blocked?: boolean
}

export interface Message {
  id: string
  task_id: string
  sender_id: string | null
  role: 'user' | 'agent' | 'system' | 'supervisor'
  /** Intermediate agent message types. null/undefined = final agent response. 'progress'/'report' are supervisor-only, set outside the shared MessageType enum (see worker daemon.ts supervisorReport()). */
  type: typeof MessageType[keyof typeof MessageType] | 'progress' | 'report' | null
  body: string
  /** Structured JSON payload for typed messages (e.g. permission_request). */
  json_payload: string | null
  transcript_key: string | null
  attachments: MessageAttachment[]
  created_at: number
  scheduled_at: number | null
  /** User messages: when the agent's CLI session received it; null while it is queued. */
  delivered_at?: number | null
  /** Only present on permission_request messages. */
  interaction_status?: 'pending' | 'resolved' | null
  interaction_response?: string | null
  grade?: number | null
}

export interface MessageAttachment {
  id: string
  filename: string
  mime_type: string
  size: number
}

export interface Note {
  id: string
  team_id: string
  author_id: string
  /** Set when an agent created the note from its session (`tsq note create`). */
  agent_id?: string | null
  agent_name?: string | null
  title: string
  content: string
  created_at: number
  updated_at: number
  archived_at: number | null
  tags: string[]
}

export interface LinkedTask {
  id: string
  subject: string
  status: string
  created_at: number
  agent_id: string
  agent_name: string | null
}

export interface NoteComment {
  id: string
  note_id: string
  author_id: string | null
  agent_id?: string | null
  agent_name?: string | null
  content: string
  created_at: number
}

export interface Portal {
  id: string
  team_id: string
  agent_id: string
  sender_id: string
  status: 'pending' | 'running' | 'done' | 'failed'
  session_id?: string | null
  created_at: number
  started_at?: number | null
  completed_at?: number | null
}

export interface TaskLog {
  id: string
  level: string
  body: string
  created_at: number
}

export type PhaseStatus = 'pending' | 'in_progress' | 'completed' | 'failed' | 'reverted'
export type PlannerStatus = 'pending' | 'running' | 'completed' | 'failed'
export type PhaseVerdict = 'approved' | 'rejected'

export type SupervisorStatus = 'pending' | 'running' | 'completed' | 'failed'

export interface Phase {
  phase_id: string
  name: string
  sub_agent_id?: string
  harness_agent_id?: string
  status: PhaseStatus
  task_id?: string
  task_status?: string
  retry_count: number
  max_retries: number
  auto_close: boolean
  user_verdict?: PhaseVerdict
  last_response?: string
  supervisor_task_id?: string
  supervisor_status?: SupervisorStatus
  supervisor_verdict?: 'yes' | 'no'
}

export interface Planner {
  planner_id: string
  name: string
  description?: string
  created_at: string
  status: PlannerStatus
  current_phase_index: number
  max_retries: number
  auto_close: boolean
  paused: boolean
  default_sub_agent_id?: string
  default_harness_agent_id?: string
  planner_verdict?: 0 | 1 | null   // 1 = approved (👍), 0 = rejected (👎)
  phase_count?: number
  phases: Phase[] | null
}
