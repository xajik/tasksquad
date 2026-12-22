// One pending dispatch, one racing session open and one maintenance pass.
// A single slot represents one independently addressed task in active_tasks.
// The daemon can lose its Stop hook. No fairness assumption about polling.
let attempt: 'pending' | 'running' | 'timeout' | 'completed' = 'pending'
let prepared = false
let expired = false
let timeoutRead = false
let processLive = false
let wrapping = false
let terminal = false
let stopping = false
let occupied = false

export const prepareBind = () => {
  if (attempt === 'pending' && !expired) prepared = true
}
export const deadlinePasses = () => { expired = true }
export const readTimeout = () => {
  if (expired && attempt === 'pending') timeoutRead = true
}
export const commitTimeout = () => {
  // graph_timeout_guard rolls back a stale pending timeout.
  if (!timeoutRead || attempt !== 'pending') return
  attempt = 'timeout'
  terminal = true
}
export const openSession = () => {
  // graph_claim_pending in session-open's D1 batch.
  if (!prepared || attempt !== 'pending') return
  attempt = 'running'
  processLive = true
  occupied = true
}
export const acceptResult = () => {
  if (attempt !== 'running') return
  attempt = 'completed'
  wrapping = true
}
export const remoteClose = () => {
  if (wrapping) terminal = true
}
export const cancelOnPoll = () => {
  if (terminal && wrapping && processLive) stopping = true
}
export const cleanupDeadline = () => {
  if (wrapping && processLive) stopping = true
}
export const processExit = () => {
  if (stopping) processLive = false
}
export const confirmOnPoll = () => {
  if (!processLive) occupied = false
}
export const noEarlyReuse = () => !processLive || occupied
export const noTimeoutOfBoundSession = () => attempt !== 'timeout' || !processLive
/** @always */
export const timeoutIsFinal = (before: { attempt: string }) => before.attempt !== 'timeout' || attempt === 'timeout'
