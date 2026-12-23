// TerminalRelay — Cloudflare Durable Object that bridges the daemon PTY output
// to one or more browser clients in real time.
//
// Protocol:
//   Daemon  → relay: raw binary frames (PTY output) — fan-out to viewers
//   Browser → relay: binary-encoded JSON control frames — forwarded to daemon only
//     { t: 'i', d: '<base64>' }          stdin keystrokes
//     { t: 'r', c: <cols>, r: <rows> }   terminal resize
//   Daemon  → relay: text JSON frames
//     { t: 'status', text: '<line>' }    live agent status from CLI hooks ('' clears it);
//                                        kept in memory and fanned out to status viewers
//   Worker  → relay → daemon: POST /internal/push (never reachable from the public route,
//     which only forwards GET upgrades) sends { t: 'msgs', messages: [{ id, body }] }, the
//     task's undelivered follow-ups oldest first, so they reach a running session at once
//     instead of on the next heartbeat.
//
// A viewer opened with ?mode=status gets only text status frames — no PTY bytes,
// no replay — and its own frames are ignored. That is what the inbox uses to show
// the agent's status line in place of the reply it is writing.
//
// The relay identifies the daemon connection by the presence of the X-TSQ-Agent
// request header (the same auth token used in index.ts).
//
// A capped tail of recent PTY output is kept in Durable Object storage so a
// browser viewer that (re)connects with ?replay=1 — i.e. a genuine mount, not
// a same-session drop/retry whose xterm buffer already has that content — can
// be caught up instead of seeing a blank terminal.
export const BUFFER_CAP_BYTES = 64 * 1024
const FLUSH_INTERVAL_MS = 250
const BUFFER_TTL_MS = 24 * 60 * 60 * 1000

export function appendCapped(buffer: Uint8Array, chunk: Uint8Array, cap: number): Uint8Array {
  const combined = new Uint8Array(buffer.length + chunk.length)
  combined.set(buffer, 0)
  combined.set(chunk, buffer.length)
  return combined.length > cap ? combined.slice(combined.length - cap) : combined
}

export function shouldReplay(replayParam: string | null, bufferLength: number): boolean {
  return replayParam === '1' && bufferLength > 0
}

export const STATUS_MAX_CHARS = 200

/** Parses a daemon text frame; returns the status line it carries, or null for anything else. */
export function parseStatusFrame(data: string): string | null {
  if (data.length > 4096) return null
  try {
    const frame = JSON.parse(data) as { t?: unknown; text?: unknown }
    if (frame?.t !== 'status' || typeof frame.text !== 'string') return null
    return frame.text.slice(0, STATUS_MAX_CHARS)
  } catch {
    return null
  }
}

export function statusFrame(text: string, live: boolean): string {
  return JSON.stringify({ t: 'status', text, live, ts: Date.now() })
}

export class TerminalRelay implements DurableObject {
  private daemonWs: WebSocket | null = null
  private daemonUser: string | null = null
  private viewers: Set<WebSocket> = new Set()
  private statusViewers: Set<WebSocket> = new Set()
  private status = ''
  private buffer: Uint8Array = new Uint8Array(0)
  private lastFlush = 0
  private hydrated: Promise<void>

  constructor(private state: DurableObjectState) {
    this.hydrated = state.blockConcurrencyWhile(async () => {
      const stored = await state.storage.get<ArrayBuffer>('buffer')
      if (stored) this.buffer = new Uint8Array(stored)
    })
  }

