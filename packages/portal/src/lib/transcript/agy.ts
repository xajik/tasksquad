import type { TranscriptEntry, TranscriptParser } from './base'
import { createGeminiRenderers } from './gemini'

/** One line of an Antigravity CLI (agy) transcript. */
interface AgyStep {
  step_index?: number
  type?: string
  status?: string
  content?: string
  thinking?: string
  error?: string
  exit_code?: number
  model?: string
  input_tokens?: number
  cache_read_tokens?: number
  output_tokens?: number
  tool_calls?: Array<{ name: string; args?: unknown }>
}

function steps(content: string): AgyStep[] {
  return content.split('\n').flatMap(line => {
    try {
      const step = JSON.parse(line)
      return step && typeof step === 'object' ? [step as AgyStep] : []
    } catch {
      return []
    }
  })
}

/** agy wraps what the user typed in tags and appends metadata for the model. */
function userText(content = ''): string {
  return (/<USER_REQUEST>\n?([\s\S]*?)\n?<\/USER_REQUEST>/.exec(content)?.[1] ?? content).trim()
}

export const agyParser: TranscriptParser = {
  name: 'agy',
  canParse: content => {
    const first = steps(content.slice(0, content.indexOf('\n') + 1) || content)[0]
    return typeof first?.step_index === 'number' && typeof first.type === 'string'
  },
  parse: content => {
    const entries: TranscriptEntry[] = []
    // Tool results follow their calls in order, without naming them.
    let open: NonNullable<TranscriptEntry['toolCalls']> = []
    for (const [i, step] of steps(content).entries()) {
      const id = String(step.step_index ?? i)
      if (step.type === 'USER_INPUT') {
        entries.push({ type: 'user', id, content: userText(step.content) })
      } else if (step.type === 'PLANNER_RESPONSE') {
        const input = (step.input_tokens ?? 0) + (step.cache_read_tokens ?? 0)
        const output = step.output_tokens ?? 0
        const toolCalls = (step.tool_calls ?? []).map((call, j) => ({ id: `${id}-${j}`, name: call.name, args: call.args as any }))
        open = [...toolCalls]
        entries.push({
          type: 'gemini', id, model: step.model, content: step.content, toolCalls,
          thoughts: step.thinking ? [{ subject: '', description: step.thinking, timestamp: '' }] : undefined,
          tokens: input + output > 0 ? { input, output, cached: step.cache_read_tokens, total: input + output } : undefined,
        })
      } else if (step.type === 'GENERIC') {
        const call = open.shift()
        if (!call) continue
        call.result = [{ functionResponse: { response: { output: step.content || step.error || '(no output)' } } }]
        if (step.error || step.exit_code) call.status = 'error'
      }
    }
    return entries
  },
  getRenderers: () => createGeminiRenderers('Antigravity'),
}
