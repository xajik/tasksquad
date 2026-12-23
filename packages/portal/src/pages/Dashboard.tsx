import { GraphInboxPanel } from '@/components/GraphInboxPanel'
import { ApprovalForm } from '@/components/ApprovalForm'
import { extractApprovalRequest } from '../lib/approval'
import { formatBody } from '../lib/formatBody'
import { localGraphToken } from '../lib/localGraph'
import { useState, useEffect, useRef, useCallback, useMemo } from 'react'
import { signOut } from 'firebase/auth'
import { Link, Routes, Route, useNavigate, useParams, useLocation } from 'react-router-dom'
import { auth } from '../lib/firebase'
import { trackEvent } from '../lib/analytics'
import { api, type Agent, type Task, type Message, type Team, type Member, type MessageAttachment } from '../lib/api'
import { KillSwitch } from './KillSwitch'
import { RevokeAccess } from './RevokeAccess'
import { MessageType } from '../lib/messageTypes'
import { requestNotificationPermission, notify, STATUS_NOTIF, registerPushToken } from '../lib/notifications'
import { cn } from '@/lib/utils'
import { LiveTerminalSection } from '@/components/LiveTerminalSection'
import { LiveStatusBubble, useLiveStatus } from '@/components/LiveStatus'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Textarea } from '@/components/ui/textarea'
import { AutocompleteTextarea } from '@/components/AutocompleteTextarea'
import { Label } from '@/components/ui/label'
import { DateTimePicker } from '@/components/ui/date-time-picker'
import {
  Card,
  CardContent,
  CardDescription,
  CardFooter,
  CardHeader,
  CardTitle,
} from '@/components/ui/card'
import { Badge } from '@/components/ui/badge'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
  DialogTrigger,
} from '@/components/ui/dialog'
import {
  AlertDialog,
  AlertDialogAction,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
  AlertDialogTrigger,
} from '@/components/ui/alert-dialog'
import { ScrollArea } from '@/components/ui/scroll-area'
import { Separator } from '@/components/ui/separator'
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select'
import { useVisibleInterval } from '@/hooks/useVisibleInterval'
import {
  Inbox,
  Network,
  Settings,
  Power,
  KeyRound,
  Bot,
  User,
  Users,
  LogOut,
  Trash2,
  Copy,
  Loader2,
  FileText,
  Terminal,
  ExternalLink,
  CheckCircle,
  Plus,
  Menu,
  X,
  Key,
  ArrowLeft,
  Forward,
  RotateCcw,
  PauseCircle,
  PlayCircle,
  AlertTriangle,
  RefreshCw,
  Repeat,
  Check,
  Clock,
  Edit,
  Brain,
  Wrench,
  ChevronRight,
  ShieldAlert,
  BookOpen,
  BookMarked,
  ThumbsUp,
  ThumbsDown,
  Layers,
  Monitor,
  Database,
  BarChart3,
  Image as ImageIcon,
  Paperclip,
} from 'lucide-react'

import { Notes } from './Notes'
import { NoteDetail } from './NoteDetail'
import { Conveyors } from './Conveyors'
import { Skills } from './Skills'
import { Memory } from './Memory'
import { Analytics } from './Analytics'
import { Supervisor } from './Supervisor'
import { Graphs } from './Graphs'
import { Planners } from './Planners'
import { Portals } from './Portals'
import { AgentWorkflow } from '../components/AgentWorkflow'
import { MemberWorkflow } from '../components/MemberWorkflow'
import { HowItWorks, HowItWorksToggle } from '../components/HowItWorks'
import MessageMarkdown from '../components/MessageMarkdown'
import { parseTranscript } from '../lib/transcript.tsx'
import { CloseStepsProgress } from '../components/CloseStepsProgress'

// ── Transcript viewer ─────────────────────────────────────────────────────────

function TranscriptButton({ taskId, msgId }: { taskId: string; msgId: string }) {
  const [open, setOpen] = useState(false)
  const [content, setContent] = useState<string | null>(null)
  const [loading, setLoading] = useState(false)

  async function handleOpen() {
    setOpen(true)
    trackEvent('transcript_viewed', { taskId, msgId });
    if (content !== null) return
    setLoading(true)
    try {
      const text = await api.messages.transcript(taskId, msgId)
      setContent(text)
    } catch {
      setContent('Failed to load transcript.')
    } finally {
      setLoading(false)
    }
  }

  return (
    <>
      <button
        onClick={handleOpen}
        className="flex items-center gap-2 text-[10px] font-bold uppercase tracking-wider text-muted-foreground hover:text-primary mt-3 py-1.5 px-3 rounded-md bg-muted/30 border border-border/50 transition-all hover:bg-muted/50"
      >
        <FileText className="h-3 w-3" />
        CLI Transcript
      </button>
      <Dialog open={open} onOpenChange={setOpen}>
        <DialogContent className="max-w-4xl w-[90vw] h-[90vh] flex flex-col p-0 overflow-hidden border-none shadow-2xl">
          <div className="bg-muted/30 px-6 py-4 border-b border-border flex items-center justify-between">
            <div>
              <DialogTitle className="text-lg font-bold">Execution Transcript</DialogTitle>
              <DialogDescription className="text-xs">Detailed step-by-step logs CLI</DialogDescription>
            </div>
          </div>
          <ScrollArea className="flex-1 min-h-0 bg-background">
            <div className="p-4 sm:p-8">
              {loading && (
                <div className="flex flex-col items-center justify-center py-20 gap-3">
                  <Loader2 className="h-8 w-8 animate-spin text-primary/50" />
                  <p className="text-sm text-muted-foreground animate-pulse">Retrieving transcript...</p>
                </div>
              )}
              {content && parseTranscript(content)}
            </div>
          </ScrollArea>
        </DialogContent>
      </Dialog>
    </>
  )
}

// ── Message image attachments (folded by default) ─────────────────────────────
//
// Renders any message's attachments (0–3) behind a single fold toggle —
// used for supervisor screenshots, images an agent sends via `tsq
// send-image`, and images a user attaches when composing/replying. Each
// attachment is fetched lazily as a blob on first expand (a bare `<img src>`
// can't carry the Authorization header these endpoints require).

function AttachmentImage({ taskId, msgId, attachmentId, filename }: { taskId: string; msgId: string; attachmentId: string; filename: string }) {
  const [imgUrl, setImgUrl] = useState<string | null>(null)
  const [failed, setFailed] = useState(false)

  useEffect(() => {
    let cancelled = false
    let objectUrl: string | null = null
    api.messages.attachment(taskId, msgId, attachmentId)
      .then(blob => {
        if (cancelled) return
        objectUrl = URL.createObjectURL(blob)
        setImgUrl(objectUrl)
      })
      .catch(() => {
        if (!cancelled) setFailed(true)
      })
    return () => {
      cancelled = true
      if (objectUrl) URL.revokeObjectURL(objectUrl)
    }
  }, [taskId, msgId, attachmentId])

  if (failed) return <div className="text-xs text-destructive">Failed to load {filename}.</div>
  if (!imgUrl) return <div className="text-xs text-muted-foreground">Loading {filename}…</div>
  return <img src={imgUrl} alt={filename} className="max-w-full rounded border border-border" />
}

function MessageAttachments({ taskId, msgId, attachments, defaultExpanded = false }: { taskId: string; msgId: string; attachments: MessageAttachment[]; defaultExpanded?: boolean }) {
  const [expanded, setExpanded] = useState(defaultExpanded)

  if (attachments.length === 0) return null

  return (
    <div className="mt-1.5">
      <button
        onClick={() => setExpanded(e => !e)}
        className="flex items-center gap-1.5 text-[10px] text-muted-foreground hover:text-foreground transition-colors"
      >
        <ImageIcon className="h-3 w-3" />
        {expanded
          ? 'Hide attachment' + (attachments.length > 1 ? 's' : '')
          : `Show ${attachments.length} attachment${attachments.length > 1 ? 's' : ''}`}
      </button>
      {expanded && (
        <div className="mt-2 flex flex-col gap-2">
          {attachments.map(att => (
            <AttachmentImage key={att.id} taskId={taskId} msgId={msgId} attachmentId={att.id} filename={att.filename} />
          ))}
        </div>
      )}
    </div>
  )
}

// ── Image attachment picker (compose/reply) ───────────────────────────────────
//
// Shared by the compose dialog and the reply box: holds up to 3 image files
// client-side (no upload yet — only sent along with the surrounding
// compose/reply submission) so an attachment the user changes their mind
// about never creates an orphaned upload.

const MAX_ATTACHMENTS = 3

function useImageAttachments() {
  const [files, setFiles] = useState<File[]>([])
  const inputRef = useRef<HTMLInputElement>(null)

  function addFiles(incoming: FileList | File[]) {
    const images = Array.from(incoming).filter(f => f.type.startsWith('image/'))
    if (images.length === 0) return
    setFiles(prev => [...prev, ...images].slice(0, MAX_ATTACHMENTS))
  }

  function removeFile(index: number) {
    setFiles(prev => prev.filter((_, i) => i !== index))
  }

  function clear() {
    setFiles([])
  }

  function onDrop(e: React.DragEvent) {
    if (e.dataTransfer.files.length === 0) return
    e.preventDefault()
    addFiles(e.dataTransfer.files)
  }

  function onDragOver(e: React.DragEvent) {
    if (e.dataTransfer.types.includes('Files')) e.preventDefault()
  }

  function onPaste(e: React.ClipboardEvent) {
    const pasted = Array.from(e.clipboardData.items)
      .filter(item => item.type.startsWith('image/'))
      .map(item => item.getAsFile())
      .filter((f): f is File => f != null)
    if (pasted.length > 0) addFiles(pasted)
  }

  function onInputChange(e: React.ChangeEvent<HTMLInputElement>) {
    if (e.target.files) addFiles(e.target.files)
    e.target.value = ''
  }

  return { files, removeFile, clear, inputRef, onDrop, onDragOver, onPaste, onInputChange, atLimit: files.length >= MAX_ATTACHMENTS }
}

function ImageAttachmentPicker({ attach, className }: { attach: ReturnType<typeof useImageAttachments>; className?: string }) {
  return (
    <div className={cn('flex flex-wrap items-center gap-2', className)}>
      <button
        type="button"
        onClick={() => attach.inputRef.current?.click()}
        disabled={attach.atLimit}
        className="flex items-center gap-1 text-xs text-muted-foreground hover:text-foreground transition-colors disabled:opacity-40 disabled:cursor-not-allowed"
        title={attach.atLimit ? `Up to ${MAX_ATTACHMENTS} images` : 'Attach image'}
      >
        <Paperclip className="h-3.5 w-3.5" />
        Attach image
      </button>
      <input
        ref={attach.inputRef}
        type="file"
        accept="image/png,image/jpeg,image/webp,image/gif"
        multiple
        className="hidden"
        onChange={attach.onInputChange}
      />
      {attach.files.map((file, i) => (
        <span key={i} className="flex items-center gap-1 text-xs bg-muted rounded px-2 py-0.5">
          {file.name}
          <button type="button" onClick={() => attach.removeFile(i)} className="text-muted-foreground hover:text-destructive">
            <X className="h-3 w-3" />
          </button>
        </span>
      ))}
    </div>
  )
}

// ─────────────────────────────────────────────────────────────────────────────

function relativeTime(ms: number): string {
  const diff = Date.now() - ms
  if (diff < 60_000) return 'just now'
  if (diff < 3_600_000) return `${Math.floor(diff / 60_000)}m ago`
  if (diff < 86_400_000) return `${Math.floor(diff / 3_600_000)}h ago`
  return `${Math.floor(diff / 86_400_000)}d ago`
}

const STATUS_COLOR: Record<string, "default" | "secondary" | "destructive" | "outline"> = {
  pending: 'outline', queued: 'secondary', running: 'default', waiting_input: 'secondary',
  scheduled: 'secondary',
  done: 'default', failed: 'destructive', offline: 'outline', idle: 'default',
  accumulating: 'default', live: 'default', stuck: 'secondary', error: 'destructive',
}

function StatusBadge({ status, activeStep }: { status: string; activeStep?: string }) {
  if (status === 'wrapping_up') {
    const label = activeStep ? `Wrapping up ${activeStep}` : 'Wrapping up'
    return <Badge variant="secondary">{label}</Badge>
  }
  const variant = STATUS_COLOR[status] ?? 'outline'
  return (
    <Badge variant={variant} className={variant === 'destructive' ? 'bg-status-tint text-status-danger hover:bg-status-tint' : undefined}>
      {status}
    </Badge>
  )
}


function useTeam() {
  const [teamId, setTeamId] = useState<string | null>(null)
  const [teamName, setTeamName] = useState('')
  const [teams, setTeams] = useState<Team[]>([])
  const [isLoadingTeams, setIsLoadingTeams] = useState(true)

  useEffect(() => {
    async function loadTeams() {
      try {
        const storedTeamId = localStorage.getItem('tsq_team_id')
        
        const data = await api.teams.list()
        const uniqueTeams = Array.from(
          new Map(data.teams?.map(t => [t.id, t])).values()
        )
        setTeams(uniqueTeams)

        if (storedTeamId) {
          const storedTeam = data.teams.find(t => t.id === storedTeamId)
          if (storedTeam) {
            setTeamId(storedTeam.id)
            setTeamName(storedTeam.name)
          } else if (data.teams.length > 0) {
            const firstTeam = data.teams[0]
            setTeamId(firstTeam.id)
            setTeamName(firstTeam.name)
            localStorage.setItem('tsq_team_id', firstTeam.id)
            localStorage.setItem('tsq_team_name', firstTeam.name)
          }
        } else if (data.teams.length > 0) {
          const firstTeam = data.teams[0]
          setTeamId(firstTeam.id)
          setTeamName(firstTeam.name)
          localStorage.setItem('tsq_team_id', firstTeam.id)
          localStorage.setItem('tsq_team_name', firstTeam.name)
        }
      } catch (e) {
        console.error('Failed to load teams:', e)
      } finally {
        setIsLoadingTeams(false)
      }
    }
    loadTeams()
  }, [])

  async function refreshTeams() {
    const data = await api.teams.list()
    setTeams(data.teams ?? [])
  }

  async function createTeam(name: string) {
    const t = await api.teams.create(name)
    trackEvent('team_created', { team_id: t.id, name: t.name });
    localStorage.setItem('tsq_team_id', t.id)
    localStorage.setItem('tsq_team_name', t.name)
    setTeamId(t.id)
    setTeamName(t.name)
    const data = await api.teams.list()
    setTeams(data.teams ?? [])
  }

  function switchTeam(team: Team) {
    trackEvent('team_switched', { team_id: team.id, team_name: team.name });
    setTeamId(team.id)
    setTeamName(team.name)
    localStorage.setItem('tsq_team_id', team.id)
    localStorage.setItem('tsq_team_name', team.name)
    window.location.reload()
  }

  return { teamId, teamName, teams, isLoadingTeams, createTeam, switchTeam, refreshTeams }
}

