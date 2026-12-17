import { describe, expect, it } from 'vitest'
import { agyParser } from './agy'
import { parsers } from '../transcript'

const transcript = [
  { step_index: 0, source: 'USER_EXPLICIT', type: 'USER_INPUT', content: '<USER_REQUEST>\nsay hi\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\ntime\n</ADDITIONAL_METADATA>' },
  { step_index: 1, source: 'MODEL', type: 'PLANNER_RESPONSE', model: 'gemini-3.1-pro-low', thinking: 'hm', input_tokens: 20, cache_read_tokens: 30, output_tokens: 13,
    tool_calls: [{ name: 'run_command', args: { CommandLine: 'echo hi' } }, { name: 'read_file', args: { path: 'x' } }] },
  { step_index: 2, source: 'MODEL', type: 'GENERIC', exit_code: 0, content: 'hi' },
  { step_index: 3, source: 'MODEL', type: 'GENERIC', status: 'INVALID', error: 'ENOENT' },
  { step_index: 4, source: 'MODEL', type: 'PLANNER_RESPONSE', content: 'Done' },
].map(step => JSON.stringify(step)).join('\n')

describe('agyParser', () => {
  it('is the parser chosen for agy transcripts only', () => {
    expect(parsers.find(p => p.canParse(transcript))?.name).toBe('agy')
    expect(parsers.find(p => p.canParse('{"type":"user","message":{"role":"user","content":"hi"}}'))?.name).toBe('claude')
    expect(parsers.find(p => p.canParse('{"kind":"main","messages":[]}'))?.name).toBe('gemini')
    expect(agyParser.canParse('plain text')).toBe(false)
  })

  it('shows what the user typed and pairs tool results with their calls', () => {
    const [user, work, reply] = agyParser.parse(transcript)
    expect(user).toMatchObject({ type: 'user', content: 'say hi' })
    expect(work.tokens).toEqual({ input: 50, output: 13, cached: 30, total: 63 })
    expect(work.thoughts?.[0].description).toBe('hm')
    expect(work.toolCalls).toMatchObject([
      { name: 'run_command', result: [{ functionResponse: { response: { output: 'hi' } } }] },
      { name: 'read_file', status: 'error', result: [{ functionResponse: { response: { output: 'ENOENT' } } }] },
    ])
    expect(work.toolCalls?.[0].status).toBeUndefined()
    expect(reply.content).toBe('Done')
  })
})
