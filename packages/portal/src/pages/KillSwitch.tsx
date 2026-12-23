import { useCallback, useEffect, useState } from 'react'
import { Link } from 'react-router-dom'
import { ArrowLeft, Loader2 } from 'lucide-react'
import { api, type KillSwitchChange, type KillSwitchState } from '../lib/api'
import { trackEvent } from '../lib/analytics'
import { cn } from '@/lib/utils'
import { Button } from '@/components/ui/button'
import {
  AlertDialog,
  AlertDialogAction,
  AlertDialogCancel,
  AlertDialogContent,
  AlertDialogDescription,
  AlertDialogFooter,
  AlertDialogHeader,
  AlertDialogTitle,
} from '@/components/ui/alert-dialog'

function Row({ label, on, disabled, onChange }: { label: string; on: boolean; disabled: boolean; onChange: (on: boolean) => void }) {
  return (
    <div className="flex items-center justify-between gap-4 px-4 py-3">
      <span className="min-w-0 truncate text-sm font-medium">{label}</span>
      <div className="flex items-center gap-3 shrink-0">
        {on && <span className="text-xs font-medium text-destructive">On</span>}
        <button
          type="button"
          role="switch"
          aria-checked={on}
          aria-label={`Kill switch: ${label}`}
          disabled={disabled}
          onClick={() => onChange(!on)}
          className={cn(
            'relative inline-flex h-5 w-9 shrink-0 cursor-pointer rounded-full border-2 border-transparent transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring disabled:cursor-not-allowed disabled:opacity-50',
            on ? 'bg-destructive' : 'bg-muted-foreground/30'
          )}
        >
          <span className={cn('pointer-events-none inline-block h-4 w-4 rounded-full bg-white shadow-sm transition-transform', on ? 'translate-x-4' : 'translate-x-0')} />
        </button>
      </div>
    </div>
  )
}

function Group({ title, note, children }: { title: string; note: string; children: React.ReactNode }) {
  return (
    <section>
      <h3 className="text-sm font-semibold">{title}</h3>
      <p className="text-xs text-muted-foreground mt-1 mb-3">{note}</p>
      <div className="rounded-lg border divide-y">{children}</div>
    </section>
  )
}

/** Settings › Kill Switch. Turning a switch on asks first; turning it off does not. */
export function KillSwitch({ teamId, teamName }: { teamId: string; teamName: string }) {
  const [state, setState] = useState<KillSwitchState | null>(null)
  const [error, setError] = useState('')
  const [saving, setSaving] = useState(false)
  const [pending, setPending] = useState<{ change: KillSwitchChange; title: string } | null>(null)

  const load = useCallback(() => {
    setError('')
    api.killSwitch.get(teamId).then(setState).catch(() => setError('Could not load the kill switches.'))
  }, [teamId])
  useEffect(load, [load])

  async function save(change: KillSwitchChange) {
    setSaving(true)
    setError('')
    try {
      setState(await api.killSwitch.set(teamId, change))
      trackEvent('kill_switch_changed', { scope: change.scope, enabled: change.enabled })
    } catch {
      setError('Could not change the kill switch. Nothing was changed.')
    } finally {
      setSaving(false)
    }
  }
  function change(next: KillSwitchChange, title: string) {
    if (next.enabled) setPending({ change: next, title })
    else save(next)
  }

  return (
    <div className="animate-fade-in max-w-xl">
      <Link to="/dashboard/settings" className="mb-3 inline-flex items-center gap-1.5 text-sm text-muted-foreground hover:text-foreground">
        <ArrowLeft className="h-4 w-4" />Settings
      </Link>
      <h2 className="text-2xl font-semibold mb-2">Kill Switch</h2>
      <p className="text-sm text-muted-foreground mb-6">
        Use this to stop agents immediately. Daemons close every TaskSquad session and quit on their next check-in, usually within a minute. They don't restart, and any daemon started while a switch is on quits too.
      </p>
      {error && (
        <div role="alert" className="mb-6 flex items-center justify-between gap-3 rounded-md border border-destructive/30 bg-destructive/10 px-3 py-2 text-sm text-destructive">
          {error}
          {!state && <Button variant="outline" size="sm" onClick={load}>Retry</Button>}
        </div>
      )}
      {!state ? !error && <Loader2 className="h-5 w-5 animate-spin text-muted-foreground" /> : (
        <div className="space-y-8">
          <Group title="Account" note="Every daemon signed in as you, in all projects.">
            <Row label="My account" on={state.account} disabled={saving}
              onChange={enabled => change({ scope: 'account', enabled }, 'Stop all your daemons?')} />
          </Group>
          <Group title="Project" note="Every daemon that runs an agent of this project, including agents added later and other members' daemons.">
            <Row label={teamName} on={state.project} disabled={saving || !state.can_manage}
              onChange={enabled => change({ scope: 'project', enabled }, `Stop every daemon in ${teamName}?`)} />
          </Group>
          <Group title="Agents" note="The daemon that runs the agent quits, so its other agents stop too.">
            {state.agents.length === 0 && <p className="px-4 py-3 text-sm text-muted-foreground">This project has no agents.</p>}
            {state.agents.map(agent => (
              <Row key={agent.id} label={agent.name} on={agent.enabled} disabled={saving || !state.can_manage}
                onChange={enabled => change({ scope: 'agent', agent_id: agent.id, enabled }, `Stop the daemon that runs ${agent.name}?`)} />
            ))}
          </Group>
          {!state.can_manage && <p className="text-xs text-muted-foreground">Only owners and maintainers can change the project and its agents.</p>}
          <p className="text-xs text-muted-foreground">After you turn a switch off, start the daemon again on each machine.</p>
        </div>
      )}
      <AlertDialog open={!!pending} onOpenChange={open => { if (!open) setPending(null) }}>
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>{pending?.title}</AlertDialogTitle>
            <AlertDialogDescription>
              Running tasks are interrupted and the daemons quit. You have to start them again yourself.
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel>Cancel</AlertDialogCancel>
            <AlertDialogAction className="bg-destructive text-destructive-foreground hover:bg-destructive/90"
              onClick={() => { if (pending) save(pending.change) }}>
              Stop now
            </AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>
    </div>
  )
}
