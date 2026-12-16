import { unzipSync, zipSync, strToU8, type Zippable } from 'fflate'
import { parse as parseYaml } from 'yaml'

// Files bundled with a skill next to SKILL.md, in the layout Claude and Codex share
// (agentskills.io). Limits and path rules mirror packages/worker/src/skill-files.ts.
export interface SkillFile {
  path: string
  content: string
  encoding: 'utf8' | 'base64'
  executable: boolean
}

export interface ImportedSkill {
  name: string
  description: string
  content: string
  files: SkillFile[]
}

export const MAX_FILES = 100
export const MAX_BYTES = 1024 * 1024
const SEGMENT = /^[A-Za-z0-9_][A-Za-z0-9._-]{0,99}$/

export function pathError(path: string): string | null {
  const segments = path.split('/')
  if (!path) return 'Enter a path.'
  if (segments[segments.length - 1].toLowerCase() === 'skill.md') return 'A skill has one SKILL.md, at the top.'
  if (path.length > 200 || segments.length > 8 || !segments.every(s => SEGMENT.test(s))) {
    return 'Use letters, digits, ".", "-" and "_", with "/" between folders. Names cannot start with a dot.'
  }
  return null
}

export function filesError(files: SkillFile[]): string | null {
  for (const f of files) {
    const error = pathError(f.path)
    if (error) return `${f.path || 'Unnamed file'}: ${error}`
  }
  const paths = new Set(files.map(f => f.path.toLowerCase()))
  if (paths.size !== files.length) return 'Two files have the same path.'
  for (const f of files) {
    const segments = f.path.toLowerCase().split('/')
    if (segments.some((_, i) => i > 0 && paths.has(segments.slice(0, i).join('/')))) return `${f.path} needs a folder where there is a file.`
  }
  if (files.length > MAX_FILES) return `A skill can have at most ${MAX_FILES} files.`
  if (new Blob([JSON.stringify(files)]).size > MAX_BYTES) return 'Skill files can total at most 1 MB.'
  return null
}

export function fileSize(f: SkillFile): number {
  return f.encoding === 'base64' ? atob(f.content).length : new Blob([f.content]).size
}

export function toSkillFile(path: string, data: Uint8Array): SkillFile {
  try {
    const content = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(data)
    if (!content.includes('\0')) return { path, content, encoding: 'utf8', executable: content.startsWith('#!') }
  } catch { /* not text */ }
  let binary = ''
  for (let i = 0; i < data.length; i += 0x8000) binary += String.fromCharCode(...data.subarray(i, i + 0x8000))
  return { path, content: btoa(binary), encoding: 'base64', executable: false }
}

// importSkill reads a skill folder, given as entries with paths relative to any parent.
export function importSkill(entries: { path: string; data: Uint8Array }[]): ImportedSkill {
  // Hidden files (.DS_Store, .git) and macOS zip metadata are never part of a skill.
  const visible = entries.filter(e => !e.path.split('/').some(s => s.startsWith('.') || s === '__MACOSX'))
  const manifests = visible.filter(e => /(^|\/)skill\.md$/i.test(e.path))
  if (manifests.length === 0) throw new Error('No SKILL.md found.')
  if (manifests.length > 1) throw new Error('Found more than one SKILL.md. Import one skill at a time.')

  const root = manifests[0].path.slice(0, -'SKILL.md'.length)
  const content = new TextDecoder().decode(manifests[0].data)
  const files = visible
    .filter(e => e !== manifests[0] && e.path.startsWith(root))
    .map(e => toSkillFile(e.path.slice(root.length), e.data))
    .sort((a, b) => (a.path < b.path ? -1 : 1))
  const error = filesError(files)
  if (error) throw new Error(error)

  const meta = frontmatter(content)
  return { name: meta.name || root.split('/').slice(-2)[0], description: meta.description, content, files }
}

export function unzipSkill(data: Uint8Array): ImportedSkill {
  // Check the declared sizes before inflating anything.
  let total = 0
  const unzipped = unzipSync(data, {
    filter: f => {
      total += f.originalSize
      if (total > 4 * MAX_BYTES) throw new Error('The archive is too large.')
      return !f.name.endsWith('/')
    },
  })
  return importSkill(Object.entries(unzipped).map(([path, bytes]) => ({ path, data: bytes })))
}

// zipSkill builds an archive with one top-level folder, as Claude and OpenAI accept.
export function zipSkill(name: string, content: string, files: SkillFile[]): Uint8Array {
  const entries: Zippable = { [`${name}/SKILL.md`]: strToU8(content) }
  for (const f of files) {
    const data = f.encoding === 'base64' ? Uint8Array.from(atob(f.content), c => c.charCodeAt(0)) : strToU8(f.content)
    entries[`${name}/${f.path}`] = [data, { os: 3, attrs: (f.executable ? 0o100755 : 0o100644) * 0x10000 }]
  }
  return zipSync(entries)
}

function frontmatter(content: string): { name: string; description: string } {
  const match = /^---\r?\n([\s\S]*?)\r?\n---/.exec(content)
  let meta: unknown
  try { meta = match && parseYaml(match[1]) } catch { /* the author can fix it in the form */ }
  const { name, description } = (meta ?? {}) as Record<string, unknown>
  return { name: typeof name === 'string' ? name : '', description: typeof description === 'string' ? description : '' }
}