  async fetch(request: Request): Promise<Response> {
    await this.hydrated

    const url = new URL(request.url)
    if (url.pathname === '/internal/push' && request.method === 'POST') {
      return this.push(request)
    }
    // The daemon's access was revoked: on this agent, or with ?user= on that user's daemons. Viewers stay, as when a daemon goes offline.
    if (url.pathname === '/internal/close' && request.method === 'POST') {
      const user = url.searchParams.get('user')
      const ws = this.daemonWs
      if (!ws || (user && user !== this.daemonUser)) return Response.json({ closed: false })
      this.daemonWs = null
      this.setStatus('')
      try { ws.close(1008, 'access_revoked') } catch { /* already closed */ }
      return Response.json({ closed: true })
    }

    if (request.headers.get('Upgrade') !== 'websocket') {
      return new Response('Expected WebSocket upgrade', { status: 426 })
    }
    const { 0: client, 1: server } = new WebSocketPair()
    server.accept()

    const isDaemon = request.headers.has('X-TSQ-Agent')

    if (isDaemon) {
      this.daemonWs = server
      this.daemonUser = request.headers.get('X-TSQ-User')

      server.addEventListener('message', (e) => {
        const data = e.data as ArrayBuffer | string
        if (typeof data === 'string') {
          const text = parseStatusFrame(data)
          if (text !== null) this.setStatus(text)
          return
        }

        this.buffer = appendCapped(this.buffer, new Uint8Array(data), BUFFER_CAP_BYTES)
        const now = Date.now()
        if (now - this.lastFlush > FLUSH_INTERVAL_MS) {
          this.lastFlush = now
          this.flushBuffer()
        }

        // Fan-out PTY output to all connected viewers
        for (const v of [...this.viewers]) {
          try { v.send(data) } catch { this.viewers.delete(v) }
        }
      })

      const onClose = () => {
        if (this.daemonWs === server) {
          this.daemonWs = null
          this.setStatus('')
        }
        this.flushBuffer()
        this.state.storage.setAlarm(Date.now() + BUFFER_TTL_MS).catch(() => {})
      }
      server.addEventListener('close', onClose)
      server.addEventListener('error', onClose)
    } else if (url.searchParams.get('mode') === 'status') {
      this.statusViewers.add(server)
      try { server.send(statusFrame(this.status, this.daemonWs !== null)) } catch { /* best-effort */ }
      const onClose = () => { this.statusViewers.delete(server) }
      server.addEventListener('close', onClose)
      server.addEventListener('error', onClose)
    } else {
      const replayParam = url.searchParams.get('replay')
      if (shouldReplay(replayParam, this.buffer.length)) {
        try { server.send(this.buffer) } catch { /* best-effort */ }
      }
      this.viewers.add(server)

      server.addEventListener('message', (e) => {
        const data = e.data as ArrayBuffer | string
        if (typeof data === 'string') return // drop unexpected text frames

        // Forward binary control frames (stdin, resize) to daemon only
        if (this.daemonWs && this.daemonWs.readyState === WebSocket.READY_STATE_OPEN) {
          try { this.daemonWs.send(data) } catch { this.daemonWs = null }
        }
      })

      const onClose = () => { this.viewers.delete(server) }
      server.addEventListener('close', onClose)
      server.addEventListener('error', onClose)
    }

    return new Response(null, { status: 101, webSocket: client })
  }

  private setStatus(text: string): void {
    if (text === this.status && text !== '') return
    this.status = text
    const frame = statusFrame(text, this.daemonWs !== null)
    for (const v of [...this.statusViewers]) {
      try { v.send(frame) } catch { this.statusViewers.delete(v) }
    }
  }

  // Hands user follow-ups to the connected daemon. Reports whether a daemon was
  // there to take them; delivery is only confirmed by the daemon's ack.
  private async push(request: Request): Promise<Response> {
    const body = await request.json<{ messages?: unknown }>().catch(() => ({} as { messages?: unknown }))
    const messages = Array.isArray(body.messages)
      ? body.messages.filter((m): m is { id: string; body: string } => typeof m?.id === 'string' && typeof m?.body === 'string')
      : []
    if (!messages.length) return Response.json({ sent: false }, { status: 400 })
    const ws = this.daemonWs
    if (!ws || ws.readyState !== WebSocket.READY_STATE_OPEN) return Response.json({ sent: false })
    try {
      ws.send(JSON.stringify({ t: 'msgs', messages: messages.map(m => ({ id: m.id, body: m.body })) }))
      return Response.json({ sent: true })
    } catch {
      this.daemonWs = null
      return Response.json({ sent: false })
    }
  }

  async alarm(): Promise<void> {
    await this.state.storage.delete('buffer')
  }

  private flushBuffer(): void {
    void this.state.storage.put('buffer', this.buffer.buffer).catch(() => {})
  }
}
