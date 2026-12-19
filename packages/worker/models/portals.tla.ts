// Model of the portal lifecycle in src/routes/portals.ts.
//
// One action per D1 statement, because another request can run between two awaits.
// Bounds: two portals in one team, with the live limit scaled from 3 down to 1.
// Left out: agents, plan checks and the heartbeat that tells the daemon what to do.

type PortalId = 'p1' | 'p2'
type Status = 'none' | 'pending' | 'running' | 'done' | 'failed'

const LIMIT = 1

let status: Record<PortalId, Status> = { p1: 'none', p2: 'none' }
// daemonOpen has read the portal as pending and has not written yet.
let opening: Record<PortalId, boolean> = { p1: false, p2: false }

const isLive = (s: Status) => s === 'pending' || s === 'running'
const liveCount = () => (isLive(status.p1) ? 1 : 0) + (isLive(status.p2) ? 1 : 0)

// create: one INSERT … WHERE count < limit.
export const create = (id: PortalId) => {
  if (status[id] !== 'none' || liveCount() >= LIMIT) return
  status[id] = 'pending'
}

// browserClose and daemonClose: one guarded UPDATE each.
export const close = (id: PortalId, result: 'done' | 'failed') => {
  if (!isLive(status[id])) return
  status[id] = result
}

// daemonOpen: the SELECT.
export const openReads = (id: PortalId) => {
  if (status[id] !== 'pending' || opening[id]) return
  opening[id] = true
}

// daemonOpen: the UPDATE, guarded by the same status it read.
export const openWrites = (id: PortalId) => {
  if (!opening[id]) return
  opening[id] = false
  if (status[id] === 'pending') status[id] = 'running'
}

export const staysWithinLimit = () => liveCount() <= LIMIT

/** @always */
export const closedPortalStaysClosed = (before: { status: Record<PortalId, Status> }) =>
  ((before.status.p1 !== 'done' && before.status.p1 !== 'failed') || status.p1 === before.status.p1) &&
  ((before.status.p2 !== 'done' && before.status.p2 !== 'failed') || status.p2 === before.status.p2)
