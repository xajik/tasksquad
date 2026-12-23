import { afterAll, beforeAll, beforeEach, describe, expect, it } from 'vitest'
import { strToU8, zipSync } from 'fflate'
import { Miniflare } from 'miniflare'
import { readFileSync } from 'node:fs'
import * as skills from './skills.js'
import { contentEtag } from './helpers.js'
import { parseSkillFiles, unpackSkill, type SkillFile } from '../skill-files.js'
import type { AuthContext, DaemonContext, Env } from '../types.js'

const file = (path: string, content = 'x'): SkillFile => ({ path, content, encoding: 'utf8', executable: false })

describe('parseSkillFiles', () => {
  it('accepts nested paths and sorts them', () => {
    const parsed = parseSkillFiles([{ path: 'scripts/pkg/__init__.py', content: '' }, { path: 'agents/openai.yaml', content: 'a', executable: true }])
    expect(parsed).toEqual({ files: [
      { path: 'agents/openai.yaml', content: 'a', encoding: 'utf8', executable: true },
      { path: 'scripts/pkg/__init__.py', content: '', encoding: 'utf8', executable: false },
    ] })
  })

  it.each(['', '/etc/passwd', '../x', 'a/../b', 'a//b', 'a/', '.git/config', 'a\\b', 'SKILL.md', 'sub/skill.md', 'a\n', 'a/b/c/d/e/f/g/h/i', 'a'.repeat(101)])(
    'rejects path %j', path => expect(parseSkillFiles([file(path)])).toHaveProperty('error'))

  it.each([
    ['a non-array', {}],
    ['a null entry', [null]],
    ['missing content', [{ path: 'a' }]],
    ['an unknown encoding', [{ path: 'a', content: 'x', encoding: 'hex' }]],
    ['bad base64', [{ path: 'a', content: 'x', encoding: 'base64' }]],
    ['paths differing only by case', [file('a/B'), file('A/b')]],
    ['a file where a folder is needed', [file('a'), file('a/b')]],
    ['too many files', Array.from({ length: 101 }, (_, i) => file(`f${i}`))],
    ['more than 1 MB', [file('a', 'x'.repeat(1024 * 1024))]],
  ])('rejects %s', (_, input) => expect(parseSkillFiles(input)).toHaveProperty('error'))
})

const manifest = '---\nname: tsq-deploy\ndescription: Deploys\n---\nRun scripts/run.sh'
const zip = (entries: Record<string, string | Uint8Array>) =>
  btoa(String.fromCharCode(...zipSync(Object.fromEntries(Object.entries(entries).map(([k, v]) => [k, typeof v === 'string' ? strToU8(v) : v])))))

describe('unpackSkill', () => {
  it('reads nested, peer and binary files, with or without a top folder', () => {
    const entries = { 'SKILL.md': manifest, 'notes.md': 'n', 'scripts/lib/run.sh': '#!/bin/sh\n', 'assets/a.bin': new Uint8Array([0, 255]), '.DS_Store': 'x' }
    const skill = { name: 'tsq-deploy', description: 'Deploys', content: manifest, files: [
      { path: 'assets/a.bin', content: 'AP8=', encoding: 'base64', executable: false },
      file('notes.md', 'n'),
      { ...file('scripts/lib/run.sh', '#!/bin/sh\n'), executable: true },
    ] }
    expect(unpackSkill(zip(entries))).toEqual(skill)
    expect(unpackSkill(zip(Object.fromEntries(Object.entries(entries).map(([k, v]) => [`top/${k}`, v]))))).toEqual(skill)
  })

  it('reads the archive the Swift CLI writes (testZipWriter in tsq-core)', () => {
    expect(unpackSkill('UEsDBBQAAAgAAAAAIQALzw4bAQAAAAEAAAAIAAAAU0tJTEwubWRzUEsDBBQAAAgAAAAAIQCDFtyMAQAAAAEAAAADAAAAYS9ieFBLAQIUABQAAAgAAAAAIQALzw4bAQAAAAEAAAAIAAAAAAAAAAAAAAAAAAAAAABTS0lMTC5tZFBLAQIUABQAAAgAAAAAIQCDFtyMAQAAAAEAAAADAAAAAAAAAAAAAAAAACcAAABhL2JQSwUGAAAAAAIAAgBnAAAASQAAAAAA')).toMatchObject({ content: 's', files: [file('a/b')] })
  })

  it.each([
    ['not base64', '%%%'], ['not a zip', btoa('hello')], ['no SKILL.md', zip({ 'a.md': 'x' })],
    ['two skills', zip({ 'a/SKILL.md': 'x', 'b/SKILL.md': 'x' })],
    ['a file outside the folder', zip({ 'a/SKILL.md': 'x', 'b/c': 'x' })],
    ['a path that escapes', zip({ 'SKILL.md': 'x', '../evil': 'x' })],
    ['too much data', zip({ 'SKILL.md': 'x', big: new Uint8Array(5 * 1024 * 1024) })],
  ])('rejects %s', (_, archive) => expect(unpackSkill(archive)).toHaveProperty('error'))
})

