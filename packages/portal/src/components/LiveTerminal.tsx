import { useEffect, useRef } from 'react'
import { Terminal } from '@xterm/xterm'
import { FitAddon } from '@xterm/addon-fit'
import '@xterm/xterm/css/xterm.css'
import { api } from '@/lib/api'

const WS_BASE = (import.meta.env.VITE_API_BASE_URL as string)
  .replace('https://', 'wss://')
  .replace('http://', 'ws://')

const MAX_RETRIES = 6 // exponential backoff: 1s, 2s, 4s, 8s, 16s, 32s ≈ 63s total

export function LiveTerminal({ sessionId }: { sessionId: string }) {
  const ref = useRef<HTMLDivElement>(null)

  useEffect(() => {
    if (!ref.current) return
    let ws: WebSocket | undefined
    let disposed = false
    let retryCount = 0
    let everConnected = false

    const term = new Terminal({
      convertEol: true,
      scrollback: 5000,
      theme: { background: '#0F1117' },
      fontFamily: '"JetBrains Mono", "Fira Code", monospace',
      fontSize: 13,
    })
    const fitAddon = new FitAddon()
    term.loadAddon(fitAddon)
    term.open(ref.current)
    fitAddon.fit()

    // Forward keystrokes to the relay → daemon → tmux (binary frame so relay routes it).
    // btoa() only accepts Latin-1: base64 the UTF-8 bytes, or "é" arrives as an
    // invalid byte and any non-Latin-1 character ("猫") throws and is dropped.
    term.onData((data) => {
      if (ws && ws.readyState === WebSocket.OPEN) {
        let binary = ''
        for (const byte of new TextEncoder().encode(data)) binary += String.fromCharCode(byte)
        ws.send(new TextEncoder().encode(JSON.stringify({ t: 'i', d: btoa(binary) })))
      }
    })

    // Resize terminal and notify daemon when container dimensions change
    const ro = new ResizeObserver(() => {
      fitAddon.fit()
      if (ws && ws.readyState === WebSocket.OPEN) {
        ws.send(new TextEncoder().encode(JSON.stringify({ t: 'r', c: term.cols, r: term.rows })))
      }
    })
    ro.observe(ref.current)

    async function connect() {
      if (disposed) return
      try {
        const { ticket } = await api.terminal.ticket(sessionId)
        if (disposed) return

        // replay=1 only on a genuine mount (fresh, blank xterm buffer) so the
        // relay sends its buffered PTY tail — a same-session drop/retry omits
        // it since this terminal already has that content on screen.
        const replay = everConnected ? '0' : '1'
        const socket = new WebSocket(`${WS_BASE}/terminal/${sessionId}?ticket=${ticket}&replay=${replay}`)
        socket.binaryType = 'arraybuffer'
        ws = socket

        socket.onmessage = (e) => {
          if (typeof e.data === 'string') return // ignore __ping__
          term.write(new Uint8Array(e.data as ArrayBuffer))
        }

        socket.onopen = () => {
          retryCount = 0
          // Take the keyboard as soon as the terminal opens, so it works without a click
          // first, unless the user is already typing somewhere else (e.g. the reply box).
          if (!everConnected && !document.activeElement?.matches('input, textarea, [contenteditable="true"]')) term.focus()
          everConnected = true
          // Send initial terminal dimensions so tmux starts at the right size
          fitAddon.fit()
          if (socket.readyState === WebSocket.OPEN) {
            socket.send(new TextEncoder().encode(JSON.stringify({ t: 'r', c: term.cols, r: term.rows })))
          }
        }

        socket.onclose = () => {
          if (!disposed) {
            if (retryCount < MAX_RETRIES) {
              const delay = Math.min(1000 * 2 ** retryCount, 30_000)
              retryCount++
              term.writeln(`\r\n\x1b[33m[reconnecting in ${delay / 1000}s…]\x1b[0m`)
              setTimeout(connect, delay)
            } else {
              term.writeln('\r\n\x1b[2m[session ended]\x1b[0m')
            }
          }
        }
      } catch {
        if (!disposed) term.writeln('\r\n\x1b[31m[failed to connect — auth error]\x1b[0m')
      }
    }

    connect()

    return () => {
      disposed = true
      ro.disconnect()
      ws?.close()
      term.dispose()
    }
  }, [sessionId])

  return (
    <div
      ref={ref}
      style={{ height: '100%', minHeight: 300, borderRadius: 8, overflow: 'hidden' }}
    />
  )
}