function InboxView({ teamId, internalUserId }: { teamId: string; internalUserId: string | null }) {
  const [tasks, setTasks] = useState<Task[]>([])
  const [agents, setAgents] = useState<Agent[]>([])
  const [showCompose, setShowCompose] = useState(false)
  const [subject, setSubject] = useState('')
  const [taskBody, setTaskBody] = useState('')
  const [agentId, setAgentId] = useState('')
  const [creating, setCreating] = useState(false)
  const [showSchedulePicker, setShowSchedulePicker] = useState(false)
  const [scheduledDate, setScheduledDate] = useState<Date | undefined>(undefined)
  const [autoClose, setAutoClose] = useState(false)
  const [saveTokens, setSaveTokens] = useState(false)
  const [saveTokensLevel, setSaveTokensLevel] = useState<'lite' | 'full' | 'ultra'>('full')
  const [closeStepsInput, setCloseStepsInput] = useState('')
  const [closeStepsEnabled, setCloseStepsEnabled] = useState(true)
  const composeAttach = useImageAttachments()
  const [isInitialLoad, setIsInitialLoad] = useState(true)
  const [isLoading, setIsLoading] = useState(false)
  const [statusFilter, setStatusFilter] = useState<'all' | 'pending' | 'queued' | 'running' | 'waiting_input' | 'done' | 'failed' | 'scheduled'>('all')
  const [activeFilter, setActiveFilter] = useState<'all' | 'system' | 'mine' | 'from-note' | 'note-critique' | 'scheduled' | 'planner' | 'conveyor'>('all')
  const nav = useNavigate()

  const prevTaskStatusesRef = useRef<Record<string, string>>({})

  const load = useCallback(async () => {
    setIsLoading(true)
    const [td, ad] = await Promise.all([api.tasks.list(teamId), api.agents.list(teamId)])
    const newTasks = td.tasks ?? []
    setTasks(newTasks)
    setAgents(ad.agents ?? [])
    setIsLoading(false)
    if (isInitialLoad) setIsInitialLoad(false)

    // Fire notifications for tasks whose status changed since last poll
    const agentMap = new Map((ad.agents ?? []).map(a => [a.id, a.name]))
    for (const t of newTasks) {
      const prev = prevTaskStatusesRef.current[t.id]
      if (prev && prev !== t.status) {
        const notif = STATUS_NOTIF[t.status]
        const agentName = agentMap.get(t.agent_id) ?? 'Agent'
        if (notif) notify(notif.title(agentName), notif.body(t.subject), t.id)
      }
    }
    prevTaskStatusesRef.current = Object.fromEntries(newTasks.map(t => [t.id, t.status]))
  }, [teamId])

  useEffect(() => { load() }, [load])

  // Poll inbox while any task is active
  const inboxActive = tasks.some(t => ['pending', 'running', 'waiting_input'].includes(t.status))
  useVisibleInterval(load, inboxActive ? 5000 : null)

  async function compose(e: React.FormEvent) {
    e.preventDefault()
    setCreating(true)
    try {
      let scheduledAt: number | undefined
      if (scheduledDate && scheduledDate.getTime() > Date.now()) {
        scheduledAt = scheduledDate.getTime()
      }
      const parsedCloseSteps = closeStepsEnabled && closeStepsInput.trim()
        ? closeStepsInput.split(/[\n,]/).map(s => s.trim()).filter(Boolean)
        : undefined
      await api.tasks.create({
        agent_id: agentId,
        subject,
        team_id: teamId,
        body: taskBody || undefined,
        scheduled_at: scheduledAt,
        auto_close: autoClose || undefined,
        save_tokens: saveTokens ? { enabled: true, level: saveTokensLevel } : undefined,
        close_steps: parsedCloseSteps,
      }, composeAttach.files)
      trackEvent('task_created', { agent_id: agentId, team_id: teamId, scheduled: !!scheduledAt, auto_close: autoClose });
      setShowCompose(false);
      setSubject('');
      setTaskBody('');
      setAgentId('')
      setShowSchedulePicker(false)
      setScheduledDate(undefined)
      setAutoClose(false)
      setSaveTokens(false)
      setSaveTokensLevel('full')
      setCloseStepsInput('')
      setCloseStepsEnabled(true)
      composeAttach.clear()
      load()
    } finally { setCreating(false) }
  }

  async function handleDeleteTask(taskId: string) {
    await api.tasks.delete(taskId)
    trackEvent('task_deleted', { task_id: taskId });
    load()
  }

  const agentMap = useMemo(() => Object.fromEntries(agents.map(a => [a.id, a])), [agents])

  function taskStatus(t: Task): string {
    if (t.status === 'pending') {
      const agent = agentMap[t.agent_id]
      if (agent && (agent.status === 'running' || agent.status === 'waiting_input')) return 'queued'
    }
    return t.status
  }

  function activeCloseStep(t: Task): string | undefined {
    if (t.status !== 'wrapping_up' || !t.close_steps?.length) return undefined
    const idx = t.close_steps_active_idx ?? 0
    return t.close_steps[idx] ?? t.close_steps[0]
  }

  const filteredTasks = useMemo(() => {
    const now = Date.now()
    let result = tasks
    if (statusFilter !== 'all') {
      result = result.filter(t => taskStatus(t) === statusFilter)
    }
    if (activeFilter === 'system') return result.filter(t => t.first_message_role === 'system' && t.first_message_type !== MessageType.NoteToInbox)
    if (activeFilter === 'mine') return result.filter(t => t.first_message_role === 'user' && t.sender_id === internalUserId && t.first_message_type !== MessageType.NoteToInbox)
    if (activeFilter === 'from-note') return result.filter(t => t.first_message_type === MessageType.NoteToInbox)
    if (activeFilter === 'note-critique') return result.filter(t => t.first_message_type === MessageType.NoteCritique)
    if (activeFilter === 'scheduled') return result.filter(t => t.status === 'scheduled' || (t.scheduled_at && t.scheduled_at > now))
    if (activeFilter === 'planner') return result.filter(t => !!t.planner_id)
    if (activeFilter === 'conveyor') return result.filter(t => !!t.conveyor_id)
    return result
  }, [tasks, statusFilter, activeFilter, internalUserId, agentMap])

  const hasSystem = useMemo(() => tasks.some(t => t.first_message_role === 'system' && t.first_message_type !== MessageType.NoteToInbox), [tasks])
  const hasMine = useMemo(() => tasks.some(t => t.first_message_role === 'user' && t.sender_id === internalUserId && t.first_message_type !== MessageType.NoteToInbox), [tasks])
  const hasNotes = useMemo(() => tasks.some(t => t.first_message_type === MessageType.NoteToInbox), [tasks])
  const hasCritiques = useMemo(() => tasks.some(t => t.first_message_type === MessageType.NoteCritique), [tasks])
  const hasScheduled = useMemo(() => {
    const now = Date.now()
    return tasks.some(t => t.status === 'scheduled' || (t.scheduled_at && t.scheduled_at > now))
  }, [tasks])
  const hasPlanner = useMemo(() => tasks.some(t => !!t.planner_id), [tasks])
  const hasConveyor = useMemo(() => tasks.some(t => !!t.conveyor_id), [tasks])

  return (
    <div className="animate-fade-in">
      <div className="flex justify-between items-center mb-6">
        <div className="flex items-center gap-1.5">
          <h2 className="text-2xl font-semibold">Inbox</h2>
          <Button variant="ghost" size="icon" className="h-7 w-7 text-muted-foreground" onClick={() => load()} title="Refresh">
            <RefreshCw className={`h-3.5 w-3.5 ${isLoading ? 'animate-spin' : ''}`} />
          </Button>
        </div>
        <div className="flex items-center gap-2">
          <Button onClick={() => setShowCompose(true)}>
            New message
          </Button>
        </div>
      </div>

      <div className="flex items-center gap-1.5 mb-6 flex-wrap">
          <span className="text-xs text-muted-foreground">Status:</span>
          <Select value={statusFilter} onValueChange={(v: any) => setStatusFilter(v)}>
            <SelectTrigger className="h-7 w-28 text-xs">
              <SelectValue placeholder="Status" />
            </SelectTrigger>
            <SelectContent>
              <SelectItem value="all">All</SelectItem>
              <SelectItem value="pending">Pending</SelectItem>
              <SelectItem value="queued">Queued</SelectItem>
              <SelectItem value="running">Running</SelectItem>
              <SelectItem value="waiting_input">Waiting</SelectItem>
              <SelectItem value="done">Done</SelectItem>
              <SelectItem value="failed">Failed</SelectItem>
              <SelectItem value="scheduled">Scheduled</SelectItem>
            </SelectContent>
          </Select>
          <span className="text-xs text-muted-foreground ml-2">Origin:</span>
          <Select value={activeFilter} onValueChange={(v: any) => setActiveFilter(v)}>
            <SelectTrigger className="h-7 w-28 text-xs">
              <SelectValue placeholder="Origin" />
            </SelectTrigger>
            <SelectContent>
              <SelectItem value="all">All</SelectItem>
              {hasSystem && <SelectItem value="system">System</SelectItem>}
              {hasMine && <SelectItem value="mine">Mine</SelectItem>}
              {hasNotes && <SelectItem value="from-note">From Note</SelectItem>}
              {hasCritiques && <SelectItem value="note-critique">Critique</SelectItem>}
              {hasScheduled && <SelectItem value="scheduled">Scheduled</SelectItem>}
              {hasPlanner && <SelectItem value="planner">Planner</SelectItem>}
              {hasConveyor && <SelectItem value="conveyor">Conveyor</SelectItem>}
            </SelectContent>
          </Select>
        </div>

      <Dialog open={showCompose} onOpenChange={(open) => { setShowCompose(open); if (!open) composeAttach.clear() }}>
        <DialogContent className="sm:max-w-[500px]">
          <DialogHeader>
            <DialogTitle>New message</DialogTitle>
            <DialogDescription>
              Send a task to an agent.
            </DialogDescription>
          </DialogHeader>
          <form onSubmit={compose}>
            <div className="grid gap-4 py-4">
              <div className="grid gap-2">
                <Label htmlFor="agent">Agent</Label>
                <Select value={agentId} onValueChange={setAgentId} required>
                  <SelectTrigger>
                    <SelectValue placeholder="Select agent…" />
                  </SelectTrigger>
                  <SelectContent>
                    {agents.map(a => (
                      <SelectItem key={a.id} value={a.id}>{a.name}</SelectItem>
                    ))}
                  </SelectContent>
                </Select>
              </div>
              <div className="grid gap-2">
                <Label htmlFor="subject">Subject</Label>
                <Input
                  id="subject"
                  value={subject}
                  onChange={e => setSubject(e.target.value)}
                  placeholder="Task subject"
                  required
                />
              </div>
              <div className="grid gap-2">
                <Label htmlFor="body">Description</Label>
                <AutocompleteTextarea
                  id="body"
                  value={taskBody}
                  onChange={setTaskBody}
                  teamId={teamId!}
                  placeholder="Task description (optional — give Claude full context here)"
                  rows={5}
                  className="font-mono text-sm"
                  onDrop={composeAttach.onDrop}
                  onDragOver={composeAttach.onDragOver}
                  onPaste={composeAttach.onPaste}
                />
                <ImageAttachmentPicker attach={composeAttach} />
              </div>

              <div className="flex items-center space-x-2">
                <input
                  type="checkbox"
                  id="auto-close"
                  className="h-4 w-4 rounded border-gray-300 text-primary focus:ring-primary"
                  checked={autoClose}
                  onChange={e => setAutoClose(e.target.checked)}
                />
                <Label htmlFor="auto-close" className="font-normal cursor-pointer">
                  Auto-close after first response
                </Label>
              </div>

              <div className="flex items-center space-x-2">
                <input
                  type="checkbox"
                  id="save-tokens"
                  className="h-4 w-4 rounded border-gray-300 text-primary focus:ring-primary"
                  checked={saveTokens}
                  onChange={e => setSaveTokens(e.target.checked)}
                />
                <Label htmlFor="save-tokens" className="font-normal cursor-pointer">
                  Save tokens (caveman)
                </Label>
              </div>
              {saveTokens && (
                <Select value={saveTokensLevel} onValueChange={v => setSaveTokensLevel(v as 'lite' | 'full' | 'ultra')}>
                  <SelectTrigger className="h-8 text-sm">
                    <SelectValue />
                  </SelectTrigger>
                  <SelectContent>
                    <SelectItem value="lite">lite — no filler, full sentences</SelectItem>
                    <SelectItem value="full">full — fragments, short synonyms (default)</SelectItem>
                    <SelectItem value="ultra">ultra — max abbreviation</SelectItem>
                  </SelectContent>
                </Select>
              )}

              <div className="space-y-1">
                <div className="flex items-center space-x-2">
                  <input
                    type="checkbox"
                    id="close-steps-enabled"
                    className="h-4 w-4 rounded border-gray-300 text-primary focus:ring-primary"
                    checked={closeStepsEnabled}
                    onChange={e => setCloseStepsEnabled(e.target.checked)}
                  />
                  <Label htmlFor="close-steps-enabled" className="text-xs text-muted-foreground cursor-pointer">
                    Session close steps (one per line or comma-separated, e.g. <code className="font-mono">/tsq-end-session-learning</code>)
                  </Label>
                </div>
                {closeStepsEnabled && (
                  <div className="pt-1">
                    <AutocompleteTextarea
                      id="close-steps"
                      value={closeStepsInput}
                      onChange={setCloseStepsInput}
                      teamId={teamId!}
                      placeholder={"/tsq-end-session-learning\n/tsq-memory"}
                      rows={2}
                      className="font-mono text-xs"
                    />
                  </div>
                )}
              </div>

              {/* Schedule picker */}
              {showSchedulePicker && (
                <div className="border border-border rounded-lg p-3">
                  <DateTimePicker
                    date={scheduledDate}
                    setDate={setScheduledDate}
                  />
                </div>
              )}
            </div>
            <DialogFooter>
              {!showSchedulePicker && (
                <Button type="button" variant="ghost" onClick={() => setShowSchedulePicker(true)} className="mr-auto">
                  <Clock className="h-4 w-4 mr-1.5" />
                  Schedule
                </Button>
              )}
              <Button type="button" variant="outline" onClick={() => {
                setShowCompose(false)
                setShowSchedulePicker(false)
                setAutoClose(false)
                setSaveTokens(false)
                setSaveTokensLevel('full')
                setScheduledDate(undefined)
                setCloseStepsInput('')
                setCloseStepsEnabled(true)
              }}>
                Cancel
              </Button>
              <Button type="submit" disabled={creating}>
                {creating ? '...' : (scheduledDate ? 'Schedule' : 'Send')}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>

      <div className="flex flex-col gap-2">
        {isInitialLoad ? (
          <div className="space-y-2">
            {[1, 2, 3].map(i => (
              <Card key={i} className="animate-pulse">
                <CardContent className="p-4">
                  <div className="h-4 bg-muted rounded w-1/3 mb-2"></div>
                  <div className="h-3 bg-muted rounded w-1/4"></div>
                </CardContent>
              </Card>
            ))}
          </div>
        ) : filteredTasks.length === 0 ? (
          <p className="text-muted-foreground">No messages yet.</p>
        ) : (
          filteredTasks.map(t => (
            <Card
              key={t.id}
              className="cursor-pointer hover:bg-accent/50 transition-colors"
              onClick={() => nav(`/dashboard/tasks/${t.id}`)}
            >
              <CardContent className="p-3 sm:p-4 flex items-center gap-2 flex-wrap">
                <div className="flex-1 min-w-0">
                  <div className="font-medium truncate">{t.subject}</div>
                  <div className="text-sm text-muted-foreground truncate">{agentMap[t.agent_id]?.name ?? t.agent_id}</div>
                </div>
                <div className="flex items-center gap-2 shrink-0">
                  <StatusBadge status={taskStatus(t)} activeStep={activeCloseStep(t)} />
                  <span className="text-muted-foreground text-sm hidden sm:inline">{relativeTime(t.created_at)}</span>
                  <AlertDialog>
                    <AlertDialogTrigger asChild>
                      <Button
                        variant="ghost"
                        size="icon"
                        onClick={e => e.stopPropagation()}
                      >
                        <Trash2 className="h-4 w-4 text-muted-foreground" />
                      </Button>
                    </AlertDialogTrigger>
                    <AlertDialogContent>
                      <AlertDialogHeader>
                        <AlertDialogTitle>Delete task</AlertDialogTitle>
                        <AlertDialogDescription>
                          Are you sure you want to delete "{t.subject}"? This will also delete all messages in this thread. This action cannot be undone.
                        </AlertDialogDescription>
                      </AlertDialogHeader>
                      <AlertDialogFooter>
                        <AlertDialogCancel onClick={e => e.stopPropagation()}>Cancel</AlertDialogCancel>
                        <AlertDialogAction
                          onClick={e => { e.stopPropagation(); handleDeleteTask(t.id) }}
                          className="bg-status-danger/10 text-status-danger hover:bg-status-danger/15"
                        >
                          Delete
                        </AlertDialogAction>
                      </AlertDialogFooter>
                    </AlertDialogContent>
                  </AlertDialog>
                </div>
              </CardContent>
            </Card>
          ))
        )}
      </div>
    </div>
  )
}