describe('skill files in D1', () => {
  let mf: Miniflare
  let env: Env
  const auth: AuthContext = { uid: 'u', email: 'u@example.com', userId: 'u1', plan: 'free', signedInAt: 0 }
  const daemon: DaemonContext = { teamId: 't1', agentId: 'a1', userId: 'u1', tokenId: '' }
  const call = (path: string, method = 'GET', body?: unknown, headers?: Record<string, string>) =>
    new Request(`https://api.example.com${path}`, { method, headers, body: body === undefined ? undefined : JSON.stringify(body) })
  const read = async (id: string) =>
    (await skills.get(call(`/teams/t1/skills/${id}`), env, {}, auth)).json() as Promise<{ version: number; content: string; etag: string; files_etag: string; files: SkillFile[] }>
  const create = async (body: unknown) => {
    const res = await skills.create(call('/teams/t1/skills', 'POST', body), env, {}, auth)
    return { status: res.status, ...(await res.json() as { id: string }) }
  }

  beforeAll(async () => {
    mf = new Miniflare({ modules: true, script: 'export default {}', d1Databases: ['DB'] })
    const db = await mf.getD1Database('DB')
    env = { DB: db } as unknown as Env
    const migrations = ['0022_skills', '0023_skills_version', '0068_skill_files'].map(f => readFileSync(`migrations/${f}.sql`, 'utf8')).join('\n')
      // The skills part of 0068_agent_authorship: notes and memory don't exist here.
      + '\nALTER TABLE skills ADD COLUMN agent_id TEXT; ALTER TABLE skills ADD COLUMN task_id TEXT;'
    const schema = `CREATE TABLE teams (id TEXT PRIMARY KEY); CREATE TABLE users (id TEXT PRIMARY KEY);
      CREATE TABLE agents (id TEXT, team_id TEXT, name TEXT); CREATE TABLE tasks (id TEXT, agent_id TEXT, team_id TEXT); CREATE TABLE team_members (team_id TEXT, user_id TEXT, role TEXT);
      INSERT INTO teams VALUES ('t1'); INSERT INTO users VALUES ('u1'); INSERT INTO agents VALUES ('a1', 't1', 'Agent');
      INSERT INTO team_members VALUES ('t1', 'u1', 'owner');`
    for (const statement of (schema + migrations).replace(/--.*/g, '').split(';')) if (statement.trim()) await db.prepare(statement).run()
  })
  beforeEach(async () => { await env.DB.prepare('DELETE FROM skills').run() })
  afterAll(() => mf.dispose())

  it('stores files and serves them to members and daemons', async () => {
    const { id, status } = await create({ name: 'deploy', content: 'body', auto_install: true, files: [file('scripts/run.sh')] })
    expect(status).toBe(201)
    const skill = await read(id)
    expect(skill.files).toEqual([file('scripts/run.sh')])
    // Installed daemons verify SKILL.md on disk against etag, so files must not affect it.
    expect(skill.etag).toBe(await contentEtag('body'))
    expect(skill.files_etag).not.toBe('')

    const list = await (await skills.userSkills(call('/daemon/user/skills?agent_id=a1'), env, {}, auth)).json() as { skills: Record<string, unknown>[] }
    expect(list.skills[0]).toMatchObject({ files_etag: skill.files_etag, file_count: 1 })
    expect(list.skills[0]).not.toHaveProperty('files')

    const fetched = await skills.daemonSkillGet(call(`/daemon/skills/${id}`), env, {}, auth)
    expect(await fetched.json()).toMatchObject({ files: skill.files })
    const stale = await skills.daemonSkillGet(call(`/daemon/skills/${id}`, 'GET', undefined, { 'If-None-Match': skill.etag }), env, {}, auth)
    expect(stale.status).toBe(200)
  })

  it('keeps files when a client omits them and replaces them when given', async () => {
    const { id } = await create({ name: 'tsq-deploy', content: 'v1', files: [file('a'), file('b')] })
    const before = await read(id)

    await create({ name: 'tsq-deploy', content: 'v2' })
    await skills.update(call(`/teams/t1/skills/${id}`, 'PUT', { content: 'v3' }), env, {}, auth)
    await skills.daemonUpsert(call('/daemon/skills', 'POST', { name: 'tsq-deploy', content: 'v4' }), env, {}, daemon)
    expect(await read(id)).toMatchObject({ content: 'v4', files: before.files, files_etag: before.files_etag, version: 4 })

    await skills.update(call(`/teams/t1/skills/${id}`, 'PUT', { files: [file('c')] }), env, {}, auth)
    expect(await read(id)).toMatchObject({ content: 'v4', files: [file('c')], version: 5 })

    await skills.update(call(`/teams/t1/skills/${id}`, 'PUT', { files: [] }), env, {}, auth)
    expect(await read(id)).toMatchObject({ files: [], files_etag: '' })
  })

  it('rejects an invalid bundle without changing the skill', async () => {
    const { id } = await create({ name: 'deploy', content: 'body' })
    const res = await skills.update(call(`/teams/t1/skills/${id}`, 'PUT', { content: 'new', files: [file('../x')] }), env, {}, auth)
    expect(res.status).toBe(400)
    expect(await read(id)).toMatchObject({ content: 'body', files: [], version: 1 })
  })

  it('accepts files from a daemon', async () => {
    const res = await skills.daemonUpsert(call('/daemon/skills', 'POST', { name: 'tsq-learned', content: 'c', files: [file('scripts/x.py')] }), env, {}, daemon)
    expect(res.status).toBe(201)
    expect((await read((await res.json() as { id: string }).id)).files).toEqual([file('scripts/x.py')])
  })

  it('creates and then fully replaces a skill from an archive', async () => {
    const push = async (body: unknown) => {
      const res = await skills.daemonUpsert(call('/daemon/skills', 'POST', body), env, {}, daemon)
      return { status: res.status, ...(await res.json() as { id: string }) }
    }
    const first = await push({ archive: zip({ 'SKILL.md': manifest, 'old.md': 'old', 'scripts/a': '1' }) })
    expect(first).toMatchObject({ status: 201, name: 'tsq-deploy', version: 1, file_count: 2 })
    const second = await push({ archive: zip({ 'SKILL.md': manifest + '!', 'scripts/a': '2' }) })
    expect(second).toMatchObject({ status: 200, id: first.id, version: 2, file_count: 1 })
    expect(await read(first.id)).toMatchObject({ content: manifest + '!', files: [file('scripts/a', '2')] })
    await push({ archive: zip({ 'SKILL.md': manifest }) })
    expect(await read(first.id)).toMatchObject({ files: [], files_etag: '', version: 3 })

    const got = await skills.daemonList(call('/daemon/skills?name=tsq-deploy'), env, {}, daemon)
    expect(await got.json()).toMatchObject({ content: manifest, files: [] })
  })

  it('does not let an archive rename itself around a built-in skill', async () => {
    await env.DB.prepare("INSERT INTO skills (id, name, description, content, etag, is_default, created_at, updated_at) VALUES ('d', 'tsq-deploy', '', 'x', 'x', 1, 1, 1)").run()
    const res = await skills.daemonUpsert(call('/daemon/skills', 'POST', { archive: zip({ 'SKILL.md': manifest }) }), env, {}, daemon)
    expect(res.status).toBe(409)
  })
})
