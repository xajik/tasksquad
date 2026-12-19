// Model of one task's status while a user replies or closes it and a daemon works on it.
// Code: create in src/routes/messages.ts, closeTask in src/routes/tasks.ts, and
// processAgentHeartbeat, sessionOpen, sessionNotify, sessionDetach and
// messagesDelivered in src/routes/daemon.ts.
//
// One action per D1 statement or batch, because another request can run between two awaits.
// Bounds: one task, one daemon, one reply request at a time.
// Left out: close_steps (wrapping_up), auto_close, scheduled messages, Action Graph
// tasks, and daemons too old to acknowledge replies.

type Status = 'pending' | 'running' | 'waiting_input' | 'done'

let task: Status = 'pending'
// The CLI process on the user's machine, which can outlive the task by one poll.
let cli: 'none' | 'working' | 'waiting' = 'none'
// A heartbeat offered the task and the daemon has not called sessionOpen yet.
let offered = false
// A user message exists that no daemon has received.
let undelivered = true
// Where a reply request is.
let reply: 'idle' | 'read' | 'stored' = 'idle'
// What a heartbeat decided to write after reading the task.
let heartbeat: 'idle' | 'sync' | 'wake' = 'idle'

// TASK_IS_OPEN in src/statuses.ts
const isOpen = () => task !== 'done'

export const replyReadsTask = () => {
  if (reply !== 'idle' || task === 'done') return
  reply = 'read'
}

export const replyStoresMessage = () => {
  if (reply !== 'read') return
  reply = 'stored'
  undelivered = true
}

export const replyReopensTask = () => {
  if (reply !== 'stored') return
  if (task === 'waiting_input') task = 'pending'
  reply = 'idle'
}

export const userClosesTask = () => {
  task = 'done'
}

// taskOffer sends the whole thread and marks it delivered.
export const heartbeatOffersTask = () => {
  if (cli !== 'none' || offered || task !== 'pending') return
  offered = true
  undelivered = false
}

export const sessionOpens = () => {
  if (!offered) return
  offered = false
  cli = 'working'
  if (isOpen()) task = 'running'
}

// sessionNotify
export const agentFinishesTurn = () => {
  if (cli !== 'working') return
  cli = 'waiting'
  if (isOpen()) task = 'waiting_input'
}

// Someone types into the live terminal, which the worker only learns from a heartbeat.
export const agentStartsTurn = () => {
  if (cli !== 'waiting') return
  cli = 'working'
}

// messagesDelivered: the daemon typed the reply into the CLI and acknowledged it.
export const daemonAcksReply = () => {
  if (cli === 'none' || !undelivered) return
  cli = 'working'
  undelivered = false
  if (task === 'pending' || task === 'waiting_input') task = 'running'
}

// sessionDetach: the CLI process died while the task was open.
export const cliDies = () => {
  if (cli === 'none') return
  cli = 'none'
  if (isOpen()) task = undelivered ? 'pending' : 'waiting_input'
}

export const heartbeatReadsTask = () => {
  if (cli === 'none' || heartbeat !== 'idle') return
  if (task === 'done') cli = 'none'
  else if (cli === 'working' && task === 'waiting_input') heartbeat = 'sync'
  else if (cli === 'waiting' && undelivered) heartbeat = 'wake'
}

export const heartbeatWritesTask = () => {
  if (heartbeat === 'idle') return
  heartbeat = 'idle'
  // TASK_IS_OPEN and TASK_HAS_LIVE_SESSION
  if (isOpen() && cli !== 'none') task = 'running'
}

/** @always */
export const closedTaskStaysClosed = (before: { task: Status }) => before.task !== 'done' || task === 'done'

// With no CLI, no offer and no request in flight, only a pending task gets picked up again.
export const replyIsNeverStranded = () =>
  !undelivered ||
  task === 'done' ||
  task === 'pending' ||
  cli !== 'none' ||
  offered ||
  reply !== 'idle' ||
  heartbeat !== 'idle'
