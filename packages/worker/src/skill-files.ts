import { unzipSync } from 'fflate'
import { parse as parseYaml } from 'yaml'
import { contentEtag } from './routes/helpers.js'

// Files bundled with a skill next to SKILL.md. The layout follows agentskills.io, which
// Claude and Codex share: scripts/, references/, assets/ or any other relative path.

export interface SkillFile {
  path: string
  content: string
  encoding: 'utf8' | 'base64'
  executable: boolean
}

export const MAX_SKILL_FILES = 100
// The whole bundle is stored in the skill's D1 row, which is capped at 2 MB.
export const MAX_SKILL_FILES_BYTES = 1024 * 1024

const SEGMENT = /^[A-Za-z0-9_][A-Za-z0-9._-]{0,99}$/

// Paths are joined to the skill directory on every synced machine. Same rule as
// validFilePath in the Go daemon and SkillFile.isSafe in tsq-core.
export function validSkillFilePath(path: unknown): path is string {
  if (typeof path !== 'string' || path.length > 200) return false
  const segments = path.split('/')
  return segments.length <= 8 && segments.every(s => SEGMENT.test(s)) && segments[segments.length - 1].toLowerCase() !== 'skill.md'
}

function validBase64(content: string): boolean {
  return content.length % 4 === 0 && /^[A-Za-z0-9+/]*={0,2}$/.test(content)
}

// parseSkillFiles validates a request's file list. It is a full snapshot, not a delta.
export function parseSkillFiles(input: unknown): { files: SkillFile[] } | { error: string } {
  if (!Array.isArray(input)) return { error: 'files must be an array' }
  if (input.length > MAX_SKILL_FILES) return { error: `A skill can have at most ${MAX_SKILL_FILES} files.` }

  const files: SkillFile[] = []
  for (const raw of input) {
    const item = (raw ?? {}) as Partial<SkillFile>
    if (!validSkillFilePath(item.path)) {
      return { error: `Invalid file path "${String(item.path).slice(0, 200)}". Use relative paths of letters, digits, ".", "-" and "_", at most 8 levels deep, and keep the only SKILL.md at the top.` }
    }
    if (typeof item.content !== 'string') return { error: `File "${item.path}" has no content.` }
    const encoding = item.encoding ?? 'utf8'
    if (encoding !== 'utf8' && encoding !== 'base64') return { error: `File "${item.path}" has an unknown encoding.` }
    if (encoding === 'base64' && !validBase64(item.content)) return { error: `File "${item.path}" is not valid base64.` }
    files.push({ path: item.path, content: item.content, encoding, executable: item.executable === true })
  }

  // macOS and Windows file systems ignore case, so paths must differ by more than that,
  // and no file may sit where another path needs a directory.
  const paths = new Set(files.map(f => f.path.toLowerCase()))
  if (paths.size !== files.length) return { error: 'Two files have the same path.' }
  for (const f of files) {
    const segments = f.path.toLowerCase().split('/')
    for (let i = 1; i < segments.length; i++) {
      if (paths.has(segments.slice(0, i).join('/'))) return { error: `"${f.path}" needs a folder where there is a file.` }
    }
  }

  files.sort((a, b) => (a.path < b.path ? -1 : 1))
  if (new TextEncoder().encode(JSON.stringify(files)).length > MAX_SKILL_FILES_BYTES) {
    return { error: 'Skill files can total at most 1 MB.' }
  }
  return { files }
}

// encodeSkillFiles returns the column values for a validated file list.
export async function encodeSkillFiles(files: SkillFile[]): Promise<{ json: string; etag: string }> {
  const json = JSON.stringify(files)
  return { json, etag: files.length ? await contentEtag(json) : '' }
}

// withFiles turns the stored JSON column of a skill row into an array for responses.
export function withFiles<T extends Record<string, unknown>>(row: T): T & { files: SkillFile[] } {
  return { ...row, files: JSON.parse((row.files as string | undefined) ?? '[]') as SkillFile[] }
}

export interface UnpackedSkill { name: string; description: string; content: string; files: SkillFile[] }

// unpackSkill reads a base64 .zip of one skill folder, as `tsq skill push <path>` sends it.
// Same rules as importSkill in packages/portal/src/lib/skillFiles.ts.
export function unpackSkill(archive: unknown): UnpackedSkill | { error: string } {
  if (typeof archive !== 'string' || !archive || !validBase64(archive)) return { error: 'archive must be a base64-encoded .zip file.' }
  let entries: [string, Uint8Array][]
  let total = 0
  try {
    entries = Object.entries(unzipSync(Uint8Array.from(atob(archive), c => c.charCodeAt(0)), {
      // Check the declared sizes before inflating anything. Hidden files (.DS_Store, .git)
      // and macOS zip metadata are never part of a skill.
      filter: f => {
        if (f.name.endsWith('/') || f.name.split('/').some(s => s.startsWith('.') && s !== '..' || s === '__MACOSX')) return false
        total += f.originalSize
        if (total > 4 * MAX_SKILL_FILES_BYTES) throw new Error('too large')
        return true
      },
    }))
  } catch {
    return { error: total > 4 * MAX_SKILL_FILES_BYTES ? 'The archive is too large. Skill files can total at most 1 MB.' : 'The archive is not a valid .zip file.' }
  }

  const manifests = entries.filter(([path]) => /(^|\/)skill\.md$/i.test(path))
  if (manifests.length === 0) return { error: 'No SKILL.md found in the archive.' }
  if (manifests.length > 1) return { error: 'Found more than one SKILL.md. Upload one skill at a time.' }
  const [manifestPath, manifest] = manifests[0]
  const root = manifestPath.slice(0, -'SKILL.md'.length)
  const outside = entries.find(([path]) => !path.startsWith(root))
  if (outside) return { error: `"${outside[0].slice(0, 200)}" is outside the folder that holds SKILL.md.` }

  const parsed = parseSkillFiles(entries.filter(([path]) => path !== manifestPath).map(([path, data]) => toSkillFile(path.slice(root.length), data)))
  if ('error' in parsed) return parsed
  const content = new TextDecoder().decode(manifest)
  const meta = frontmatter(content)
  return { name: meta.name || (root.split('/').slice(-2)[0] ?? ''), description: meta.description, content, files: parsed.files }
}

// Scripts that start with #! are executable: zip tools do not reliably keep the mode bit.
function toSkillFile(path: string, data: Uint8Array): SkillFile {
  try {
    const content = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(data)
    if (!content.includes('\0')) return { path, content, encoding: 'utf8', executable: content.startsWith('#!') }
  } catch { /* not text */ }
  let binary = ''
  for (let i = 0; i < data.length; i += 0x8000) binary += String.fromCharCode(...data.subarray(i, i + 0x8000))
  return { path, content: btoa(binary), encoding: 'base64', executable: false }
}

function frontmatter(content: string): { name: string; description: string } {
  const match = /^---\r?\n([\s\S]*?)\r?\n---/.exec(content)
  let meta: unknown
  try { meta = match && parseYaml(match[1]) } catch { /* the caller can pass the name */ }
  const { name, description } = (meta ?? {}) as Record<string, unknown>
  return { name: typeof name === 'string' ? name : '', description: typeof description === 'string' ? description : '' }
}
