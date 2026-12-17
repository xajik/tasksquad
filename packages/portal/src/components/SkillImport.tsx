import { useRef, useState } from 'react'
import { FileArchive, FolderUp } from 'lucide-react'
import { Button } from '@/components/ui/button'
import { importSkill, unzipSkill, type ImportedSkill } from '../lib/skillFiles'

// Reads a whole skill from a folder or a .zip on the user's machine.
export function SkillImport({ label, verb, onImport }: { label: string; verb: string; onImport: (skill: ImportedSkill) => void }) {
  const [error, setError] = useState<string | null>(null)
  const folderInput = useRef<HTMLInputElement>(null)
  const zipInput = useRef<HTMLInputElement>(null)

  async function handle(read: () => Promise<ImportedSkill>) {
    setError(null)
    try {
      onImport(await read())
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Could not import the skill.')
    }
  }

  async function readFolder(list: File[]): Promise<ImportedSkill> {
    return importSkill(await Promise.all(list.map(async f => ({ path: f.webkitRelativePath || f.name, data: new Uint8Array(await f.arrayBuffer()) }))))
  }

  return (
    <div className="flex flex-wrap items-center gap-2 text-xs text-muted-foreground">
      <span>{label}</span>
      <Button type="button" variant="outline" size="sm" className="h-7 text-xs" onClick={() => folderInput.current?.click()}>
        <FolderUp className="h-3.5 w-3.5 mr-1" /> {verb} folder
      </Button>
      <Button type="button" variant="outline" size="sm" className="h-7 text-xs" onClick={() => zipInput.current?.click()}>
        <FileArchive className="h-3.5 w-3.5 mr-1" /> {verb} .zip
      </Button>
      {/* React has no typed prop for directory pickers. */}
      <input ref={folderInput} type="file" hidden aria-label={`${verb} skill folder`} {...{ webkitdirectory: '' }}
        onChange={e => { const list = Array.from(e.target.files ?? []); e.target.value = ''; if (list.length) void handle(() => readFolder(list)) }} />
      <input ref={zipInput} type="file" hidden accept=".zip,.skill" aria-label={`${verb} skill archive`}
        onChange={e => { const zip = e.target.files?.[0]; e.target.value = ''; if (zip) void handle(async () => unzipSkill(new Uint8Array(await zip.arrayBuffer()))) }} />
      {error && <span className="text-destructive" role="alert">{error}</span>}
    </div>
  )
}
