import { useState, useEffect } from 'react'
import { api, type Skill } from '../lib/api'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Textarea } from '@/components/ui/textarea'
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card'
import { Badge } from '@/components/ui/badge'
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
import { Loader2, BookOpen, Trash2, Edit, X, Save, Shield, Zap, User, Copy, Check, Download, Files } from 'lucide-react'
import { SkillFiles } from './SkillFiles'
import { SkillImport } from './SkillImport'
import { filesError, zipSkill, type SkillFile } from '../lib/skillFiles'
import { relativeTime } from '../lib/utils'

export function SkillCard({
  skill,
  members,
  onClick,
  onDelete,
  onToggleAutoInstall,
}: {
  skill: Skill
  members: Map<string, string>
  onClick: () => void
  onDelete: () => void
  onToggleAutoInstall: () => void
}) {
  const isProtected = !!skill.is_default
  const autoInstall = !!skill.auto_install
  const authorLabel = skill.agent_name
    ? skill.agent_name
    : skill.author_id !== null
      ? (members.get(skill.author_id) ?? skill.author_id.slice(0, 8))
      : (!isProtected ? 'Agent' : null)

  return (
    <Card className="cursor-pointer hover:border-primary/50 transition-all hover:shadow-sm group" onClick={onClick}>
      <CardHeader className="p-4 pb-2 flex-row items-start justify-between space-y-0">
        <div className="flex items-center gap-2 min-w-0 pr-2">
          <CardTitle className="text-base font-medium line-clamp-1 group-hover:text-primary transition-colors font-mono">
            {skill.name}
          </CardTitle>
          {isProtected && (
            <Badge variant="outline" className="shrink-0 text-xs gap-1">
              <Shield className="h-3 w-3" /> default
            </Badge>
          )}
        </div>
        <div className="flex items-center gap-0.5 opacity-0 group-hover:opacity-100 transition-opacity shrink-0" onClick={e => e.stopPropagation()}>
          <Button
            variant="ghost" size="icon"
            className={`h-7 w-7 ${autoInstall ? 'text-primary' : 'text-muted-foreground'} hover:bg-muted`}
            title={autoInstall ? 'Disable auto-install' : 'Enable auto-install'}
            onClick={onToggleAutoInstall}
            disabled={isProtected}
          >
            <Zap className="h-3.5 w-3.5" />
          </Button>
          {!isProtected && (
            <AlertDialog>
              <AlertDialogTrigger asChild>
                <Button variant="ghost" size="icon" className="h-7 w-7 text-muted-foreground hover:text-destructive hover:bg-destructive/10">
                  <Trash2 className="h-3.5 w-3.5" />
                </Button>
              </AlertDialogTrigger>
              <AlertDialogContent>
                <AlertDialogHeader>
                  <AlertDialogTitle>Delete Skill</AlertDialogTitle>
                  <AlertDialogDescription>Are you sure you want to delete "{skill.name}"? This action cannot be undone.</AlertDialogDescription>
                </AlertDialogHeader>
                <AlertDialogFooter>
                  <AlertDialogCancel>Cancel</AlertDialogCancel>
                  <AlertDialogAction onClick={onDelete} className="bg-destructive text-destructive-foreground hover:bg-destructive/90">Delete</AlertDialogAction>
                </AlertDialogFooter>
              </AlertDialogContent>
            </AlertDialog>
          )}
        </div>
      </CardHeader>
      <CardContent className="p-4 pt-0">
        {skill.description && <p className="text-sm text-muted-foreground line-clamp-2 mb-3">{skill.description}</p>}
        <div className="flex items-center justify-between gap-2 mt-auto text-xs text-muted-foreground">
          <span>{relativeTime(skill.updated_at)}</span>
          <div className="flex items-center gap-2">
            {!!skill.file_count && <span className="flex items-center gap-1"><Files className="h-3 w-3" /> {skill.file_count} {skill.file_count === 1 ? 'file' : 'files'}</span>}
            {authorLabel && <span className="flex items-center gap-1"><User className="h-3 w-3" /> {authorLabel}</span>}
            {autoInstall && <span className="flex items-center gap-1 text-primary"><Zap className="h-3 w-3" /> auto-install</span>}
          </div>
        </div>
      </CardContent>
    </Card>
  )
}

