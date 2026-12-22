import { useEffect, useRef } from 'react'

/**
 * Calls `fn` every `ms` while the tab is visible; `ms = null` stops it.
 * Hidden tabs skip their ticks (a background tab polling every 2 s is most of
 * the API's traffic) and catch up with one call as soon as they are shown.
 */
export function useVisibleInterval(fn: () => unknown, ms: number | null) {
  const latest = useRef(fn)
  useEffect(() => { latest.current = fn }, [fn])

  useEffect(() => {
    if (ms == null) return
    const tick = () => { if (!document.hidden) void latest.current() }
    const onVisible = () => { if (!document.hidden) void latest.current() }
    const id = setInterval(tick, ms)
    document.addEventListener('visibilitychange', onVisible)
    return () => {
      clearInterval(id)
      document.removeEventListener('visibilitychange', onVisible)
    }
  }, [ms])
}
