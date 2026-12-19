import { useEffect, useState } from 'react'
import { Bot, Loader2 } from 'lucide-react'
import { api } from '@/lib/api'

const WS_BASE = (import.meta.env.VITE_API_BASE_URL as string)
  .replace('https://', 'wss://')
  .replace('http://', 'ws://')

const MAX_RETRIES = 6 // 1s, 2s, 4s … 32s

export interface LiveStatus {
  /** Latest status line from the agent's CLI hooks ('' between tool calls or after a turn). */
  text: string
  /** The daemon is connected to the session's relay. */
  live: boolean
}

/**
 * Follows the agent's live status line for a task session over the terminal relay
 * (status-only socket: no terminal bytes). Text frames carry
 * { t: 'status', text, live }. Returns null until the first frame arrives.
 */
export function useLiveStatus(sessionId: string | null | undefined, enabled: boolean): LiveStatus | null {
  const [status, setStatus] = useState<LiveStatus | null>(null)

  useEffect(() => {
    setStatus(null)
    if (!sessionId || !enabled) return
    let ws: WebSocket | undefined
    let disposed = false
    let retries = 0
    let timer: ReturnType<typeof setTimeout> | undefined

    async function connect() {
      if (disposed) return
      try {
        const { ticket } = await api.terminal.ticket(sessionId!)
        if (disposed) return
        const socket = new WebSocket(`${WS_BASE}/terminal/${sessionId}?ticket=${ticket}&mode=status`)
        ws = socket
        socket.onopen = () => { retries = 0 }
        socket.onmessage = (e) => {
          if (typeof e.data !== 'string') return
          try {
            const frame = JSON.parse(e.data) as { t?: string; text?: unknown; live?: unknown }
            if (frame.t !== 'status' || typeof frame.text !== 'string') return
            setStatus({ text: frame.text, live: frame.live !== false })
          } catch { /* not a status frame */ }
        }
        socket.onclose = () => { if (!disposed) retry() }
      } catch {
        retry()
      }
    }

    function retry() {
      if (disposed || retries >= MAX_RETRIES) return
      timer = setTimeout(connect, 1000 * 2 ** retries++)
    }

    void connect()
    return () => {
      disposed = true
      if (timer) clearTimeout(timer)
      ws?.close()
    }
  }, [sessionId, enabled])

  return status
}

/** Stands in for the reply the agent is still writing: who is working, and on what. */
export function LiveStatusBubble({ agentName, text }: { agentName: string; text: string }) {
  return (
    <div
      className="rounded-xl border border-border/60 bg-card mb-3 overflow-hidden"
      role="status"
      aria-live="polite"
    >
      <div className="flex items-center gap-2.5 px-4 py-2.5">
        <div className="w-7 h-7 rounded-full flex items-center justify-center shrink-0 bg-muted text-muted-foreground">
          <Bot className="h-3.5 w-3.5" />
        </div>
        <span className="text-sm font-semibold text-foreground shrink-0">{agentName}</span>
        <Loader2 className="h-3.5 w-3.5 animate-spin text-muted-foreground shrink-0" />
        <span className="text-sm text-muted-foreground truncate min-w-0" title={text}>
          {text || 'Working…'}
        </span>
      </div>
    </div>
  )
}