/** Intermediate agent activity row — compact, expandable, skimmable. */
function ActivityRow({ message, taskId }: { message: Message; taskId?: string }) {
  const isPending = message.type === MessageType.PermissionRequest && message.interaction_status === 'pending'
  const [expanded, setExpanded] = useState(isPending)
  const type = message.type

  // Derive icon + label + preview from type and body
  let Icon = Terminal
  let label: string = type ?? 'output'
  let preview = ''
  let detail = message.body

  if (type === 'thinking') {
    Icon = Brain
    label = 'thinking'
    preview = message.body.slice(0, 80).replace(/\n/g, ' ')
  } else if (type === 'tool_call') {
    Icon = Wrench
    try {
      const p = JSON.parse(message.body)
      label = p.name ?? 'tool_call'
      const inputStr = p.input !== undefined ? JSON.stringify(p.input) : ''
      preview = inputStr.slice(0, 80)
      detail = p.input !== undefined ? JSON.stringify(p.input, null, 2) : message.body
    } catch {
      preview = message.body.slice(0, 80)
    }
  } else if (type === 'tool_result') {
    Icon = Terminal
    try {
      const p = JSON.parse(message.body)
      const out = p.output ?? p.result ?? message.body
      label = p.name ? `${String(p.name)} result` : 'tool_result'
      preview = String(out).slice(0, 80).replace(/\n/g, ' ')
      detail = String(out)
    } catch {
      preview = message.body.slice(0, 80).replace(/\n/g, ' ')
    }
  } else if (type === MessageType.PermissionRequest) {
    Icon = ShieldAlert
    try {
      const p = JSON.parse(message.json_payload ?? message.body)
      const toolName: string = p.tool_name ?? 'unknown'
      label = `permission · ${toolName}`
      const inputStr = p.tool_input !== undefined ? JSON.stringify(p.tool_input) : ''
      preview = inputStr.slice(0, 80)
      detail = p.tool_input !== undefined ? JSON.stringify(p.tool_input, null, 2) : message.body
    } catch {
      label = 'permission'
      preview = message.body.slice(0, 80)
    }
  } else {
    // 'output' or any unknown typed message
    Icon = Terminal
    label = type ?? 'output'
    preview = message.body.slice(0, 80).replace(/\n/g, ' ')
  }

  const iconColor = type === MessageType.PermissionRequest && (isPending ? 'text-status-warning' : 'text-muted-foreground/50')

  return (
    <div className="mb-0.5">
      <button
        onClick={() => setExpanded(x => !x)}
        className="w-full flex items-center gap-2 px-3 py-1 rounded-md text-xs text-muted-foreground hover:bg-muted/50 hover:text-foreground transition-colors group text-left"
      >
        <Icon className={cn('h-3 w-3 shrink-0 opacity-50 group-hover:opacity-100', iconColor)} />
        <span className={cn('font-mono text-[11px] shrink-0 opacity-70', type === MessageType.PermissionRequest && isPending && 'text-status-warning opacity-100 font-semibold')}>{label}</span>
        <span className="font-mono text-[11px] truncate flex-1 opacity-50">{preview}</span>
        {type === MessageType.PermissionRequest && message.interaction_status === 'resolved' && (
          <span className="text-[10px] font-medium text-muted-foreground/60 shrink-0">{message.interaction_response}</span>
        )}
        <ChevronRight className={cn('h-3 w-3 shrink-0 opacity-0 group-hover:opacity-40 transition-transform', expanded && 'rotate-90 opacity-40')} />
      </button>
      {expanded && (
        <div className={cn('mx-3 mb-1 rounded border overflow-x-auto', type === MessageType.PermissionRequest && isPending ? 'border-status-warning/35 bg-status-warning/5' : 'border-border/40 bg-muted/30')}>
          <pre className="px-3 py-2 text-[11px] font-mono text-foreground/70 whitespace-pre-wrap break-all leading-relaxed">{detail}</pre>
          {type === MessageType.PermissionRequest && message.interaction_status === 'resolved' && (
            <div className="px-3 py-2 border-t border-border/30 text-[11px] text-muted-foreground">
              <span className="font-semibold">Reply: </span>{message.interaction_response}
            </div>
          )}
        </div>
      )}
      {/* `tsq send-image` posts its image on an 'output' message: show it without expanding the row. */}
      {message.attachments?.length > 0 && taskId && (
        <div className="px-3 pb-2">
          <MessageAttachments taskId={taskId} msgId={message.id} attachments={message.attachments} defaultExpanded />
        </div>
      )}
    </div>
  )
}

