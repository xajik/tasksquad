import { useCallback, useEffect, useState } from 'react'
import { Link } from 'react-router-dom'
import { ArrowLeft, Loader2 } from 'lucide-react'
import { api, type AccessStatus, type RevokeScope } from '../lib/api'
import { trackEvent } from '../lib/analytics'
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

function Row({ label, revokedAt, disabled, onRevoke }: { label: string; revokedAt?: number | null; disabled: boolean; onRevoke: () => void }) {
  return (
    <div className="flex items-center justify-between gap-4 px-4 py-3">
      <div className="min-w-0">
        <p className="truncate text-sm font-medium">{label}</p>
        {revokedAt && <p className="text-xs text-muted-foreground">Last revoked {new Date(revokedAt).toLocaleString([], { dateStyle: 'medium', timeStyle: 'short' })}</p>}
      </div>
      <Button variant="outline" size="sm" className="shrink-0 text-destructive hover:text-destructive" disabled={disabled} aria-label={`Revoke access: ${label}`} onClick={onRevoke}>
        Revoke
      </Button>
    </div>
  )
}

/** Settings › Revoke Access: makes current daemon or agent logins invalid. */
export function RevokeAccess({ teamId, teamName }: { teamId: string; teamName: string }) {
  const [status, setStatus] = useState<AccessStatus | null>(null)
  const [error, setError] = useState('')
  const [saving, setSaving] = useState(false)
  const [pending, setPending] = useState<{ scope: RevokeScope; title: string } | null>(null)

  const load = useCallback(() => {
    setError('')
    api.revokeAccess.get(teamId).then(setStatus).catch(() => setError('Could not load access.'))
  }, [teamId])
  useEffect(load, [load])

  async function revoke(scope: RevokeScope) {
    setSaving(true)
    setError('')
    try {
      setStatus(await api.revokeAccess.revoke(teamId, scope))
      trackEvent('access_revoked', { scope: scope.scope })
    } catch {
      setError('Could not revoke access. Try again.')
    } finally {
      setSaving(false)
    }
  }

  return (
    <div className="animate-fade-in max-w-xl">
      <Link to="/dashboard/settings" className="mb-3 inline-flex items-center gap-1.5 text-sm text-muted-foreground hover:text-foreground">
        <ArrowLeft className="h-4 w-4" />Settings
      </Link>
      <h2 className="text-2xl font-semibold mb-2">Revoke Access</h2>
      <p className="text-sm text-muted-foreground mb-6">
        Use this if a machine is lost or a login may have leaked. Current logins stop working at once, and someone has to sign in again. Sessions already running on a machine aren't closed; use the <Link to="/dashboard/settings/kill-switch" className="underline">Kill Switch</Link> for that.
      </p>
      {error && (
        <div role="alert" className="mb-6 flex items-center justify-between gap-3 rounded-md border border-destructive/30 bg-destructive/10 px-3 py-2 text-sm text-destructive">
          {error}
          {!status && <Button variant="outline" size="sm" onClick={load}>Retry</Button>}
        </div>
      )}
      {!status ? !error && <Loader2 className="h-5 w-5 animate-spin text-muted-foreground" /> : (
        <div className="space-y-8">
          <section>
            <h3 className="text-sm font-semibold">Daemons</h3>
            <p className="text-xs text-muted-foreground mt-1 mb-3">Logs out every daemon and sandbox signed in as you, in all projects, and the Mac app. You stay signed in here.</p>
            <div className="rounded-lg border">
              <Row label="All my daemons" revokedAt={status.daemons_revoked_at} disabled={saving}
                onRevoke={() => setPending({ scope: { scope: 'daemons' }, title: 'Log out all your daemons?' })} />
            </div>
          </section>
          <section>
            <h3 className="text-sm font-semibold">Agents</h3>
            <p className="text-xs text-muted-foreground mt-1 mb-3">The agent can't get or upload work until its daemon is signed in again. Other agents on that daemon keep working.</p>
            <div className="rounded-lg border divide-y">
              {status.agents.length === 0
                ? <p className="px-4 py-3 text-sm text-muted-foreground">This project has no agents.</p>
                : <Row label="All agents in this project" disabled={saving || !status.can_manage}
                    onRevoke={() => setPending({ scope: { scope: 'project' }, title: `Revoke access for every agent in ${teamName}?` })} />}
              {status.agents.map(agent => (
                <Row key={agent.id} label={agent.name} revokedAt={agent.revoked_at} disabled={saving || !status.can_manage}
                  onRevoke={() => setPending({ scope: { scope: 'agent', agent_id: agent.id }, title: `Revoke access for ${agent.name}?` })} />
              ))}
            </div>
          </section>
          {!status.can_manage && <p className="text-xs text-muted-foreground">Only owners and maintainers can revoke agents.</p>}
          <p className="text-xs text-muted-foreground">To sign in again, run <code>tsq login</code> on the machine, or Repair for a sandbox.</p>
        </div>
      )}
      <AlertDialog open={!!pending} onOpenChange={open => { if (!open) setPending(null) }}>
        <AlertDialogContent>
          <AlertDialogHeader>
            <AlertDialogTitle>{pending?.title}</AlertDialogTitle>
            <AlertDialogDescription>
              This can't be undone. Someone has to sign in again on each machine.
            </AlertDialogDescription>
          </AlertDialogHeader>
          <AlertDialogFooter>
            <AlertDialogCancel>Cancel</AlertDialogCancel>
            <AlertDialogAction className="bg-destructive text-destructive-foreground hover:bg-destructive/90"
              onClick={() => { if (pending) revoke(pending.scope) }}>
              Revoke access
            </AlertDialogAction>
          </AlertDialogFooter>
        </AlertDialogContent>
      </AlertDialog>
    </div>
  )
}
