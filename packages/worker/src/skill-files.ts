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
