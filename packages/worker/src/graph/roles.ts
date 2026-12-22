import type { Role } from './contracts.js'

/** The one place that classifies graph roles; engine, eligibility and maintenance share it. */
export const RECOVERY_ROLES: readonly Role[] = ['undo', 'reconcile']
export const REVIEW_ROLES: readonly Role[] = ['grade', 'project']
export const PLANNING_ROLES: readonly Role[] = ['decompose', 'plan', 'merge']
export const CONTROL_ROLES: readonly Role[] = [...RECOVERY_ROLES, ...REVIEW_ROLES, 'continue', 'repair']
/** Roles whose sessions stay open for end-of-session steps. */
export const EXECUTION_ROLES: readonly Role[] = ['execute', 'continue', 'undo']

/** Reports only read the graph: they skip repo preparation, the serial review queue and the run budgets,
 * and run only while the graph is running (they are not control work). */
export const REPORT_ROLE: Role = 'report'
/** Roles that never write the repository. */
export const READ_ONLY_ROLES: readonly Role[] = [...REVIEW_ROLES, REPORT_ROLE]
export const isReadOnly = (role: string) => (READ_ONLY_ROLES as readonly string[]).includes(role)
export const isReview = (role: string) => (REVIEW_ROLES as readonly string[]).includes(role)
export const isPlanning = (role: string) => (PLANNING_ROLES as readonly string[]).includes(role)
