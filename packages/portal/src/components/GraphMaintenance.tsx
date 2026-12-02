import { Button } from '@/components/ui/button'
import type { GraphSnapshot } from '@/lib/graph'
import { stamp } from '@/lib/graphWork'

const JOBS: Record<string, { title: string; what: string }> = {
  decomposition: {
    title: 'Review goals',
    what: 'Reviews the milestone hierarchy against the goal and proposes changes.'
  },
  revival: {
    title: 'Review tasks',
    what: 'Plans alternatives for deactivated paths when nothing else is running.'
  },
  cleanup: { title: 'Expire stale work', what: 'Expires queued work that has waited past its time limit.' },
  timeout: { title: 'Check timeouts', what: 'Times out attempts that passed their deadline.' }
}
const ORDER = ['decomposition', 'revival', 'cleanup', 'timeout']

/** Human wording for a job's recorded outcome, e.g. `planned:3`. */
export function maintenanceOutcome(outcome: string | null): string {
  if (!outcome) return 'Has not run yet'
  const [code, n] = outcome.split(':')
  switch (code) {
    case 'nothing_to_do': return 'Ran: nothing to do'
    case 'review_queued': return 'Queued a review'
    case 'planned': return `Queued planning for ${n} path${n === '1' ? '' : 's'}`
    case 'expired': return `Expired ${n} stale assignment${n === '1' ? '' : 's'}`
    case 'timed_out': return `Timed out ${n} attempt${n === '1' ? '' : 's'}`
    case 'skipped_busy': return 'Skipped: other work is still active'
    case 'skipped_unchanged': return 'Skipped: nothing changed since the last review'
    case 'skipped_stalled': return 'Skipped: the graph is blocked on an owner step'
    case 'skipped_not_running': return 'Skipped: the graph is not running'
    default: return outcome
  }
}

/** Last run of each scheduled graph job, with a button to start it now. */
export function GraphMaintenance({
  current,
  isMaintainer,
  busy,
  command
}: {
  current: GraphSnapshot
  isMaintainer: boolean
  busy: boolean
  command: (action: string, data?: unknown) => Promise<boolean>
}) {
  const jobs = [...(current.maintenance ?? [])].sort((a, b) => ORDER.indexOf(a.kind) - ORDER.indexOf(b.kind))
  if (!jobs.length) return null
  return (
    <div className="mb-4 rounded border p-3" aria-label="Scheduled jobs">
      <p className="font-medium text-sm mb-2">Scheduled jobs</p>
      <ul className="divide-y">
        {jobs.map((j) => {
          const meta = JOBS[j.kind] ?? { title: j.kind, what: '' }
          return (
            <li key={j.kind} className="flex flex-col gap-2 py-2 text-sm sm:flex-row sm:items-center">
              <div className="min-w-0 flex-1">
                <p className="font-medium" title={meta.what}>{meta.title}</p>
                <p className="text-xs text-muted-foreground">
                  {j.last_run_at
                    ? `Last run ${stamp(j.last_run_at)} (${j.last_trigger === 'manual' ? 'manual' : 'scheduled'}) · ${maintenanceOutcome(j.last_outcome)}`
                    : maintenanceOutcome(j.last_outcome)}
                  {' · '}Next {j.next_at ? stamp(j.next_at) : 'now'}
                </p>
              </div>
              {isMaintainer && (
                <Button
                  size="sm"
                  variant="outline"
                  disabled={busy}
                  title={`Run “${meta.title}” now instead of waiting for the schedule.`}
                  onClick={() => command('run_maintenance', { kind: j.kind })}
                >
                  Run now
                </Button>
              )}
            </li>
          )
        })}
      </ul>
    </div>
  )
}