function MessageBubble({ message, agentName, taskId, onDelete, onEdit, onGrade, queued }: {
  message: Message;
  agentName?: string;
  /** A follow-up the agent has not received yet. */
  queued?: boolean;
  taskId?: string;
  onDelete?: (msgId: string) => void;
  onEdit?: (msg: Message) => void;
  onGrade?: (msgId: string, grade: number | null) => void;
}) {
  const isUser = message.role === 'user'
  const isAgent = message.role === 'agent'
  const isSystem = message.role === 'system'
  const isSupervisor = message.role === 'supervisor'
  const isScheduled = isUser && message.scheduled_at != null && message.scheduled_at > Date.now()
  const [copied, setCopied] = useState(false)
  const [showRaw, setShowRaw] = useState(false)

  function copyBody() {
    navigator.clipboard.writeText(message.body).then(() => {
      setCopied(true)
      setTimeout(() => setCopied(false), 1500)
    })
  }

  if (isSystem) {
    return (
      <div className="flex justify-center my-3">
        <div className="bg-muted/50 text-muted-foreground text-[10px] uppercase tracking-wider font-semibold px-3 py-1 rounded-full border border-border/50">
          {message.body}
        </div>
      </div>
    )
  }

  if (isSupervisor) {
    const [expanded, setExpanded] = useState(false)
    // Extract summary from the body (format: "[Supervisor] <summary>\nStatus: ...\nFound: ...\nAction: ...")
    let summary = ''
    try {
      const match = message.body.match(/\[Supervisor\]\s*(.+)/)
      if (match) summary = match[1]
    } catch { /* ignore */ }
    return (
      <div className="flex justify-center my-3 px-4">
        <div className="w-full max-w-2xl rounded-lg border border-border bg-muted overflow-hidden">
          <button
            className="flex items-center gap-2 w-full px-3 py-1.5 border-b border-border hover:bg-muted/70 transition-colors"
            onClick={() => setExpanded(e => !e)}
          >
            <ShieldAlert className="h-3.5 w-3.5 text-status-warning shrink-0" />
            <span className="text-[10px] uppercase tracking-wider font-semibold text-status-warning flex-1 text-left">Supervisor</span>
            {summary && !expanded && (
              <span className="text-[10px] text-foreground/80 truncate max-w-[320px]">{summary}</span>
            )}
            <span className="text-[10px] text-status-warning shrink-0">{expanded ? 'Hide' : 'Show'}</span>
          </button>
          {expanded && (
            <pre className="px-3 py-2 text-xs text-foreground/80 whitespace-pre-wrap break-words font-mono leading-relaxed">
              {message.body}
            </pre>
          )}
          {message.attachments?.length > 0 && taskId && (
            <div className={cn('px-3 py-2', expanded && 'border-t border-border')}>
              <MessageAttachments taskId={taskId} msgId={message.id} attachments={message.attachments} />
            </div>
          )}
        </div>
      </div>
    )
  }

  // Note-to-inbox user message — show as a collapsible card (content can be very long)
  if (isUser && message.type === MessageType.NoteToInbox) {
    const [expanded, setExpanded] = useState(false)
    let noteTitle = ''
    try { noteTitle = JSON.parse(message.json_payload ?? '{}').note_title ?? '' } catch {}
    return (
      <div className="flex justify-start my-2 mx-3">
        <div className="max-w-[80%] rounded-xl border border-border/60 bg-muted/30 overflow-hidden">
          <button
            className="flex items-center gap-2 w-full px-3 py-2 text-left hover:bg-muted/50 transition-colors"
            onClick={() => setExpanded(e => !e)}
          >
            <FileText className="h-3.5 w-3.5 text-muted-foreground shrink-0" />
            <span className="text-xs font-medium text-foreground/80 flex-1 truncate">{noteTitle || 'Note'}</span>
            <span className="text-[10px] text-muted-foreground">{expanded ? 'Hide' : 'Show content'}</span>
          </button>
          {expanded && (
            <pre className="px-3 pb-3 text-[11px] font-mono text-foreground/70 whitespace-pre-wrap break-words leading-relaxed border-t border-border/40 pt-2 max-h-64 overflow-y-auto">
              {message.body}
            </pre>
          )}
        </div>
      </div>
    )
  }

  // Intermediate agent message → compact activity row
  if (isAgent && message.type != null) {
    return <ActivityRow message={message} taskId={taskId} />
  }

  const time = new Date(message.created_at).toLocaleString([], {
    month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit',
  })

  function formatScheduleTime(timestamp: number): string {
    const date = new Date(timestamp)
    const now = new Date()
    const tomorrow = new Date(now)
    tomorrow.setDate(tomorrow.getDate() + 1)
    const timeStr = date.toLocaleString([], { hour: '2-digit', minute: '2-digit' })
    if (date.toDateString() === now.toDateString()) return `Today at ${timeStr}`
    if (date.toDateString() === tomorrow.toDateString()) return `Tomorrow at ${timeStr}`
    return date.toLocaleString([], { weekday: 'short', month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' })
  }

  const scheduledTime = message.scheduled_at ? formatScheduleTime(message.scheduled_at) : null

  // Final / regular message — full bubble
  return (
    <div className={cn(
      'rounded-xl border mb-3 overflow-hidden transition-shadow hover:shadow-sm',
      isUser ? 'border-primary/20 bg-primary/[0.04]' : 'border-border/60 bg-card'
    )}>
      <div className={cn(
        'flex items-center gap-2.5 px-4 py-2.5 border-b',
        isUser ? 'border-primary/10' : 'border-border/40'
      )}>
        <div className={cn(
          'w-7 h-7 rounded-full flex items-center justify-center shrink-0',
          isUser ? 'bg-primary/10 text-primary' : 'bg-muted text-muted-foreground'
        )}>
          {isUser ? <User className="h-3.5 w-3.5" /> : <Bot className="h-3.5 w-3.5" />}
        </div>
        <span className="text-sm font-semibold flex-1 text-foreground">
          {isUser ? 'You' : (agentName || 'Agent')}
        </span>
        {isScheduled && scheduledTime && (
          <span className="flex items-center gap-1.5">
            <span className="text-xs font-semibold uppercase tracking-wide bg-primary/10 text-primary border border-primary/30 px-1.5 py-0.5 rounded">
              Scheduled
            </span>
            <span className="flex items-center gap-1 text-xs text-muted-foreground">
              <Clock className="h-3 w-3" />
              {scheduledTime}
            </span>
          </span>
        )}
        {queued && !isScheduled && (
          <span
            className="text-xs font-semibold uppercase tracking-wide text-muted-foreground border border-border px-1.5 py-0.5 rounded"
            title="Not delivered to the agent yet"
          >
            Queued
          </span>
        )}
        <span className="text-xs text-muted-foreground">{time}</span>
        {isScheduled && onEdit && (
          <button onClick={() => onEdit(message)} className="ml-1 p-1 rounded text-muted-foreground hover:text-foreground hover:bg-muted transition-colors" title="Edit scheduled message">
            <Edit className="h-3.5 w-3.5" />
          </button>
        )}
        {isScheduled && onDelete && (
          <button onClick={() => onDelete(message.id)} className="ml-1 p-1 rounded text-muted-foreground hover:text-status-danger hover:bg-status-danger/10 transition-colors" title="Delete scheduled message">
            <Trash2 className="h-3.5 w-3.5" />
          </button>
        )}
        <button onClick={copyBody} className="ml-1 p-1 rounded text-muted-foreground hover:text-foreground hover:bg-muted transition-colors" title="Copy message">
          {copied ? <Check className="h-3.5 w-3.5 text-status-success" /> : <Copy className="h-3.5 w-3.5" />}
        </button>
        {onGrade && (
          <>
            <button
              onClick={() => onGrade(message.id, message.grade === 1 ? null : 1)}
              className={cn(
                'ml-1 p-1 rounded transition-colors',
                message.grade === 1
                  ? 'bg-status-success/10 text-status-success'
                  : 'text-muted-foreground hover:text-status-success hover:bg-status-success/10'
              )}
              title="Good"
            >
              <ThumbsUp className="h-3.5 w-3.5" />
            </button>
            <button
              onClick={() => onGrade(message.id, message.grade === 0 ? null : 0)}
              className={cn(
                'ml-1 p-1 rounded transition-colors',
                message.grade === 0
                  ? 'bg-status-danger/10 text-status-danger'
                  : 'text-muted-foreground hover:text-status-danger hover:bg-status-danger/10'
              )}
              title="Bad"
            >
              <ThumbsDown className="h-3.5 w-3.5" />
            </button>
          </>
        )}
      </div>
      <div className="px-4 py-3.5">
        {(() => {
          const formatted = isAgent && !showRaw ? formatBody(message.body) : null
          if (!formatted) {
            if (isAgent && !showRaw && message.body) {
              return <div className="select-text text-foreground/90"><MessageMarkdown content={message.body} /></div>
            }
            return (
              <div className={cn('text-sm leading-relaxed whitespace-pre-wrap select-text', isScheduled ? 'text-foreground/80' : 'text-foreground/90')}>
                {message.body}
              </div>
            )
          }
          return (
            <div className="space-y-2 text-sm select-text" data-structured-body>
              {formatted.headline && <p className="leading-relaxed text-foreground/90">{formatted.headline}</p>}
              <dl className="grid grid-cols-[minmax(7rem,auto)_1fr] gap-x-3 gap-y-1.5 text-xs">
                {formatted.rows.map((row, i) => (
                  <div key={i} className="contents">
                    <dt className="text-muted-foreground">{row.label}</dt>
                    <dd className="break-words whitespace-pre-wrap">{row.value}</dd>
                  </div>
                ))}
              </dl>
            </div>
          )
        })()}
        {isAgent && !!message.body && (
          <button type="button" className="mt-2 text-xs underline text-muted-foreground" onClick={() => setShowRaw((v) => !v)}>
            {showRaw ? 'Show formatted' : 'Show raw'}
          </button>
        )}
        {message.attachments?.length > 0 && taskId && (
          <div className="mt-3 pt-2.5 border-t border-border/30">
            <MessageAttachments taskId={taskId} msgId={message.id} attachments={message.attachments} />
          </div>
        )}
        {isAgent && message.transcript_key && taskId && (
          <div className="mt-3 pt-2.5 border-t border-border/30">
            <TranscriptButton taskId={taskId} msgId={message.id} />
          </div>
        )}
      </div>
    </div>
  )
}

function TaskThread({ teamId, plan, internalUserId }: { teamId: string; plan: 'free' | 'pro'; internalUserId: string | null }) {
  const { taskId } = useParams<{ taskId: string }>()
  const [task, setTask] = useState<Task | null>(null)
  const [messages, setMessages] = useState<Message[]>([])
  const [agents, setAgents] = useState<Agent[]>([])
  const [replyError, setReplyError] = useState('')
  const [reply, setReply] = useState('')
  const [sending, setSending] = useState(false)
  const replyAttach = useImageAttachments()
  const [showForward, setShowForward] = useState(false)
  const [forwardAgentId, setForwardAgentId] = useState('')
  const [forwardInstructions, setForwardInstructions] = useState('')
  const [forwarding, setForwarding] = useState(false)
  const [showSchedulePicker, setShowSchedulePicker] = useState(false)
  const [scheduledDate, setScheduledDate] = useState<Date | undefined>(undefined)
  const [editingMessage, setEditingMessage] = useState<Message | null>(null)
  const [taskGrade, setTaskGrade] = useState<number | null | undefined>(undefined)
  const pendingTaskGrade = useRef(false)
  const pendingMsgGrades = useRef<Set<string>>(new Set())
  const bottomRef = useRef<HTMLDivElement>(null)
  const replyFormRef = useRef<HTMLFormElement>(null)
  const nav = useNavigate()

  const load = useCallback(async () => {
    if (!taskId) return
    const [t, m, ad] = await Promise.all([
      api.tasks.get(taskId),
      api.messages.list(taskId),
      api.agents.list(teamId)
    ])
    setTask(t)
    if (!pendingTaskGrade.current) setTaskGrade(t.grade ?? null)
    setMessages(prev => {
      const incoming = m.messages ?? []
      if (pendingMsgGrades.current.size === 0) return incoming
      const prevMap = new Map(prev.map(p => [p.id, p]))
      return incoming.map(msg =>
        pendingMsgGrades.current.has(msg.id) ? { ...msg, grade: prevMap.get(msg.id)?.grade ?? msg.grade } : msg
      )
    })
    setAgents(ad.agents ?? [])
  }, [taskId, teamId])

  const agentMap = useMemo(() => Object.fromEntries(agents.map(a => [a.id, a])), [agents])

  function taskStatus(t: Task): string {
    if (t.status === 'pending') {
      const agent = agentMap[t.agent_id]
      if (agent && (agent.status === 'running' || agent.status === 'waiting_input')) return 'queued'
    }
    return t.status
  }

  function activeCloseStep(t: Task): string | undefined {
    if (t.status !== 'wrapping_up' || !t.close_steps?.length) return undefined
    const idx = t.close_steps_active_idx ?? 0
    return t.close_steps[idx] ?? t.close_steps[0]
  }

  useEffect(() => { load() }, [load])
  useEffect(() => { bottomRef.current?.scrollIntoView({ behavior: 'smooth' }) }, [messages.length])

  // Auto-poll while the task is active so messages appear without manual refresh
  // Pro users get 2s polling; free users get 5s
  const pollInterval = plan === 'pro' ? 2000 : 5000
  const taskActive = !!task && (!!task.graph || ['running', 'waiting_input', 'pending'].includes(task.status))
  useVisibleInterval(load, taskActive ? pollInterval : null)

  // Notify on every status transition (running, waiting_input, done, failed)
  const prevStatusRef = useRef<string | undefined>(undefined)
  useEffect(() => {
    if (!task) return
    const prev = prevStatusRef.current
    prevStatusRef.current = task.status
    if (!prev || prev === task.status) return
    const notif = STATUS_NOTIF[task.status]
    const agentName = agentMap[task.agent_id]?.name ?? 'Agent'
    if (notif) notify(notif.title(agentName), notif.body(task.subject), task.id)
  }, [task?.status, task?.subject, task?.id, agentMap])

  async function toggleSaveTokens() {
    if (!taskId || !task) return
    const current = task.settings?.save_tokens
    await api.tasks.updateSettings(taskId, {
      save_tokens: { enabled: !(current?.enabled ?? false), level: current?.level ?? 'full' },
    })
    load()
  }

  async function deleteTask() {
    if (!taskId || !confirm('Delete this task and all its messages?')) return
    await api.tasks.delete(taskId)
    trackEvent('task_deleted', { task_id: taskId });
    nav('/dashboard')
  }

  async function closeTask() {
    if (!taskId) return
    await api.tasks.close(taskId)
    trackEvent('task_closed', { task_id: taskId });
    nav('/dashboard')
  }

  async function gradeTask(grade: number | null) {
    if (!taskId) return
    pendingTaskGrade.current = true
    setTaskGrade(grade)
    await api.tasks.grade(taskId, grade)
    pendingTaskGrade.current = false
  }

  async function gradeMessage(msgId: string, grade: number | null) {
    if (!taskId) return
    pendingMsgGrades.current.add(msgId)
    setMessages(msgs => msgs.map(m => m.id === msgId ? { ...m, grade } : m))
    await api.messages.grade(taskId, msgId, grade)
    pendingMsgGrades.current.delete(msgId)
  }

  async function forwardToAgent() {
    if (!taskId || !forwardAgentId) return
    setForwarding(true)
    try {
      const { task_id } = await api.tasks.forward(taskId, forwardAgentId, forwardInstructions)
      trackEvent('task_forwarded', { from_task_id: taskId, to_agent_id: forwardAgentId, new_task_id: task_id });
      setShowForward(false)
      setForwardInstructions('')
      nav(`/dashboard/tasks/${task_id}`)
    } finally { setForwarding(false) }
  }

  async function handlePermissionOption(opt: string) {
    if (!taskId || sending) return
    setSending(true)
    try {
      await api.messages.create(taskId, opt)
      trackEvent('permission_option_selected', { task_id: taskId, option: opt })
      load()
    } finally { setSending(false) }
  }

  async function sendReply(e: React.FormEvent) {
    e.preventDefault()
    if (!taskId || !reply.trim()) return
    setSending(true)
    setReplyError('')
    try {
      let scheduledAt: number | undefined
      if (!task?.graph?.can_reply && scheduledDate && scheduledDate.getTime() > Date.now()) {
        scheduledAt = scheduledDate.getTime()
      }
      await api.messages.create(taskId, reply, scheduledAt, task?.graph?.can_reply ? [] : replyAttach.files)
      trackEvent('message_sent', { task_id: taskId, role: 'user', scheduled: !!scheduledAt });
      setReply('')
      setShowSchedulePicker(false)
      setScheduledDate(undefined)
      replyAttach.clear()
      load()
    } catch (error) { setReplyError(error instanceof Error ? error.message : String(error)) } finally { setSending(false) }
  }

  async function deleteScheduledMessage(msgId: string) {
    if (!taskId || !confirm('Delete this scheduled message?')) return
    await api.messages.delete(taskId, msgId)
    trackEvent('scheduled_message_deleted', { task_id: taskId, msg_id: msgId });
    load()
  }

  function editScheduledMessage(msg: Message) {
    setEditingMessage(msg)
    setReply(msg.body)
    setShowSchedulePicker(true)
    if (msg.scheduled_at) {
      setScheduledDate(new Date(msg.scheduled_at))
    }
  }

  async function saveEditedMessage(e: React.FormEvent) {
    e.preventDefault()
    if (!taskId || !editingMessage || !reply.trim()) return
    setSending(true)
    try {
      let scheduledAt: number | undefined
      if (scheduledDate && scheduledDate.getTime() > Date.now()) {
        scheduledAt = scheduledDate.getTime()
      }
      await api.messages.update(taskId, editingMessage.id, reply, scheduledAt)
      trackEvent('scheduled_message_edited', { task_id: taskId, msg_id: editingMessage.id });
      setReply('')
      setEditingMessage(null)
      setShowSchedulePicker(false)
      setScheduledDate(undefined)
      load()
    } finally { setSending(false) }
  }

  const agentName = useMemo(() => {
    if (!task) return 'Agent'
    return agents.find(a => a.id === task.agent_id)?.name || 'Agent'
  }, [task, agents])

  // A scheduled reply pending delivery blocks the reply box (user must cancel it first).
  // When internalUserId is not yet loaded, match any pending scheduled user message as a
  // conservative fallback so the reply box never incorrectly shows during load.
  const pendingScheduledReply = useMemo(() => {
    const now = Date.now()
    return messages.find(
      m => m.role === 'user'
        && m.scheduled_at != null
        && m.scheduled_at > now
        && (!internalUserId || m.sender_id === internalUserId)
    ) ?? null
  }, [messages, internalUserId])

  // Options from the last pending permission_request — backward scan to avoid array copy.
  const permissionOptions = useMemo((): string[] | null => {
    for (let i = messages.length - 1; i >= 0; i--) {
      const m = messages[i]
      if (m.type === MessageType.PermissionRequest && m.interaction_status === 'pending') {
        try {
          const p = JSON.parse(m.json_payload ?? '')
          if (Array.isArray(p.options) && p.options.length > 0) return p.options as string[]
        } catch {}
        break
      }
    }
    return null
  }, [messages])

  // The newest agent message may ask the owner for approval (needs_input); it is answered with a form while the
  // task waits for input and nothing newer has been said.
  const approvalRequest = useMemo(() => {
    if (task?.status !== 'waiting_input' && !task?.graph?.can_reply) return null
    const last = messages[messages.length - 1]
    return last && last.role === 'agent' ? extractApprovalRequest(last.body) : null
  }, [messages, task?.status, task?.graph?.can_reply])
  const [freeText, setFreeText] = useState(false)

  // Open tasks take follow-ups at any time: while the agent works they are typed into its
  // session right away (or queued until its turn ends, depending on the CLI). Graph tasks
  // keep their own reply rules.
  const taskOpen = !!task && ['pending', 'running', 'waiting_input'].includes(task.status)
  const canCompose = !!task && (task.graph
    ? (task.status === 'waiting_input' && task.graph.can_manage) || !!task.graph.can_reply
    : taskOpen)

  // Live status line from the agent's hooks, shown in place of the reply it is writing.
  const liveStatus = useLiveStatus(task?.session_id, taskOpen && !task?.graph)
  const showWorking = !!task && !task.graph && taskOpen &&
    (task.status === 'running' || (!!liveStatus?.live && !!liveStatus.text))

  return (
    <div className="animate-fade-in w-full">

      {/* ── Gmail-style thread header ── */}
      <div className="flex items-start gap-2 mb-6 pb-5 border-b border-border/50">
        <Button
          variant="ghost" size="icon"
          onClick={() => nav('/dashboard')}
          className="shrink-0 mt-0.5 -ml-2"
        >
          <ArrowLeft className="h-4 w-4" />
        </Button>

        <div className="flex-1 min-w-0">
          <h1 className="text-xl sm:text-2xl font-bold tracking-tight leading-snug break-words">
            {task?.subject ?? '…'}
          </h1>
          <div className="flex items-center gap-2 mt-1 text-sm text-muted-foreground flex-wrap">
            {task && <StatusBadge status={taskStatus(task)} activeStep={activeCloseStep(task)} />}
            <span className="flex items-center gap-1">
              <Bot className="h-3.5 w-3.5" />
              {agentName}
            </span>
            <span>·</span>
            <span>{task ? relativeTime(task.created_at) : '…'}</span>
            {messages.length > 0 && (
              <>
                <span>·</span>
                <span>{messages.length} message{messages.length !== 1 ? 's' : ''}</span>
              </>
            )}
            {task && (
              <>
                <span>·</span>
                <button
                  onClick={toggleSaveTokens}
                  title="Toggle caveman token-saving mode"
                  aria-pressed={!!task.settings?.save_tokens?.enabled}
                  className={cn(
                    'cursor-pointer rounded border px-[7px] py-px text-[11px] leading-[1.6]',
                    task.settings?.save_tokens?.enabled
                      ? 'border-status-info/30 bg-status-info/10 text-status-info'
                      : 'text-muted-foreground'
                  )}
                >
                  Token saver {task.settings?.save_tokens?.enabled ? 'ON' : 'OFF'}
                </button>
              </>
            )}
          </div>
        </div>

        {/* Action buttons — right side */}
        <div className="flex items-center gap-1 shrink-0 flex-wrap justify-end">
          {task && ['done', 'waiting_input'].includes(task.status) && (
            <Dialog open={showForward} onOpenChange={setShowForward}>
              <DialogTrigger asChild>
                <Button variant="outline" size="sm" className="hidden sm:flex">
                  <Forward className="h-3.5 w-3.5 mr-1.5" />
                  Forward
                </Button>
              </DialogTrigger>
              <DialogTrigger asChild>
                <Button variant="outline" size="icon" className="sm:hidden h-8 w-8">
                  <Forward className="h-3.5 w-3.5" />
                </Button>
              </DialogTrigger>
              <DialogContent className="sm:max-w-[400px]">
                <DialogHeader>
                  <DialogTitle>Forward to agent</DialogTitle>
                  <DialogDescription>
                    Creates a new task with the full conversation history as context.
                  </DialogDescription>
                </DialogHeader>
                <div className="grid gap-4 py-4">
                  <div className="grid gap-2">
                    <Label>Select agent</Label>
                    <Select value={forwardAgentId} onValueChange={setForwardAgentId}>
                      <SelectTrigger>
                        <SelectValue placeholder="Choose an agent…" />
                      </SelectTrigger>
                      <SelectContent>
                        {agents.map(a => (
                          <SelectItem key={a.id} value={a.id}>{a.name}</SelectItem>
                        ))}
                      </SelectContent>
                    </Select>
                  </div>
                  <div className="grid gap-2">
                    <Label>Instructions (Optional)</Label>
                    <Textarea
                      placeholder="e.g. Summarize the previous thread, or Focus on the last message..."
                      value={forwardInstructions}
                      onChange={e => setForwardInstructions(e.target.value)}
                      rows={3}
                    />
                  </div>
                </div>
                <DialogFooter>
                  <Button variant="outline" onClick={() => setShowForward(false)}>Cancel</Button>
                  <Button onClick={forwardToAgent} disabled={!forwardAgentId || forwarding}>
                    {forwarding ? <Loader2 className="h-3.5 w-3.5 animate-spin mr-1" /> : null}
                    Forward →
                  </Button>
                </DialogFooter>
              </DialogContent>
            </Dialog>
          )}


          <Button variant="ghost" size="icon" onClick={deleteTask} className="h-8 w-8 hover:bg-status-danger/10 hover:text-status-danger">
            <Trash2 className="h-3.5 w-3.5" />
          </Button>
        </div>
      </div>

      {/* ── Live terminal — raw PTY output via xterm.js while task is running ── */}
      {task?.session_id && ['running', 'waiting_input'].includes(task.status) && (
        <LiveTerminalSection sessionId={task.session_id} tuiBlocked={!!task.tui_blocked} />
      )}

      {/* ── Messages — natural page scroll ── */}
      <div className="space-y-1 mb-4">
        {messages.map(m => (
          <MessageBubble
            key={m.id}
            message={m}
            agentName={agentName}
            taskId={taskId}
            onDelete={deleteScheduledMessage}
            onEdit={editScheduledMessage}
            onGrade={gradeMessage}
            queued={taskOpen && m.role === 'user' && m.type == null && m.delivered_at === null && (m.scheduled_at == null || m.scheduled_at <= Date.now())}
          />
        ))}
        {showWorking && <LiveStatusBubble agentName={agentName} text={liveStatus?.text ?? ''} />}

      </div>

      {/* ── Edit form for scheduled messages — only when agent is waiting for input ── */}
      {editingMessage && task?.status === 'waiting_input' && (
        <div className="border border-primary/20 rounded-xl overflow-hidden shadow-sm bg-background">
          <div className="px-4 py-2.5 border-b border-primary/10 flex items-center gap-2 bg-primary/[0.03]">
            <Clock className="h-3.5 w-3.5 text-primary" />
            <span className="text-xs font-semibold text-primary uppercase tracking-wider">
              Edit scheduled message
            </span>
          </div>
          <form ref={replyFormRef} onSubmit={saveEditedMessage}>
            <Textarea
              value={reply}
              onChange={e => setReply(e.target.value)}
              onKeyDown={e => { if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) saveEditedMessage(e as any) }}
              placeholder="Edit your message…"
              rows={4}
              className="border-0 rounded-none resize-none focus-visible:ring-0 text-sm px-4 py-3 bg-transparent"
            />
            <div className="px-4 py-3 border-t border-border/20">
              <DateTimePicker
                date={scheduledDate ?? (editingMessage.scheduled_at ? new Date(editingMessage.scheduled_at) : undefined)}
                setDate={setScheduledDate}
              />
            </div>
            <div className="flex items-center justify-end gap-2 px-4 py-2.5 border-t border-border/30 bg-muted/10">
              <Button
                type="button"
                variant="ghost"
                size="sm"
                onClick={() => {
                  setEditingMessage(null)
                  setReply('')
                  setShowSchedulePicker(false)
                  setScheduledDate(undefined)
                }}
              >
                Cancel
              </Button>
              <Button type="submit" disabled={sending || !reply.trim()} size="sm">
                {sending ? <Loader2 className="h-3.5 w-3.5 animate-spin mr-1.5" /> : null}
                Save
              </Button>
            </div>
          </form>
        </div>
      )}

      {/* ── Pending scheduled reply banner (blocks reply box) ── */}
      {pendingScheduledReply && !editingMessage && (
        <div className="border border-primary/20 rounded-xl overflow-hidden shadow-sm bg-primary/[0.03]">
          <div className="px-4 py-2.5 border-b border-primary/10 flex items-center gap-2">
            <Clock className="h-3.5 w-3.5 text-primary shrink-0" />
            <span className="text-xs font-semibold text-primary uppercase tracking-wider flex-1">
              Scheduled reply
            </span>
            <Badge variant="outline" className="text-xs bg-primary/5 text-primary border-primary/20">
              {pendingScheduledReply.scheduled_at
                ? new Date(pendingScheduledReply.scheduled_at).toLocaleString(undefined, {
                    month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit',
                  })
                : ''}
            </Badge>
          </div>
          <div className="px-4 py-3">
            <p className="text-sm text-foreground whitespace-pre-wrap line-clamp-3">
              {pendingScheduledReply.body}
            </p>
          </div>
          <div className="flex items-center gap-2 px-4 py-2.5 border-t border-primary/10 bg-primary/[0.02]">
            <span className="text-xs text-muted-foreground flex-1">
              Sends automatically at the scheduled time.
            </span>
            {task?.status === 'waiting_input' && (
              <Button
                type="button"
                variant="outline"
                size="sm"
                className="border-primary/30 text-primary hover:bg-primary/10"
                onClick={() => editScheduledMessage(pendingScheduledReply)}
              >
                <Edit className="h-3.5 w-3.5 mr-1.5" />
                Edit
              </Button>
            )}
            <Button
              type="button"
              variant="outline"
              size="sm"
              className="border-status-danger/40 text-status-danger hover:bg-status-danger/10"
              onClick={() => deleteScheduledMessage(pendingScheduledReply.id)}
            >
              <Trash2 className="h-3.5 w-3.5 mr-1.5" />
              Cancel
            </Button>
          </div>
        </div>
      )}

      {task?.graph && taskId && <GraphInboxPanel taskId={taskId} context={task.graph} interval={pollInterval} onChange={() => { void load() }} />}
      {approvalRequest && !freeText && taskId && !pendingScheduledReply && !editingMessage && (task?.graph ? task.graph.can_reply : task?.status === 'waiting_input') && (
        <ApprovalForm
          request={approvalRequest}
          maxReplyLength={task?.graph ? 3999 : undefined}
          onFreeText={() => setFreeText(true)}
          onSubmit={async (text) => {
            await api.messages.create(taskId, text, undefined, [])
            trackEvent('approval_sent', { task_id: taskId })
            load()
          }}
        />
      )}
      {/* ── Reply box when agent is waiting for input ── */}
      {task && !(approvalRequest && !freeText) && canCompose && !editingMessage && (
        <div className={cn('border rounded-xl overflow-hidden shadow-sm bg-background', permissionOptions ? 'border-status-warning/35' : 'border-border/60')}>
          <div className={cn('px-4 py-2.5 border-b flex items-center gap-2', permissionOptions ? 'border-status-warning/25' : 'border-border/40')}>
            {permissionOptions ? (
              <>
                <ShieldAlert className="h-3.5 w-3.5 text-status-warning" />
                <span className="text-xs font-semibold text-status-warning uppercase tracking-wider">Permission Required</span>
              </>
            ) : (
              <>
                <span className="text-xs font-semibold text-muted-foreground uppercase tracking-wider">
                  {task.status === 'waiting_input' || task.graph ? 'Reply' : 'Follow-up'}
                </span>
                <span className="text-xs text-muted-foreground">
                  to {agentName}{task.status !== 'waiting_input' && !task.graph ? ' · delivered while it works' : ''}
                </span>
              </>
            )}
          </div>
          {permissionOptions && (
            <div className="px-4 py-3 border-b border-status-warning/20 space-y-1">
              {permissionOptions.map((opt, i) => (
                <button
                  key={opt}
                  type="button"
                  onClick={() => handlePermissionOption(opt)}
                  className={cn(
                    'w-full flex items-center gap-2.5 px-3 py-1.5 rounded-md text-sm text-left transition-colors',
                    'hover:bg-status-warning/10 hover:text-foreground text-muted-foreground',
                  )}
                >
                  <span className="font-mono text-xs text-status-warning shrink-0">{i + 1}.</span>
                  <span>{opt}</span>
                </button>
              ))}
            </div>
          )}
          <form ref={replyFormRef} onSubmit={sendReply}>
            <Textarea
              maxLength={task.graph?.can_reply ? 3999 : undefined}
              value={reply}
              onChange={e => setReply(e.target.value)}
              onKeyDown={e => { if (e.key === 'Enter' && (e.metaKey || e.ctrlKey)) sendReply(e as any) }}
              onDrop={task.graph?.can_reply ? undefined : replyAttach.onDrop}
              onDragOver={task.graph?.can_reply ? undefined : replyAttach.onDragOver}
              onPaste={task.graph?.can_reply ? undefined : replyAttach.onPaste}
              placeholder={task.status === 'waiting_input' || task.graph
                ? 'Write your reply… (drag, paste, or attach up to 3 images)'
                : 'Send a follow-up — add context, correct course, or ask for more…'}
              rows={4}
              className="border-0 rounded-none resize-none focus-visible:ring-0 text-sm px-4 py-3 bg-transparent"
            />
            {replyError && <p role="alert" className="px-4 pb-2 text-sm text-status-danger">{replyError}</p>}
            {!task.graph?.can_reply && <ImageAttachmentPicker attach={replyAttach} className="px-4 pb-2" />}
            {!task.graph?.can_reply && showSchedulePicker && (
              <div className="px-4 py-3 border-t border-border/20">
                <DateTimePicker date={scheduledDate} setDate={setScheduledDate} />
              </div>
            )}
            <div className="flex items-center justify-between px-4 py-2.5 border-t border-border/30 bg-muted/10">
              {!task.graph?.can_reply && <Button
                type="button"
                variant="ghost"
                size="sm"
                className="text-muted-foreground"
                onClick={() => setShowSchedulePicker(!showSchedulePicker)}
              >
                <Clock className="h-3.5 w-3.5 mr-1.5" />
                {showSchedulePicker ? 'Cancel schedule' : 'Schedule'}
              </Button>}
              <div className="flex items-center gap-2">
                <span className="text-xs text-muted-foreground hidden sm:block">⌘ Enter to send</span>
                <Button type="submit" disabled={sending || !reply.trim()} size="sm">
                  {sending ? <Loader2 className="h-3.5 w-3.5 animate-spin mr-1.5" /> : null}
                  {scheduledDate ? 'Schedule' : 'Send'}
                </Button>
              </div>
            </div>
          </form>
        </div>
      )}


      {/* ── Close steps progress (shown while session is closing) ── */}
      {task?.status === 'wrapping_up' && task.close_steps?.length ? (
        <div style={{ padding: '0 0 8px' }}>
          <CloseStepsProgress
            steps={task.close_steps}
            activeIdx={task.close_steps_active_idx ?? 0}
          />
        </div>
      ) : null}

      {/* ── Sticky action bar ── */}
      {task && (
        <div className="sticky bottom-0">
          <div className="h-6 bg-gradient-to-t from-background to-transparent pointer-events-none" />
          <div className="pb-2 flex items-center gap-2 bg-background">
          {!['done', 'failed', 'cancelled'].includes(task.status) && (
            task.status === 'wrapping_up' ? (
              <Button size="sm" disabled className="bg-status-success/10 text-status-success shadow-sm opacity-80 cursor-not-allowed">
                <Loader2 className="h-3.5 w-3.5 mr-1.5 animate-spin" />
                {activeCloseStep(task) ? `Wrapping up ${activeCloseStep(task)}` : 'Wrapping up…'}
              </Button>
            ) : (
              <AlertDialog>
                <AlertDialogTrigger asChild>
                  <Button size="sm" className="bg-status-success/10 text-status-success hover:bg-status-success/15 shadow-sm">
                    <CheckCircle className="h-3.5 w-3.5 mr-1.5" />
                    Close Session
                  </Button>
                </AlertDialogTrigger>
                <AlertDialogContent>
                  <AlertDialogHeader>
                    <AlertDialogTitle>Close Session?</AlertDialogTitle>
                    <AlertDialogDescription>
                      This will mark the task as done. You can always follow up later if needed.
                    </AlertDialogDescription>
                  </AlertDialogHeader>
                  <AlertDialogFooter>
                    <AlertDialogCancel>Keep open</AlertDialogCancel>
                    <AlertDialogAction onClick={closeTask} className="bg-status-success/10 text-status-success hover:bg-status-success/15">
                      Close Session
                    </AlertDialogAction>
                  </AlertDialogFooter>
                </AlertDialogContent>
              </AlertDialog>
            )
          )}
          <div className={cn(
            'flex items-center gap-1',
            !['done', 'failed', 'cancelled'].includes(task.status) && 'ml-2 pl-2 border-l border-border/40'
          )}>
            <button
              onClick={() => gradeTask(taskGrade === 1 ? null : 1)}
              className={cn(
                'p-1 rounded transition-colors',
                taskGrade === 1
                  ? 'bg-status-success/10 text-status-success'
                  : 'text-muted-foreground hover:text-status-success hover:bg-status-success/10'
              )}
              title="Good task"
            >
              <ThumbsUp className="h-3.5 w-3.5" />
            </button>
            <button
              onClick={() => gradeTask(taskGrade === 0 ? null : 0)}
              className={cn(
                'p-1 rounded transition-colors',
                taskGrade === 0
                  ? 'bg-status-danger/10 text-status-danger'
                  : 'text-muted-foreground hover:text-status-danger hover:bg-status-danger/10'
              )}
              title="Bad task"
            >
              <ThumbsDown className="h-3.5 w-3.5" />
            </button>
          </div>
          </div>
        </div>
      )}

      <div ref={bottomRef} className="h-6" />
    </div>
  )
}

function AgentsView({ teamId, isMaintainer, plan }: { teamId: string; isMaintainer: boolean; plan: 'free' | 'pro' }) {
  const [agents, setAgents] = useState<Agent[]>([])
  const [name, setName] = useState('')
  const [creating, setCreating] = useState(false)
  const [newToken, setNewToken] = useState<{ agentId: string; token: string; agentName: string } | null>(null)
  const [isLoading, setIsLoading] = useState(true)
  const [activeTab, setActiveTab] = useState<'codex' | 'claude' | 'opencode' | 'pi'>('codex')
  const [editing, setEditing] = useState<{ agent: Agent; role: string; limit: string; unlimited: boolean } | null>(null)
  const [editError, setEditError] = useState('')
  const [saving, setSaving] = useState(false)
  const [showHowItWorks, setShowHowItWorks] = useState(false)
  const nav = useNavigate()

  const load = useCallback(async () => {
    setIsLoading(true)
    const d = await api.agents.list(teamId)
    setAgents(d.agents ?? [])
    setIsLoading(false)
  }, [teamId])

  useEffect(() => { load() }, [load])

  const atAgentLimit = plan === 'free' && agents.length >= 3

  async function createAgent(e: React.FormEvent) {
    e.preventDefault()
    if (atAgentLimit) return
    setCreating(true)
    try {
      await api.agents.create(teamId, { name })
      trackEvent('agent_created', { team_id: teamId, name });
      setName(''); load()
    } finally { setCreating(false) }
  }

  async function genToken(agentId: string, agentName: string) {
    const d = await api.agents.createToken(teamId, agentId, 'Default')
    trackEvent('agent_token_generated', { agent_id: agentId, team_id: teamId });
    setNewToken({ agentId, token: d.token, agentName })
  }

  async function resetAgent(agentId: string) {
    await api.agents.reset(teamId, agentId)
    trackEvent('agent_reset', { agent_id: agentId, team_id: teamId });
    load()
  }

  async function togglePause(agentId: string, currentlyPaused: boolean) {
    await api.agents.pause(teamId, agentId, !currentlyPaused)
    trackEvent(currentlyPaused ? 'agent_resumed' : 'agent_paused', { agent_id: agentId, team_id: teamId });
    load()
  }

  async function deleteAgent(agentId: string) {
    await api.agents.delete(teamId, agentId)
    trackEvent('agent_deleted', { agent_id: agentId, team_id: teamId });
    load()
  }

  function editAgent(agent: Agent) {
    setEditError('')
    setEditing({ agent, role: agent.role ?? '', limit: String(agent.max_parallel_tasks || 1), unlimited: agent.max_parallel_tasks === 0 })
  }

  async function saveAgent(event: React.FormEvent) {
    event.preventDefault()
    if (!editing || saving) return
    const { agent } = editing
    const limit = editing.unlimited ? 0 : Number(editing.limit)
    if (!editing.unlimited && (!Number.isSafeInteger(limit) || limit < 1)) {
      setEditError('Enter a positive whole number.')
      return
    }
    const changes: { role?: string; max_parallel_tasks?: number } = {}
    const role = editing.role.trim()
    if (role !== (agent.role ?? '')) changes.role = role
    if (limit !== (agent.max_parallel_tasks ?? 1)) changes.max_parallel_tasks = limit
    if (Object.keys(changes).length === 0) {
      setEditing(null)
      return
    }
    setSaving(true)
    setEditError('')
    try {
      await api.agents.update(teamId, agent.id, changes)
      setAgents(current => current.map(a => a.id === agent.id ? { ...a, ...changes } : a))
      if (changes.role !== undefined) trackEvent('agent_role_updated', { agent_id: agent.id, team_id: teamId })
      setEditing(null)
    } catch {
      setEditError('Could not save agent settings. Please try again.')
    } finally {
      setSaving(false)
    }
  }

  return (
    <div className="animate-fade-in">
      <Dialog open={!!editing} onOpenChange={open => { if (!open && !saving) setEditing(null) }}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Edit {editing?.agent.name}</DialogTitle>
            <DialogDescription>Update the agent’s role and how many tasks it can run at once.</DialogDescription>
          </DialogHeader>
          {editing && (
            <form className="space-y-4" onSubmit={saveAgent}>
              <div className="space-y-2">
                <Label htmlFor="agent-role">Role description</Label>
                <Textarea id="agent-role" value={editing.role} disabled={saving}
                  onChange={e => setEditing({ ...editing, role: e.target.value })}
                  placeholder="Describe this agent’s expertise or purpose." rows={4} />
              </div>
              <div className="space-y-2">
                <Label htmlFor="agent-limit">Maximum parallel tasks</Label>
                <Input id="agent-limit" type="number" min={1} step={1} required disabled={editing.unlimited || saving}
                  value={editing.limit} onChange={e => setEditing({ ...editing, limit: e.target.value })} />
                <label className="flex items-center gap-2 text-sm">
                  <input type="checkbox" checked={editing.unlimited} disabled={saving}
                    onChange={e => setEditing({ ...editing, unlimited: e.target.checked })} />
                  Unlimited
                </label>
                <p className="text-xs text-muted-foreground">Lowering the limit lets current tasks finish.</p>
              </div>
              {editError && <p role="alert" className="text-sm text-destructive">{editError}</p>}
              <DialogFooter>
                <Button type="button" variant="outline" disabled={saving} onClick={() => setEditing(null)}>Cancel</Button>
                <Button type="submit" disabled={saving}>
                  {saving && <Loader2 className="h-4 w-4 animate-spin mr-2" />}
                  Save
                </Button>
              </DialogFooter>
            </form>
          )}
        </DialogContent>
      </Dialog>

      <div className="flex items-center justify-between mb-6">
        <div className="flex items-center gap-1.5">
          <h2 className="text-2xl font-semibold">Agents</h2>
          <Button variant="ghost" size="icon" className="h-7 w-7 text-muted-foreground" onClick={() => load()} title="Refresh">
            <RefreshCw className="h-3.5 w-3.5" />
          </Button>
          <HowItWorksToggle show={showHowItWorks} onToggle={() => setShowHowItWorks(!showHowItWorks)} />
        </div>
        {plan === 'free' && (
          <div className="flex items-center gap-2">
            <span className="text-xs text-muted-foreground font-medium">{agents.length}/3 agents</span>
            <Badge 
              variant="secondary" 
              className="cursor-pointer hover:bg-secondary/80 transition-colors uppercase tracking-wider text-[10px] font-bold"
              onClick={() => { trackEvent('upgrade_clicked', { source: 'agents_tab' }); nav('/pricing'); }}
            >
              Upgrade
            </Badge>
          </div>
        )}
      </div>

      {showHowItWorks && (
        <HowItWorks title="Agent Connection Flow" icon={Bot} docsLink="/docs" className="mb-6" text="Agents connect to TaskSquad via periodic heartbeats, poll for assigned tasks, execute them using your configured CLI (Claude, Antigravity, OpenCode, or Codex), interact with you as needed, and save execution logs for transcript viewing.">
          <AgentWorkflow />
        </HowItWorks>
      )}

      <div className="flex flex-col gap-3 mb-8">
        {isLoading ? (
          <div className="space-y-2">
            {[1, 2].map(i => (
              <Card key={i} className="animate-pulse">
                <CardContent className="p-4">
                  <div className="h-4 bg-muted rounded w-1/4 mb-2"></div>
                  <div className="h-3 bg-muted rounded w-1/2"></div>
                </CardContent>
              </Card>
            ))}
          </div>
        ) : agents.length === 0 ? (
          <div className="py-12 text-center border-2 border-dashed rounded-lg bg-muted/30">
            <Bot className="h-10 w-10 mx-auto mb-3 text-muted-foreground" />
            <p className="text-muted-foreground">No agents yet. {isMaintainer && 'Create one to get started.'}</p>
          </div>
        ) : (
          <div className="grid gap-4 md:grid-cols-2 lg:grid-cols-3">
            {agents.map(a => (
              <Card key={a.id} className="group overflow-hidden border-2 hover:border-primary/50 transition-all">
                <CardHeader className="p-4 pb-2">
                  <div className="flex items-center justify-between">
                    <div className="flex items-center gap-2">
                      <div className={cn("h-2 w-2 rounded-full", a.status === 'active' ? "bg-green-500 animate-pulse" : "bg-muted-foreground")} />
                      <CardTitle className="text-base font-medium">{a.name}</CardTitle>
                      {!!a.reset_pending && (
                        <span className="text-xs font-medium text-blue-600 bg-blue-50 border border-blue-200 rounded px-1.5 py-0.5">Resetting…</span>
                      )}
                      {!a.reset_pending && !!a.paused && (
                        <span className="text-xs font-medium text-amber-600 bg-amber-50 border border-amber-200 rounded px-1.5 py-0.5">Paused</span>
                      )}
                    </div>
                    <StatusBadge status={a.status} />
                  </div>
                </CardHeader>
                <CardContent className="p-4 pt-0">
                  {a.role && <p className="text-sm text-muted-foreground mb-2 line-clamp-2">{a.role}</p>}
                  <div className="text-xs text-muted-foreground">
                    Parallel tasks · {a.max_parallel_tasks === 0 ? 'Unlimited' : a.max_parallel_tasks ?? 1}
                  </div>
                  <div className="text-xs text-muted-foreground font-mono truncate">ID: {a.id}</div>
                  <div className="text-xs text-muted-foreground">
                    Last seen: {a.last_seen ? new Date(a.last_seen).toLocaleString() : 'Never'}
                  </div>
                  <div className="flex items-center justify-between gap-2">
                    <div className="flex gap-2">
                      {isMaintainer && (
                        <Dialog>
                          <DialogTrigger asChild>
                            <Button variant="outline" size="sm">
                              <Key className="h-4 w-4 mr-1" />
                              Get Token
                            </Button>
                          </DialogTrigger>
                          <DialogContent>
                            <DialogHeader>
                              <DialogTitle>Generate connection token</DialogTitle>
                              <DialogDescription>
                                This will generate a new token for {a.name}. Any existing token for this agent will remain valid, but only one can be used at a time.
                              </DialogDescription>
                            </DialogHeader>
                            <DialogFooter>
                              <DialogTrigger asChild>
                                <Button onClick={() => genToken(a.id, a.name)}>Generate Token</Button>
                              </DialogTrigger>
                            </DialogFooter>
                          </DialogContent>
                        </Dialog>
                      )}
                    </div>
                    {isMaintainer && (
                      <div className="flex items-center gap-1 sm:opacity-0 sm:group-hover:opacity-100 sm:focus-within:opacity-100 transition-opacity">
                        <Button
                          variant="ghost"
                          size="icon"
                          className="h-8 w-8 text-muted-foreground hover:text-foreground"
                          title="Edit agent"
                          aria-label={`Edit ${a.name}`}
                          onClick={() => editAgent(a)}
                        >
                          <Edit className="h-4 w-4" />
                        </Button>
                        <AlertDialog>
                          <AlertDialogTrigger asChild>
                            <Button
                              variant="ghost"
                              size="icon"
                              className={cn("h-8 w-8", a.paused ? "text-amber-600 hover:text-amber-700" : "text-muted-foreground hover:text-foreground")}
                              title={a.paused ? "Resume pulling" : "Stop pulling"}
                            >
                              {a.paused ? <PlayCircle className="h-4 w-4" /> : <PauseCircle className="h-4 w-4" />}
                            </Button>
                          </AlertDialogTrigger>
                          <AlertDialogContent>
                            <AlertDialogHeader>
                              <AlertDialogTitle className="flex items-center gap-2">
                                {a.paused ? (
                                  <>Resume pulling for "{a.name}"?</>
                                ) : (
                                  <><AlertTriangle className="h-5 w-5 text-amber-500" /> Stop pulling for "{a.name}"?</>
                                )}
                              </AlertDialogTitle>
                              <AlertDialogDescription asChild>
                                {a.paused ? (
                                  <div>
                                    The agent will resume picking up new tasks on its next heartbeat.
                                  </div>
                                ) : (
                                  <div className="space-y-3">
                                    <p>
                                      The agent will stop picking up new tasks on its next heartbeat. Any task currently in progress will finish normally.
                                    </p>
                                    <div className="flex items-start gap-2 rounded-md border border-amber-200 bg-amber-50 p-3 text-sm text-amber-800">
                                      <AlertTriangle className="h-4 w-4 mt-0.5 shrink-0" />
                                      <span>
                                        To resume, you'll need physical access to the machine running this agent and use the <strong>Resume Pulling</strong> option in the systray icon — or click Resume here in the portal.
                                      </span>
                                    </div>
                                  </div>
                                )}
                              </AlertDialogDescription>
                            </AlertDialogHeader>
                            <AlertDialogFooter>
                              <AlertDialogCancel>Cancel</AlertDialogCancel>
                              <AlertDialogAction
                                onClick={() => togglePause(a.id, !!a.paused)}
                                className={a.paused ? '' : 'bg-amber-600 hover:bg-amber-700 text-white'}
                              >
                                {a.paused ? 'Resume Pulling' : 'Stop Pulling'}
                              </AlertDialogAction>
                            </AlertDialogFooter>
                          </AlertDialogContent>
                        </AlertDialog>
                        <AlertDialog>
                          <AlertDialogTrigger asChild>
                            <Button variant="ghost" size="icon" className="h-8 w-8 text-muted-foreground hover:text-foreground" title="Reset agent">
                              <RotateCcw className="h-4 w-4" />
                            </Button>
                          </AlertDialogTrigger>
                          <AlertDialogContent>
                            <AlertDialogHeader>
                              <AlertDialogTitle>Reset agent?</AlertDialogTitle>
                              <AlertDialogDescription>
                                Any in-progress tasks for "{a.name}" will be marked as done immediately. On its next heartbeat, the agent will kill all running tmux sessions and go idle, ready to pick up new tasks.
                              </AlertDialogDescription>
                            </AlertDialogHeader>
                            <AlertDialogFooter>
                              <AlertDialogCancel>Cancel</AlertDialogCancel>
                              <AlertDialogAction onClick={() => resetAgent(a.id)}>
                                Reset
                              </AlertDialogAction>
                            </AlertDialogFooter>
                          </AlertDialogContent>
                        </AlertDialog>
                        <AlertDialog>
                          <AlertDialogTrigger asChild>
                            <Button variant="ghost" size="icon" className="h-8 w-8 text-destructive hover:text-destructive hover:bg-destructive/10">
                              <Trash2 className="h-4 w-4" />
                            </Button>
                          </AlertDialogTrigger>
                          <AlertDialogContent>
                            <AlertDialogHeader>
                              <AlertDialogTitle>Delete agent?</AlertDialogTitle>
                              <AlertDialogDescription>
                                Are you sure you want to delete "{a.name}"? This will also delete all tasks and messages associated with this agent. This action cannot be undone.
                              </AlertDialogDescription>
                            </AlertDialogHeader>
                            <AlertDialogFooter>
                              <AlertDialogCancel>Cancel</AlertDialogCancel>
                              <AlertDialogAction
                                onClick={() => deleteAgent(a.id)}
                                className="bg-destructive text-destructive-foreground hover:bg-destructive/90"
                              >
                                Delete
                              </AlertDialogAction>
                            </AlertDialogFooter>
                          </AlertDialogContent>
                        </AlertDialog>
                      </div>
                    )}
                  </div>
                </CardContent>
              </Card>
            ))}
          </div>
        )}
      </div>

      {newToken && (() => {
        const config = activeTab === 'claude' 
          ? { cmd: 'claude --dangerously-skip-permissions', dir: '~/Projects/my-tasksquad-project' }
          : activeTab === 'pi'
          ? { cmd: 'pi', dir: '~/Projects/my-tasksquad-project' }
          : activeTab === 'opencode'
          ? { cmd: 'opencode', dir: '~/Projects/my-tasksquad-project' }
          : { cmd: 'codex --yolo', dir: '~/Projects/my-tasksquad-project' }
        
        const snippet = `[[agents]]
id       = "${newToken.agentId}"
name     = "${newToken.agentName}"
token    = "${newToken.token}"
command  = "${config.cmd}"
work_dir = "${config.dir}"`

        return (
          <Card className="border-green-500 bg-green-50 dark:bg-green-950 mb-6">
            <CardHeader>
              <CardTitle className="text-green-700 dark:text-green-400">Token generated</CardTitle>
              <CardDescription className="mb-4">Choose your agent and copy the config</CardDescription>
              <div className="flex flex-wrap bg-muted p-1 rounded-lg text-sm gap-1 w-fit">
                {([
                  { id: 'codex', label: 'Codex', activeClass: 'bg-green-600 text-white shadow-md' },
                  { id: 'claude', label: 'Claude', activeClass: 'bg-blue-600 text-white shadow-md' },
                  { id: 'opencode', label: 'OpenCode', activeClass: 'bg-orange-600 text-white shadow-md' },
                  { id: 'pi', label: 'PI', activeClass: 'bg-purple-600 text-white shadow-md' },
                ] as const).map(provider => (
                  <button
                    key={provider.id}
                    onClick={() => setActiveTab(provider.id)}
                    aria-pressed={activeTab === provider.id}
                    className={cn(
                      "px-4 py-1.5 rounded-md transition-all font-medium",
                      activeTab === provider.id ? provider.activeClass : "text-muted-foreground hover:text-foreground hover:bg-background/50"
                    )}
                  >
                    {provider.label}
                  </button>
                ))}
              </div>
            </CardHeader>
            <CardContent>
              <pre className="bg-background border rounded-md p-3 text-xs font-mono whitespace-pre overflow-x-auto">
                {snippet}
              </pre>
            </CardContent>
            <CardFooter className="gap-2">
              <Button onClick={() => { navigator.clipboard.writeText(snippet); setNewToken(null) }}>
                <Copy className="h-4 w-4 mr-1" />
                Copy config &amp; dismiss
              </Button>
              <Button variant="outline" onClick={() => setNewToken(null)}>
                Dismiss
              </Button>
            </CardFooter>
          </Card>
        )
      })()}

      {isMaintainer && (
        <>
          <Separator className="my-6" />
          <h3 className="text-lg font-semibold mb-4">Add agent</h3>
          <form onSubmit={createAgent} className="flex flex-col sm:flex-row gap-2 max-w-md">
            <Input
              id="agent-name"
              value={name}
              onChange={e => setName(e.target.value)}
              placeholder="Agent name (e.g. frontend-helper)"
              required
            />
            <Button type="submit" disabled={creating || atAgentLimit} className="w-full sm:w-fit shrink-0">
              {creating ? <Loader2 className="h-4 w-4 animate-spin mr-2" /> : <Plus className="h-4 w-4 mr-2" />}
              Create agent
            </Button>
          </form>
          {atAgentLimit && (
            <p className="text-xs text-muted-foreground mt-2">
              Free plan limit reached. <button onClick={() => { trackEvent('upgrade_clicked', { source: 'agents_create' }); nav('/pricing'); }} className="underline text-primary">Upgrade to Pro</button> for more agents.
            </p>
          )}
        </>
      )}
    </div>
  )
}


const FREE_MEMBER_LIMIT = 5

function MembersView({ teamId, currentTeam, plan, internalUserId }: { teamId: string; currentTeam: Team | undefined; plan: 'free' | 'pro'; internalUserId: string | null }) {
  const [members, setMembers] = useState<Member[]>([])
  const [isLoading, setIsLoading] = useState(true)
  const [email, setEmail] = useState('')
  const [newRole, setNewRole] = useState<'member' | 'maintainer'>('member')
  const [adding, setAdding] = useState(false)
  const [addError, setAddError] = useState('')
  const [showHowItWorks, setShowHowItWorks] = useState(false)
  const currentUserId = internalUserId || auth?.currentUser?.uid
  const nav = useNavigate()

  const isOwner = currentTeam?.role === 'owner'
  const atMemberLimit = plan === 'free' && members.length >= FREE_MEMBER_LIMIT

  const load = useCallback(async () => {
    setIsLoading(true)
    try {
      const d = await api.members.list(teamId)
      setMembers(d.members ?? [])
    } catch (err) {
      console.error('[MembersView] failed to load members:', err)
      setMembers([])
    } finally {
      setIsLoading(false)
    }
  }, [teamId])

  useEffect(() => { load() }, [load])

  async function addMember(e: React.FormEvent) {
    e.preventDefault()
    if (atMemberLimit) return
    setAdding(true)
    setAddError('')
    try {
      await api.members.add(teamId, email, newRole)
      trackEvent('member_added', { team_id: teamId, member_email: email, role: newRole });
      setEmail('')
      setNewRole('member')
      load()
    } catch (err: any) {
      setAddError(err?.error ?? 'Failed to add member')
    } finally { setAdding(false) }
  }

  async function changeRole(userId: string, role: 'member' | 'maintainer') {
    setAddError('')
    try {
      await api.members.updateRole(teamId, userId, role)
      trackEvent('member_role_changed', { team_id: teamId, member_id: userId, role })
    } catch (err: any) {
      setAddError(err?.error ?? 'Failed to change role')
    }
    load()
  }

  async function removeMember(userId: string) {
    const isSelf = userId === currentUserId
    await api.members.remove(teamId, userId)
    trackEvent(isSelf ? 'project_left' : 'member_removed', { team_id: teamId, member_id: userId });
    if (isSelf) {
      window.location.href = '/dashboard'
    } else {
      load()
    }
  }

  return (
    <div className="animate-fade-in">
      <div className="flex items-center justify-between mb-6">
        <div className="flex items-center gap-1.5">
          <h2 className="text-2xl font-semibold">Members</h2>
          <Button variant="ghost" size="icon" className="h-7 w-7 text-muted-foreground" onClick={() => load()} title="Refresh">
            <RefreshCw className="h-3.5 w-3.5" />
          </Button>
          <HowItWorksToggle show={showHowItWorks} onToggle={() => setShowHowItWorks(!showHowItWorks)} />
        </div>
        {plan === 'free' && (
          <div className="flex items-center gap-2">
            <span className="text-xs text-muted-foreground font-medium">{members.length}/{FREE_MEMBER_LIMIT} members</span>
            <Badge 
              variant="secondary" 
              className="cursor-pointer hover:bg-secondary/80 transition-colors uppercase tracking-wider text-[10px] font-bold"
              onClick={() => { trackEvent('upgrade_clicked', { source: 'members_tab' }); nav('/pricing'); }}
            >
              Upgrade
            </Badge>
          </div>
        )}
      </div>

      {showHowItWorks && (
        <HowItWorks title="Team Access & Roles" icon={Users} docsLink="/docs" className="mb-6" text="Invite team members by email. They join with a specific role (owner, maintainer, or viewer) that controls access to agents, tasks, and project settings.">
          <MemberWorkflow />
        </HowItWorks>
      )}

      <div className="flex flex-col gap-2 mb-8">
        {isLoading ? (
          <div className="space-y-2">
            {[1, 2, 3].map(i => (
              <Card key={i} className="animate-pulse">
                <CardContent className="p-3 sm:p-4 flex items-center gap-4">
                  <div className="h-10 w-10 rounded-full bg-muted shrink-0" />
                  <div className="flex-1 space-y-2">
                    <div className="h-4 bg-muted rounded w-1/4" />
                    <div className="h-3 bg-muted rounded w-1/3" />
                  </div>
                </CardContent>
              </Card>
            ))}
          </div>
        ) : (
          <div className="flex flex-col gap-2">
            {members.map(m => (
              <Card key={m.id} className="group border shadow-none hover:bg-accent/50 transition-colors">
                <CardContent className="p-3 sm:p-4 flex items-center gap-4">
                  <div className="h-10 w-10 rounded-full bg-primary/10 flex items-center justify-center text-primary font-bold shrink-0">
                    {((m.email || '')[0] || '?').toUpperCase()}
                  </div>
                  <div className="flex-1 min-w-0">
                    <div className="flex items-center gap-2">
                      <span className="font-medium truncate" title={m.email}>{m.email}</span>
                      {m.id === currentUserId && <Badge variant="secondary" className="text-[10px] h-4 px-1">You</Badge>}
                    </div>
                    <div className="flex items-center gap-2 text-xs text-muted-foreground mt-0.5">
                      {(isOwner && m.role !== 'owner') ? (
                        <select
                          aria-label={`Role for ${m.email}`}
                          className="h-6 rounded-md border bg-background px-1 text-xs capitalize"
                          value={m.role}
                          onChange={e => changeRole(m.id, e.target.value as 'member' | 'maintainer')}
                        >
                          <option value="member">Member</option>
                          <option value="maintainer">Maintainer</option>
                        </select>
                      ) : (
                        <span className="capitalize">{m.role}</span>
                      )}
                      <span>•</span>
                      <span>Joined {new Date(m.joined_at).toLocaleDateString()}</span>
                    </div>
                  </div>
                  <div className="shrink-0 flex items-center gap-2">
                    {(isOwner && m.id !== currentUserId && m.role !== 'maintainer') ? (
                      <AlertDialog>
                        <AlertDialogTrigger asChild>
                          <Button variant="ghost" size="icon" className="h-8 w-8 text-muted-foreground hover:text-destructive hover:bg-destructive/10 sm:opacity-0 sm:group-hover:opacity-100 transition-opacity">
                            <Trash2 className="h-4 w-4" />
                          </Button>
                        </AlertDialogTrigger>
                        <AlertDialogContent>
                          <AlertDialogHeader>
                            <AlertDialogTitle>Remove member?</AlertDialogTitle>
                            <AlertDialogDescription>
                              Remove {m.email} from this team?
                            </AlertDialogDescription>
                          </AlertDialogHeader>
                          <AlertDialogFooter>
                            <AlertDialogCancel>Cancel</AlertDialogCancel>
                            <AlertDialogAction
                              onClick={() => removeMember(m.id)}
                              className="bg-destructive text-destructive-foreground hover:bg-destructive/90"
                            >
                              Remove
                            </AlertDialogAction>
                          </AlertDialogFooter>
                        </AlertDialogContent>
                      </AlertDialog>
                    ) : (m.id === currentUserId && m.role !== 'owner') ? (
                      <AlertDialog>
                        <AlertDialogTrigger asChild>
                          <Button variant="ghost" size="sm" className="h-8 text-muted-foreground hover:text-destructive">
                            Leave
                          </Button>
                        </AlertDialogTrigger>
                        <AlertDialogContent>
                          <AlertDialogHeader>
                            <AlertDialogTitle>Leave Project?</AlertDialogTitle>
                            <AlertDialogDescription>
                              Are you sure you want to leave this project? You will no longer have access to it unless you are invited back.
                            </AlertDialogDescription>
                          </AlertDialogHeader>
                          <AlertDialogFooter>
                            <AlertDialogCancel>Cancel</AlertDialogCancel>
                            <AlertDialogAction
                              onClick={() => removeMember(m.id)}
                              className="bg-destructive text-destructive-foreground hover:bg-destructive/90"
                            >
                              Leave
                            </AlertDialogAction>
                          </AlertDialogFooter>
                        </AlertDialogContent>
                      </AlertDialog>
                    ) : null}
                  </div>
                </CardContent>
              </Card>
            ))}
          </div>
        )}
      </div>

      {isOwner && (
        <>
          <Separator className="my-6" />
          <h3 className="text-lg font-semibold mb-1">Add member</h3>
          <p className="text-sm text-muted-foreground mb-4">
            The user must already have a TaskSquad account.
          </p>
          <form onSubmit={addMember} className="flex flex-col sm:flex-row gap-2 max-w-lg">
            <Input
              id="member-email"
              type="email"
              value={email}
              onChange={e => setEmail(e.target.value)}
              placeholder="user@example.com"
              required
            />
            <select
              aria-label="Role"
              className="h-9 rounded-md border bg-background px-2 text-sm"
              value={newRole}
              onChange={e => setNewRole(e.target.value as 'member' | 'maintainer')}
            >
              <option value="member">Member</option>
              <option value="maintainer">Maintainer</option>
            </select>
            <Button type="submit" disabled={adding || atMemberLimit} className="w-full sm:w-fit shrink-0">
              {adding ? <Loader2 className="h-4 w-4 animate-spin mr-2" /> : <Plus className="h-4 w-4 mr-2" />}
              Add member
            </Button>
          </form>
          {addError && <p className="text-sm text-destructive mt-2">{addError}</p>}
          {atMemberLimit && (
            <p className="text-xs text-muted-foreground mt-2">
              Limit reached. <button onClick={() => { trackEvent('upgrade_clicked', { source: 'members_limit_text' }); nav('/pricing'); }} className="underline text-primary">Upgrade to Pro</button> for more members.
            </p>
          )}
        </>
      )}
    </div>
  )
}

export function SettingsView({ teamName, currentTeam, onDelete, onLeave, plan: _plan, isOwner, isMaintainer, onRefresh }: { teamName: string; currentTeam: Team | undefined; onDelete: () => Promise<void>; onLeave: () => Promise<void>; plan: 'free' | 'pro'; isOwner: boolean; isMaintainer: boolean; onRefresh: () => Promise<void> }) {
  const [confirmName, setConfirmName] = useState('')
  const [deleting, setDeleting] = useState(false)
  const [leaving, setLeaving] = useState(false)

  async function toggleLearnFromSession() {
    if (!currentTeam) return
    await api.teams.updateSettings(currentTeam.id, { learn_from_session: !currentTeam.learn_from_session })
    await onRefresh()
  }

  async function toggleMemoryEnabled() {
    if (!currentTeam) return
    await api.teams.updateSettings(currentTeam.id, { memory_enabled: !currentTeam.memory_enabled })
    await onRefresh()
  }

  return (
    <div className="animate-fade-in">
      <h2 className="text-2xl font-semibold mb-6">Settings</h2>
      <div className="max-w-md space-y-8">
        <div className="bg-muted/50 p-4 rounded-lg border flex flex-col gap-3">
          <div>
            <h3 className="text-sm font-semibold flex items-center gap-2">
              <FileText className="h-4 w-4" />
              Quick Start Guide
            </h3>
            <p className="text-xs text-muted-foreground mt-1">
              Need help setting up your AI agents? Check out our step-by-step guide.
            </p>
          </div>
          <Button 
            variant="outline" 
            size="sm" 
            className="w-full sm:w-auto"
            onClick={() => { trackEvent('howto_clicked', { source: 'settings_view' }); window.open('/howto', '_blank') }}
          >
            <ExternalLink className="mr-2 h-4 w-4" />
            Open How To Guide
          </Button>
        </div>

        <div>
          <div className="text-sm text-muted-foreground mb-1 font-medium">Project name</div>
          <div className="text-lg font-semibold">{teamName}</div>
        </div>

        {isMaintainer && (
          <div className="flex items-start justify-between gap-4 py-4 border-t">
            <div className="flex-1">
              <div className="flex items-center gap-2 text-sm font-semibold">
                <Brain className="h-4 w-4" />
                Learning from session
              </div>
              <p className="text-xs text-muted-foreground mt-1">
                When enabled, agents automatically review completed sessions and extract reusable skills for this project. Disable to skip skill extraction and close sessions immediately.
              </p>
            </div>
            <button
              role="switch"
              aria-checked={currentTeam?.learn_from_session ?? true}
              aria-label="Learning from session"
              onClick={toggleLearnFromSession}
              className={cn(
                "relative inline-flex h-5 w-9 shrink-0 cursor-pointer rounded-full border-2 border-transparent transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring mt-0.5",
                currentTeam?.learn_from_session ?? true ? "bg-primary" : "bg-muted-foreground/30"
              )}
            >
              <span className={cn(
                "pointer-events-none inline-block h-4 w-4 rounded-full bg-white shadow-sm transition-transform",
                currentTeam?.learn_from_session ?? true ? "translate-x-4" : "translate-x-0"
              )} />
            </button>
          </div>
        )}

        {isMaintainer && (
          <div className="flex items-start justify-between gap-4 py-4 border-t">
            <div className="flex-1">
              <div className="flex items-center gap-2 text-sm font-semibold">
                <Database className="h-4 w-4" />
                Memory
              </div>
              <p className="text-xs text-muted-foreground mt-1">
                When enabled, agents automatically extract and share project knowledge (decisions, conventions, architecture notes) across sessions. Disable to skip memory extraction.
              </p>
            </div>
            <button
              role="switch"
              aria-checked={currentTeam?.memory_enabled ?? true}
              aria-label="Memory"
              onClick={toggleMemoryEnabled}
              className={cn(
                "relative inline-flex h-5 w-9 shrink-0 cursor-pointer rounded-full border-2 border-transparent transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring mt-0.5",
                currentTeam?.memory_enabled ?? true ? "bg-primary" : "bg-muted-foreground/30"
              )}
            >
              <span className={cn(
                "pointer-events-none inline-block h-4 w-4 rounded-full bg-white shadow-sm transition-transform",
                currentTeam?.memory_enabled ?? true ? "translate-x-4" : "translate-x-0"
              )} />
            </button>
          </div>
        )}

        <Link to="/dashboard/settings/kill-switch" className="flex items-center justify-between gap-4 py-4 border-t group">
          <div className="flex-1">
            <div className="flex items-center gap-2 text-sm font-semibold group-hover:underline">
              <Power className="h-4 w-4" />
              Kill Switch
            </div>
            <p className="text-xs text-muted-foreground mt-1">
              Stop your agents' daemons remotely, by account, project or agent.
            </p>
          </div>
          <ChevronRight className="h-4 w-4 text-muted-foreground" />
        </Link>

        <Link to="/dashboard/settings/revoke-access" className="flex items-center justify-between gap-4 py-4 border-t group">
          <div className="flex-1">
            <div className="flex items-center gap-2 text-sm font-semibold group-hover:underline">
              <KeyRound className="h-4 w-4" />
              Revoke Access
            </div>
            <p className="text-xs text-muted-foreground mt-1">
              Make daemon and agent logins invalid until someone signs in again.
            </p>
          </div>
          <ChevronRight className="h-4 w-4 text-muted-foreground" />
        </Link>

        {!isOwner && (
          <div className="space-y-4 pt-4 border-t">
            <h3 className="text-lg font-semibold flex items-center gap-2">
              <LogOut className="h-5 w-5" />
              Leave this project
            </h3>
            <p className="text-sm text-muted-foreground">
              You will no longer have access to this project. You'll need to be invited back by an owner to regain access.
            </p>
            
            <AlertDialog>
              <AlertDialogTrigger asChild>
                <Button variant="outline" className="w-full sm:w-auto text-destructive border-destructive/20 hover:bg-destructive/10 hover:text-destructive">
                  Leave Project
                </Button>
              </AlertDialogTrigger>
              <AlertDialogContent>
                <AlertDialogHeader>
                  <AlertDialogTitle>Leave Project?</AlertDialogTitle>
                  <AlertDialogDescription>
                    Are you sure you want to leave <span className="font-bold text-foreground">"{teamName}"</span>?
                  </AlertDialogDescription>
                </AlertDialogHeader>
                <AlertDialogFooter>
                  <AlertDialogCancel>Cancel</AlertDialogCancel>
                  <AlertDialogAction
                    disabled={leaving}
                    onClick={async (e) => {
                      e.preventDefault()
                      setLeaving(true)
                      try {
                        await onLeave()
                      } catch (err) {
                        console.error('Failed to leave project:', err)
                        setLeaving(false)
                      }
                    }}
                    className="bg-destructive text-destructive-foreground hover:bg-destructive/90"
                  >
                    {leaving ? <Loader2 className="h-4 w-4 animate-spin" /> : 'Leave Project'}
                  </AlertDialogAction>
                </AlertDialogFooter>
              </AlertDialogContent>
            </AlertDialog>
          </div>
        )}

        {isOwner && (
          <div className="space-y-4 pt-4 border-t border-destructive/20">
            <h3 className="text-lg font-semibold text-destructive flex items-center gap-2">
              <Trash2 className="h-5 w-5" />
              Delete this project
            </h3>
            <p className="text-sm text-muted-foreground">
              Once you delete a project, there is no going back. All active agent sessions will be killed and all pending chats will be closed.
            </p>
            
            <AlertDialog>
              <AlertDialogTrigger asChild>
                <Button variant="destructive" className="w-full sm:w-auto">
                  Delete
                </Button>
              </AlertDialogTrigger>
              <AlertDialogContent className="sm:max-w-[450px]">
                <AlertDialogHeader>
                  <AlertDialogTitle className="text-destructive">Are you absolutely sure?</AlertDialogTitle>
                  <AlertDialogDescription className="space-y-4">
                    <p>
                      This action will mark the project <span className="font-bold text-foreground">"{teamName}"</span> as deactivated. 
                      It will no longer be visible to you or your team members.
                    </p>
                    <div className="bg-destructive/10 p-3 rounded-md text-destructive text-xs space-y-1">
                      <p className="font-bold">Important consequences:</p>
                      <ul className="list-disc list-inside space-y-0.5">
                        <li>All running agent sessions will be terminated immediately.</li>
                        <li>All pending tasks will be marked as failed.</li>
                        <li>The project will be hidden from your dashboard.</li>
                      </ul>
                    </div>
                    <div className="space-y-2 mt-4">
                      <Label htmlFor="confirm-team-name space-y-2" className="text-foreground">
                        Type <span className="font-bold select-none">{teamName}</span> to confirm:
                      </Label>
                      <Input
                        id="confirm-team-name"
                        value={confirmName}
                        onChange={e => setConfirmName(e.target.value)}
                        placeholder={teamName}
                        className="border-destructive/30 focus-visible:ring-destructive"
                        autoComplete="off"
                      />
                    </div>
                  </AlertDialogDescription>
                </AlertDialogHeader>
                <AlertDialogFooter>
                  <AlertDialogCancel onClick={() => setConfirmName('')}>Cancel</AlertDialogCancel>
                  <AlertDialogAction
                    disabled={confirmName !== teamName || deleting}
                    onClick={async (e) => {
                      e.preventDefault()
                      setDeleting(true)
                      try {
                        await onDelete()
                      } catch (err) {
                        console.error('Failed to deactivate project:', err)
                        setDeleting(false)
                      }
                    }}
                    className="bg-destructive text-destructive-foreground hover:bg-destructive/90 min-w-[100px]"
                  >
                    {deleting ? <Loader2 className="h-4 w-4 animate-spin" /> : 'Deactivate Project'}
                  </AlertDialogAction>
                </AlertDialogFooter>
              </AlertDialogContent>
            </AlertDialog>
          </div>
        )}
      </div>
    </div>
  )
}

function CreateTeam({ onCreated }: { onCreated: (name: string) => void }) {
  const [name, setName] = useState('')
  return (
    <div className="min-h-screen flex items-center justify-center">
      <Card className="w-[340px]">
        <CardHeader>
          <CardTitle>Create your first team</CardTitle>
        </CardHeader>
        <CardContent>
          <form onSubmit={e => { e.preventDefault(); onCreated(name) }}>
            <div className="grid gap-4">
              <div className="grid gap-2">
                <Label htmlFor="team-name">Team name</Label>
                <Input
                  id="team-name"
                  value={name}
                  onChange={e => setName(e.target.value)}
                  placeholder="My Team"
                  required
                />
              </div>
              <Button type="submit">Create team</Button>
            </div>
          </form>
        </CardContent>
      </Card>
    </div>
  )
}

const FREE_TEAM_LIMIT = 3

export default function Dashboard() {
  const { teamId, teamName, teams, isLoadingTeams, createTeam, switchTeam, refreshTeams } = useTeam()
  const location = useLocation()
  const nav = useNavigate()

  const [plan, setPlan] = useState<'free' | 'pro'>('free')
  const [internalUserId, setInternalUserId] = useState<string | null>(null)
  const [sidebarOpen, setSidebarOpen] = useState(false)
  const [showCreateTeam, setShowCreateTeam] = useState(false)
  const [newTeamName, setNewTeamName] = useState('')
  const [createTeamError, setCreateTeamError] = useState('')
  const [creatingTeam, setCreatingTeam] = useState(false)

  useEffect(() => {
    api.me().then(u => {
      setPlan(u.plan)
      setInternalUserId(u.id)
    }).catch(() => {})
    requestNotificationPermission().then(perm => {
      if (perm === 'granted') registerPushToken()
    }).catch(e => console.error('[dashboard] notification permission error:', e))
  }, [])

  function handleNav(path: string) {
    nav(path)
    setSidebarOpen(false)
  }

  const isAgents = location.pathname === '/dashboard/agents'
  const isMembers = location.pathname === '/dashboard/members'
  const isConveyors = location.pathname === '/dashboard/conveyor'
  const isSettings = location.pathname.startsWith('/dashboard/settings')
  const isGraph = location.pathname.startsWith('/dashboard/graphs')
  const isNotes = location.pathname.startsWith('/dashboard/notes')
  const isSkills = location.pathname.startsWith('/dashboard/skills')
  const isMemory = location.pathname.startsWith('/dashboard/memory')
  const isPlanner = location.pathname.startsWith('/dashboard/planner')
  const isSupervisor = location.pathname.startsWith('/dashboard/supervisor')
  const isPortals = location.pathname.startsWith('/dashboard/portals')
  const isAnalytics = location.pathname.startsWith('/dashboard/analytics')
  if (isLoadingTeams) return (
    <div className="flex h-screen items-center justify-center">
      <Loader2 className="h-6 w-6 animate-spin text-muted-foreground" />
    </div>
  )

  if (!teamId) return <CreateTeam onCreated={createTeam} />

  const atTeamLimit = plan === 'free' && teams.length >= FREE_TEAM_LIMIT

  async function handleCreateTeam(e: React.FormEvent) {
    e.preventDefault()
    if (atTeamLimit) {
      setCreateTeamError(`Free plan allows up to ${FREE_TEAM_LIMIT} projects. Upgrade to Pro for unlimited projects.`)
      return
    }
    setCreatingTeam(true)
    try {
      await createTeam(newTeamName)
      setNewTeamName('')
      setShowCreateTeam(false)
      setCreateTeamError('')
    } catch (err: any) {
      setCreateTeamError(err?.error ?? 'Failed to create project')
    } finally {
      setCreatingTeam(false)
    }
  }

  async function handleDeleteProject() {
    if (!teamId) return
    await api.teams.delete(teamId)
    trackEvent('project_deleted', { team_id: teamId });
    // Force reload to clear all states and re-fetch teams
    window.location.href = '/dashboard'
  }

  async function handleLeaveProject() {
    if (!teamId) return
    const id = internalUserId || auth?.currentUser?.uid
    if (!id) return
    await api.members.remove(teamId, id)
    trackEvent('project_left', { team_id: teamId, member_id: id });
    // Force reload to clear all states and re-fetch teams
    window.location.href = '/dashboard'
  }

  const currentTeam = teams.find(t => t.id === teamId)
  const isOwner = currentTeam?.role === 'owner'
  const isMaintainer = isOwner || currentTeam?.role === 'maintainer'

  return (
    <div className="flex h-screen overflow-hidden relative">
      {/* Mobile backdrop */}
      {sidebarOpen && (
        <div
          className="fixed inset-0 z-40 bg-black/50 md:hidden"
          onClick={() => setSidebarOpen(false)}
        />
      )}

      {/* Sidebar */}
      <aside className={[
        'flex flex-col border-r bg-background shrink-0',
        'fixed inset-y-0 left-0 z-50 w-64',
        'md:relative md:z-auto md:w-52',
        'transition-transform duration-200 ease-in-out',
        'pt-[env(safe-area-inset-top,0px)] pb-[env(safe-area-inset-bottom,0px)] md:pt-0 md:pb-0',
        sidebarOpen ? 'translate-x-0' : '-translate-x-full md:translate-x-0',
      ].join(' ')}>
        <div className="flex items-center gap-2 font-bold text-lg px-4 py-5">
          <img src="/tasksquad-dark.svg" alt="TaskSquad" className="h-5 w-5" />
          <span>TaskSquad</span>
          <button
            className="ml-auto rounded-md p-1 hover:bg-muted transition-colors md:hidden"
            onClick={() => setSidebarOpen(false)}
            aria-label="Close sidebar"
          >
            <X className="h-4 w-4" />
          </button>
        </div>
        <nav className="flex-1 px-2">
          <Button
            variant={!isGraph && !isAgents && !isSettings && !isMembers && !isNotes && !isConveyors && !isSkills && !isMemory && !isPlanner && !isSupervisor && !isPortals && !isAnalytics ? 'secondary' : 'ghost'}
            className="w-full justify-start mb-1"
            onClick={() => handleNav('/dashboard')}
          >
            <Inbox className="mr-2 h-4 w-4" />
            Inbox
          </Button>
          <Button
            variant={isPortals ? 'secondary' : 'ghost'}
            className="w-full justify-start mb-1"
            onClick={() => handleNav('/dashboard/portals')}
          >
            <Monitor className="mr-2 h-4 w-4" />
            Portals
          </Button>
          <Button
            variant={isNotes ? 'secondary' : 'ghost'}
            className="w-full justify-start mb-1"
            onClick={() => handleNav('/dashboard/notes')}
          >
            <FileText className="mr-2 h-4 w-4" />
            Notes
            </Button>
            <Button
              variant={isGraph ? 'secondary' : 'ghost'}
              className="w-full justify-start mb-1"
              onClick={() => handleNav('/dashboard/graphs')}
            >
              <Network className="mr-2 h-4 w-4" />
              Graph
            </Button>
            <Button
            variant={isConveyors ? 'secondary' : 'ghost'}
            className="w-full justify-start mb-1"
            onClick={() => handleNav('/dashboard/conveyor')}
            >
            <Repeat className="mr-2 h-4 w-4" />
            Conveyor
            </Button>
            <Button
            variant={isPlanner ? 'secondary' : 'ghost'}
            className="w-full justify-start mb-1"
            onClick={() => handleNav('/dashboard/planner')}
            >
            <Layers className="mr-2 h-4 w-4" />
            Planner
            </Button>
            <Button
            variant={isSupervisor ? 'secondary' : 'ghost'}
            className="w-full justify-start mb-1"
            onClick={() => handleNav('/dashboard/supervisor')}
            >
            <ShieldAlert className="mr-2 h-4 w-4" />
            Supervisor
            </Button>
            <Button
            variant={isSkills ? 'secondary' : 'ghost'}
            className="w-full justify-start mb-1"
            onClick={() => handleNav('/dashboard/skills')}
            >
            <BookOpen className="mr-2 h-4 w-4" />
            Skills & Sub-agents
            </Button>
            <Button
            variant={isMemory ? 'secondary' : 'ghost'}
            className="w-full justify-start mb-1"
            onClick={() => handleNav('/dashboard/memory')}
            >
            <Database className="mr-2 h-4 w-4" />
            Memory
            </Button>
            <Button
            variant={isAnalytics ? 'secondary' : 'ghost'}
            className="w-full justify-start mb-1"
            onClick={() => handleNav('/dashboard/analytics')}
            >
            <BarChart3 className="mr-2 h-4 w-4" />
            Analytics
            </Button>
<Button
            variant={isAgents ? 'secondary' : 'ghost'}            className="w-full justify-start mb-1"
            onClick={() => handleNav('/dashboard/agents')}
          >
            <Bot className="mr-2 h-4 w-4" />
            Agents
          </Button>
          <Button
            variant={isMembers ? 'secondary' : 'ghost'}
            className="w-full justify-start mb-1"
            onClick={() => handleNav('/dashboard/members')}
          >
            <Users className="mr-2 h-4 w-4" />
            Members
          </Button>
          <Button
            variant={isSettings ? 'secondary' : 'ghost'}
            className="w-full justify-start mb-1"
            onClick={() => handleNav('/dashboard/settings')}
          >
            <Settings className="mr-2 h-4 w-4" />
            Settings
          </Button>
        </nav>
        <div className="p-2 border-t space-y-1">
          {isLoadingTeams ? (
            <div className="px-2 py-2 text-sm text-muted-foreground">Loading...</div>
          ) : (
            <>
              <Select
                value={teamId}
                onValueChange={(value) => {
                  const team = teams.find(t => t.id === value)
                  if (team) switchTeam(team)
                }}
              >
                <SelectTrigger className="w-full">
                  <SelectValue placeholder="Select team" />
                </SelectTrigger>
                <SelectContent>
                  {teams.map(team => (
                    <SelectItem key={team.id} value={team.id}>
                      {team.name}
                    </SelectItem>
                  ))}
                </SelectContent>
              </Select>
              <Button
                variant="ghost"
                size="sm"
                className="w-full justify-start text-xs text-muted-foreground"
                onClick={() => { setCreateTeamError(''); setShowCreateTeam(true) }}
              >
                <Plus className="mr-1.5 h-3 w-3" />
                New project
              </Button>
            </>
          )}
        </div>
        <div className="px-4 pb-2">
          {plan === 'pro' ? (
            <Badge variant="default" className="text-xs">
              Pro
            </Badge>
          ) : (
            <button 
              onClick={() => { trackEvent('pricing_viewed', { from: 'sidebar_badge' }); nav('/pricing'); }}
              className="hover:opacity-80 transition-opacity"
            >
              <Badge variant="secondary" className="text-xs cursor-pointer hover:bg-secondary/80">
                Free plan
              </Badge>
            </button>
          )}
        </div>
        <div className="p-2">
          <Button variant="ghost" className="w-full justify-start text-muted-foreground" onClick={() => { trackEvent('docs_clicked', { source: 'dashboard_sidebar' }); nav('/docs') }}>
            <BookMarked className="mr-2 h-4 w-4" />
            Docs
          </Button>
          {!localGraphToken() && (
            <Button variant="ghost" className="w-full justify-start text-muted-foreground" onClick={() => { trackEvent('user_logged_out'); auth && signOut(auth); }}>
              <LogOut className="mr-2 h-4 w-4" />
              Sign out
            </Button>
          )}
        </div>
      </aside>

      {/* Main content */}
      <div className="flex flex-col flex-1 min-w-0 overflow-hidden">
        {/* Mobile top bar */}
        <div className="flex items-center gap-3 px-4 pt-[calc(0.75rem+env(safe-area-inset-top,0px))] pb-3 border-b bg-background md:hidden shrink-0">
          <button
            onClick={() => setSidebarOpen(true)}
            className="rounded-md p-1.5 hover:bg-muted transition-colors"
            aria-label="Open sidebar"
          >
            <Menu className="h-5 w-5" />
          </button>
          <img src="/tasksquad-dark.svg" alt="TaskSquad" className="h-5 w-5" />
          <span className="font-bold">TaskSquad</span>
        </div>
        <main className="flex-1 overflow-auto p-4 sm:p-8 pb-[calc(1rem+env(safe-area-inset-bottom,0px))]">
        <Routes>
          <Route path="/" element={<InboxView teamId={teamId} internalUserId={internalUserId} />} />
          <Route path="/tasks/:taskId" element={<TaskThread teamId={teamId} plan={plan} internalUserId={internalUserId} />} />
          <Route path="/notes" element={<Notes teamId={teamId} />} />
          <Route path="/notes/:noteId" element={<NoteDetail teamId={teamId} />} />
          <Route path="/portals/*" element={<Portals teamId={teamId} plan={plan} />} />
          <Route path="/conveyor" element={<Conveyors teamId={teamId} />} />
          <Route path="/graphs" element={<Graphs key={teamId} teamId={teamId} isMaintainer={isMaintainer} plan={plan} />} />
          <Route path="/graphs/:graphId" element={<Graphs key={teamId} teamId={teamId} isMaintainer={isMaintainer} plan={plan} />} />
          <Route path="/planner" element={<Planners teamId={teamId} />} />
          <Route path="/planner/:plannerId" element={<Planners teamId={teamId} />} />
          <Route path="/supervisor" element={<Supervisor teamId={teamId} />} />
          <Route path="/skills" element={<Skills teamId={teamId} />} />
          <Route path="/memory" element={<Memory teamId={teamId} currentTeam={currentTeam} />} />
          <Route path="/analytics" element={<Analytics teamId={teamId} />} />
          <Route path="/agents" element={<AgentsView teamId={teamId} isMaintainer={isMaintainer} plan={plan} />} />          <Route path="/members" element={<MembersView teamId={teamId} currentTeam={currentTeam} plan={plan} internalUserId={internalUserId} />} />
          <Route path="/settings/revoke-access" element={<RevokeAccess key={teamId} teamId={teamId} teamName={teamName} />} />
          <Route path="/settings/kill-switch" element={<KillSwitch key={teamId} teamId={teamId} teamName={teamName} />} />
          <Route path="/settings" element={<SettingsView teamName={teamName} currentTeam={currentTeam} onDelete={handleDeleteProject} onLeave={handleLeaveProject} plan={plan} isOwner={isOwner} isMaintainer={isMaintainer} onRefresh={refreshTeams} />} />
        </Routes>
      </main>
      </div>

      <Dialog open={showCreateTeam} onOpenChange={setShowCreateTeam}>
        <DialogContent className="sm:max-w-[400px]">
          <DialogHeader>
            <DialogTitle>New project</DialogTitle>
            <DialogDescription>Create a new team project.</DialogDescription>
          </DialogHeader>
          <form onSubmit={handleCreateTeam}>
            <div className="grid gap-4 py-4">
              <div className="grid gap-2">
                <Label htmlFor="new-team-name">Project name</Label>
                <Input
                  id="new-team-name"
                  value={newTeamName}
                  onChange={e => setNewTeamName(e.target.value)}
                  placeholder="My project"
                  required
                  autoFocus
                />
              </div>
              {createTeamError && (
                <p className="text-sm text-destructive">{createTeamError}</p>
              )}
            </div>
            <DialogFooter>
              <Button type="button" variant="outline" onClick={() => setShowCreateTeam(false)}>
                Cancel
              </Button>
              <Button type="submit" disabled={creatingTeam || atTeamLimit}>
                {creatingTeam ? '...' : 'Create'}
              </Button>
            </DialogFooter>
          </form>
        </DialogContent>
      </Dialog>
    </div>
  )
}
