import { strToU8, unzipSync, zipSync } from 'fflate'
import { describe, expect, it } from 'vitest'
import { fileSize, filesError, importSkill, unzipSkill, zipSkill, type SkillFile } from './skillFiles'

const SKILL = '---\nname: deploy\ndescription: "Ship: it"\n---\n# Deploy'
const text = (path: string, content = 'x'): SkillFile => ({ path, content, encoding: 'utf8', executable: false })
const entry = (path: string, content = 'x') => ({ path, data: strToU8(content) })

describe('importSkill', () => {
  it('finds the skill below any folder, reads frontmatter and skips hidden files', () => {
    expect(importSkill([
      entry('repo/skills/deploy/SKILL.md', SKILL),
      entry('repo/skills/deploy/scripts/run.sh', '#!/bin/sh'),
      entry('repo/skills/deploy/.DS_Store'),
      entry('repo/skills/deploy/.git/config'),
      entry('repo/README.md'),
    ])).toEqual({
      name: 'deploy', description: 'Ship: it', content: SKILL,
      files: [{ ...text('scripts/run.sh', '#!/bin/sh'), executable: true }],
    })
  })

  it('falls back to the folder name', () => {
    expect(importSkill([entry('my-skill/skill.md', '# Hi')]).name).toBe('my-skill')
  })

  it('rejects zero or several skills and unusable paths', () => {
    expect(() => importSkill([entry('a.txt')])).toThrow('No SKILL.md')
    expect(() => importSkill([entry('a/SKILL.md'), entry('b/SKILL.md')])).toThrow('more than one')
    expect(() => importSkill([entry('SKILL.md'), entry('my file.txt')])).toThrow('my file.txt')
  })
})

describe('zip', () => {
  it('round-trips text and binary files', () => {
    const binary: SkillFile = { path: 'assets/logo.bin', content: 'AP8=', encoding: 'base64', executable: false }
    const files = [binary, { ...text('scripts/run.sh', '#!/bin/sh\necho "é"'), executable: true }]
    const zip = zipSkill('deploy', SKILL, files)
    expect(Object.keys(unzipSync(zip)).every(p => p.startsWith('deploy/'))).toBe(true)
    expect(unzipSkill(zip)).toEqual({ name: 'deploy', description: 'Ship: it', content: SKILL, files })
    expect(fileSize(binary)).toBe(2)
  })

  it('refuses archives that inflate too far', () => {
    expect(() => unzipSkill(zipSync({ 'SKILL.md': new Uint8Array(5 * 1024 * 1024) }))).toThrow('too large')
  })
})

describe('filesError', () => {
  it('accepts a normal bundle', () => expect(filesError([text('scripts/a.py'), text('agents/openai.yaml')])).toBeNull())
  it.each([
    [[text('../x')]], [[text('.env')]], [[text('docs/SKILL.md')]], [[text('a'), text('A')]], [[text('a'), text('a/b')]],
    [[text('a', 'x'.repeat(1024 * 1024))]], [Array.from({ length: 101 }, (_, i) => text(`f${i}`))],
  ])('rejects a bad bundle (%#)', files => expect(filesError(files)).not.toBeNull())
})