export function SkillDetail({
  skill,
  teamId,
  members,
  onClose,
  onSaved,
  onDeleted,
}: {
  skill: Skill
  teamId: string
  members: Map<string, string>
  onClose: () => void
  onSaved: () => void
  onDeleted: () => void
}) {
  const [editing, setEditing] = useState(false)
  const [name, setName] = useState(skill.name)
  const [description, setDescription] = useState(skill.description)
  const [content, setContent] = useState(skill.content ?? '')
  const [files, setFiles] = useState<SkillFile[]>([])
  const [saving, setSaving] = useState(false)
  const [saveError, setSaveError] = useState<string | null>(null)
  const [fullSkill, setFullSkill] = useState<Skill | null>(null)
  const [copied, setCopied] = useState(false)

  const isProtected = !!skill.is_default
  const authorLabel = skill.agent_name
    ? skill.agent_name
    : skill.author_id !== null
      ? (members.get(skill.author_id) ?? skill.author_id.slice(0, 8))
      : (!isProtected ? 'Agent' : null)

  function show(s: Skill) {
    setFullSkill(s)
    setName(s.name)
    setDescription(s.description)
    setContent(s.content ?? '')
    setFiles(s.files ?? [])
    setSaveError(null)
  }

  useEffect(() => {
    api.skills.get(teamId, skill.id).then(show).catch(() => {})
  }, [teamId, skill.id])

  const invalidFiles = filesError(files)

  function handleCancel() {
    if (fullSkill) show(fullSkill)
    setEditing(false)
  }

  function handleDownload() {
    if (!fullSkill) return
    const zip = zipSkill(fullSkill.name, fullSkill.content ?? '', fullSkill.files ?? [])
    const url = URL.createObjectURL(new Blob([zip as BlobPart], { type: 'application/zip' }))
    const link = document.createElement('a')
    link.href = url
    link.download = `${fullSkill.name}.zip`
    link.click()
    URL.revokeObjectURL(url)
  }

  async function handleSave() {
    setSaving(true)
    try {
      await api.skills.update(teamId, skill.id, { name, description, content, files })
      onSaved()
      setEditing(false)
      setFullSkill(s => s && { ...s, name, description, content, files })
      setSaveError(null)
    } catch (err) {
      setSaveError(err && typeof err === 'object' && 'error' in err ? String(err.error) : 'Failed to save skill')
    } finally {
      setSaving(false)
    }
  }

  return (
    <div className="flex flex-col h-full">
      <div className="flex items-center justify-between p-6 pb-4 border-b">
        <div className="flex items-center gap-2 min-w-0">
          <BookOpen className="h-5 w-5 text-muted-foreground shrink-0" />
          {editing
            ? <Input value={name} onChange={e => setName(e.target.value)} className="font-mono text-lg font-medium h-8" />
            : <h2 className="text-lg font-medium font-mono truncate">{fullSkill?.name ?? skill.name}</h2>
          }
          {isProtected && <Badge variant="outline" className="shrink-0 text-xs gap-1 ml-1"><Shield className="h-3 w-3" /> default</Badge>}
          {authorLabel && <Badge variant="secondary" className="shrink-0 text-xs gap-1 ml-1"><User className="h-3 w-3" /> {authorLabel}</Badge>}
        </div>
        <div className="flex items-center gap-1 shrink-0 ml-2">
          {!isProtected && !editing && fullSkill && <Button variant="ghost" size="icon" className="h-8 w-8" onClick={() => setEditing(true)}><Edit className="h-4 w-4" /></Button>}
          {editing && (
            <>
              <Button variant="ghost" size="sm" onClick={handleCancel}><X className="h-4 w-4 mr-1" /> Cancel</Button>
              <Button size="sm" onClick={handleSave} disabled={saving || !!invalidFiles}>
                {saving ? <Loader2 className="h-4 w-4 animate-spin mr-1" /> : <Save className="h-4 w-4 mr-1" />} Save
              </Button>
            </>
          )}
          {!isProtected && !editing && (
            <AlertDialog>
              <AlertDialogTrigger asChild>
                <Button variant="ghost" size="icon" className="h-8 w-8 text-muted-foreground hover:text-destructive hover:bg-destructive/10"><Trash2 className="h-4 w-4" /></Button>
              </AlertDialogTrigger>
              <AlertDialogContent>
                <AlertDialogHeader>
                  <AlertDialogTitle>Delete Skill</AlertDialogTitle>
                  <AlertDialogDescription>Are you sure you want to delete "{skill.name}"? This action cannot be undone.</AlertDialogDescription>
                </AlertDialogHeader>
                <AlertDialogFooter>
                  <AlertDialogCancel>Cancel</AlertDialogCancel>
                  <AlertDialogAction onClick={onDeleted} className="bg-destructive text-destructive-foreground hover:bg-destructive/90">Delete</AlertDialogAction>
                </AlertDialogFooter>
              </AlertDialogContent>
            </AlertDialog>
          )}
          {!editing && (
            <Button
              variant="ghost" size="icon" className="h-8 w-8 text-muted-foreground"
              onClick={() => {
                const text = content || (fullSkill?.content ?? '')
                if (text) {
                  navigator.clipboard.writeText(text).then(() => {
                    setCopied(true)
                    setTimeout(() => setCopied(false), 2000)
                  })
                }
              }}
              title="Copy content"
            >
              {copied ? <Check className="h-4 w-4 text-green-500" /> : <Copy className="h-4 w-4" />}
            </Button>
          )}
          {!editing && fullSkill && (
            <Button variant="ghost" size="icon" className="h-8 w-8 text-muted-foreground" onClick={handleDownload} title="Download as .zip" aria-label="Download as .zip">
              <Download className="h-4 w-4" />
            </Button>
          )}
          <Button variant="ghost" size="icon" className="h-8 w-8" onClick={onClose}><X className="h-4 w-4" /></Button>
        </div>
      </div>
      <div className="flex-1 overflow-auto p-6">
        {editing ? (
          <div className="flex flex-col gap-4">
            {(saveError ?? invalidFiles) && <p role="alert" className="text-sm text-destructive">{saveError ?? invalidFiles}</p>}
            {/* Replaces everything but the name; nothing is stored until Save. */}
            <SkillImport label="Have a new version?" verb="Replace from" onImport={s => {
              setDescription(s.description)
              setContent(s.content)
              setFiles(s.files)
            }} />
            <div>
              <label className="text-xs text-muted-foreground mb-1 block">Description</label>
              <Input value={description} onChange={e => setDescription(e.target.value)} placeholder="What does this skill do?" />
            </div>
            <div>
              <label className="text-xs text-muted-foreground mb-1 block">SKILL.md</label>
              <Textarea value={content} onChange={e => setContent(e.target.value)} className="font-mono text-sm min-h-[400px]" />
            </div>
            <SkillFiles files={files} onChange={setFiles} />
          </div>
        ) : (
          <>
            {description && <p className="text-sm text-muted-foreground mb-4">{description}</p>}
            {fullSkill === null
              ? <div className="flex items-center gap-2 text-muted-foreground text-sm"><Loader2 className="h-4 w-4 animate-spin" /> Loading content…</div>
              : <pre className="text-sm font-mono whitespace-pre-wrap bg-muted/50 rounded-md p-4 overflow-auto">{fullSkill.content ?? '(empty)'}</pre>
            }
            {files.length > 0 && <div className="mt-4"><SkillFiles files={files} /></div>}
            <div className="mt-4 text-xs text-muted-foreground">Last updated {relativeTime(skill.updated_at)}</div>
          </>
        )}
      </div>
    </div>
  )
}
