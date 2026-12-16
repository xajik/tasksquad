import { useRef, useState } from 'react'
import { ChevronRight, FileCode, FileText, Trash2, Upload } from 'lucide-react'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Textarea } from '@/components/ui/textarea'
import { fileSize, pathError, toSkillFile, type SkillFile } from '../lib/skillFiles'

function formatSize(bytes: number): string {
  return bytes < 1024 ? `${bytes} B` : `${(bytes / 1024).toFixed(1)} KB`
}

// A path that no file uses yet: scripts/script.sh, scripts/script-2.sh, …
function freePath(files: SkillFile[], path: string): string {
  const taken = new Set(files.map(f => f.path.toLowerCase()))
  const dot = path.lastIndexOf('.')
  let candidate = path
  for (let n = 2; taken.has(candidate.toLowerCase()); n++) candidate = `${path.slice(0, dot)}-${n}${path.slice(dot)}`
  return candidate
}

// Lists the files bundled with a skill. Without onChange it is read-only.
export function SkillFiles({ files, onChange }: { files: SkillFile[]; onChange?: (files: SkillFile[]) => void }) {
  const [open, setOpen] = useState<number | null>(null)
  const [uploadError, setUploadError] = useState<string | null>(null)
  const input = useRef<HTMLInputElement>(null)

  function add(file: SkillFile) {
    onChange?.([...files, { ...file, path: freePath(files, file.path) }])
    setOpen(files.length)
  }

  function patch(index: number, change: Partial<SkillFile>) {
    onChange?.(files.map((f, i) => (i === index ? { ...f, ...change } : f)))
  }

  async function upload(list: FileList) {
    setUploadError(null)
    try {
      const added = await Promise.all(Array.from(list).map(async f =>
        toSkillFile(f.name.replace(/[^A-Za-z0-9._-]+/g, '-'), new Uint8Array(await f.arrayBuffer()))))
      // Uploading a file again replaces it.
      const names = new Set(added.map(f => f.path.toLowerCase()))
      onChange?.([...files.filter(f => !names.has(f.path.toLowerCase())), ...added])
      setOpen(null)
    } catch {
      setUploadError('Could not read the selected files.')
    }
  }

  if (!onChange && files.length === 0) return null

  return (
    <section aria-label="Skill files">
      <div className="flex flex-wrap items-center justify-between gap-2 mb-1">
        <span className="text-xs text-muted-foreground">Files ({files.length})</span>
        {onChange && (
          <div className="flex gap-1">
            <Button type="button" variant="ghost" size="sm" className="h-7 text-xs"
              onClick={() => add({ path: 'scripts/script.sh', content: '#!/usr/bin/env bash\nset -euo pipefail\n', encoding: 'utf8', executable: true })}>
              <FileCode className="h-3.5 w-3.5 mr-1" /> Script
            </Button>
            <Button type="button" variant="ghost" size="sm" className="h-7 text-xs"
              onClick={() => add({ path: 'references/reference.md', content: '', encoding: 'utf8', executable: false })}>
              <FileText className="h-3.5 w-3.5 mr-1" /> Reference
            </Button>
            <Button type="button" variant="ghost" size="sm" className="h-7 text-xs" onClick={() => input.current?.click()}>
              <Upload className="h-3.5 w-3.5 mr-1" /> Upload
            </Button>
            <input ref={input} type="file" multiple hidden aria-label="Upload skill files"
              onChange={e => { if (e.target.files?.length) void upload(e.target.files); e.target.value = '' }} />
          </div>
        )}
      </div>
      {uploadError && <p className="text-xs text-destructive mb-1">{uploadError}</p>}
      {files.length === 0 ? (
        <p className="text-xs text-muted-foreground rounded-md border border-dashed p-3">
          Add scripts, reference docs or assets, then point to them from SKILL.md, e.g. <code className="font-mono">Run scripts/check.sh</code>.
        </p>
      ) : (
        <ul className="rounded-md border divide-y">
          {files.map((file, i) => {
            const error = onChange && pathError(file.path)
            return (
              <li key={i}>
                <div className="flex items-center gap-2 px-2 py-1.5 text-sm">
                  <button type="button" aria-expanded={open === i} onClick={() => setOpen(open === i ? null : i)}
                    className="flex min-w-0 flex-1 items-center gap-1.5 text-left hover:text-primary">
                    <ChevronRight className={`h-3.5 w-3.5 shrink-0 text-muted-foreground transition-transform ${open === i ? 'rotate-90' : ''}`} />
                    <span className={`truncate font-mono ${error ? 'text-destructive' : ''}`}>{file.path || 'Unnamed file'}</span>
                  </button>
                  {file.executable && <span className="shrink-0 text-xs text-muted-foreground">executable</span>}
                  <span className="shrink-0 text-xs text-muted-foreground">{formatSize(fileSize(file))}</span>
                  {onChange && (
                    <Button type="button" variant="ghost" size="icon" className="h-6 w-6 shrink-0 text-muted-foreground hover:text-destructive"
                      title={`Remove ${file.path}`} aria-label={`Remove ${file.path}`}
                      onClick={() => { onChange(files.filter((_, j) => j !== i)); setOpen(null) }}>
                      <Trash2 className="h-3.5 w-3.5" />
                    </Button>
                  )}
                </div>
                {open === i && (
                  <div className="flex flex-col gap-2 px-2 pb-2">
                    {onChange && (
                      <>
                        <Input value={file.path} onChange={e => patch(i, { path: e.target.value })} aria-label="File path" aria-invalid={!!error} className="h-8 font-mono text-sm" />
                        {error && <p className="text-xs text-destructive">{error}</p>}
                        <label className="flex w-fit items-center gap-2 text-xs text-muted-foreground">
                          <input type="checkbox" checked={file.executable} onChange={e => patch(i, { executable: e.target.checked })} />
                          Executable (can be run directly)
                        </label>
                      </>
                    )}
                    {file.encoding === 'base64' ? (
                      <p className="text-xs text-muted-foreground">Binary file. {onChange && 'Upload it again to replace it.'}</p>
                    ) : onChange ? (
                      <Textarea value={file.content} onChange={e => patch(i, { content: e.target.value })} aria-label={`Contents of ${file.path}`} spellCheck={false} className="min-h-[200px] font-mono text-sm" />
                    ) : (
                      <pre className="max-h-96 overflow-auto rounded-md bg-muted/50 p-3 font-mono text-sm whitespace-pre-wrap">{file.content || '(empty)'}</pre>
                    )}
                  </div>
                )}
              </li>
            )
          })}
        </ul>
      )}
    </section>
  )
}
