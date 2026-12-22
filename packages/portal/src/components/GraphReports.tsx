import { useCallback, useEffect, useState } from 'react'
import { ChevronDown, ChevronRight } from 'lucide-react'
import type { Agent } from '@/lib/api'
import {
  defaultReportSettings,
  graphApi,
  REPORT_MAX_MS,
  REPORT_MIN_MS,
  type GraphReport,
  type GraphReportSettings,
  type GraphReportStatus,
  type GraphSnapshot
} from '@/lib/graph'
import { errorText } from '@/lib/graphError'
import { stamp } from '@/lib/graphWork'
import { Button } from './ui/button'
import { Input } from './ui/input'
import { Label } from './ui/label'
import { LabelText } from './FieldHelp'
import MessageMarkdown from './MessageMarkdown'
import { DashboardPanel } from './GraphDashboardPanels'

type Command = (action: string, data?: unknown) => Promise<boolean>

const UNITS = [
  ['minutes', 60_000],
  ['hours', 3_600_000],
  ['days', 86_400_000]
] as const
type Unit = (typeof UNITS)[number][0]
const unitMs = (unit: Unit) => UNITS.find(([u]) => u === unit)![1]
/** The largest unit that shows the interval as a whole number. */
const bestUnit = (ms: number): Unit => (ms % 86_400_000 === 0 ? 'days' : ms % 3_600_000 === 0 ? 'hours' : 'minutes')

export function cadenceLabel(ms: number): string {
  const unit = bestUnit(ms),
    n = ms / unitMs(unit)
  return n === 1 ? `every ${unit.slice(0, -1)}` : `every ${n} ${unit}`
}

export const reportCadenceError = (ms: number) =>
  !Number.isFinite(ms) || ms < REPORT_MIN_MS || ms > REPORT_MAX_MS
    ? 'Choose a cadence between 30 minutes and 90 days.'
    : ''

/** Enable toggle, cadence and reporting agent: shared by New graph and Graph settings. */
export function ReportFields({
  value,
  onChange,
  agents,
  grader
}: {
  value: GraphReportSettings
  onChange: (value: GraphReportSettings) => void
  agents: Agent[]
  grader: string
}) {
  const [unit, setUnit] = useState<Unit>(() => bestUnit(value.interval_ms))
  const amount = value.interval_ms / unitMs(unit)
  const error = value.enabled ? reportCadenceError(value.interval_ms) : ''
  return (
    <fieldset className="space-y-3 rounded border p-3">
      <legend className="px-1 text-sm font-medium">Reports</legend>
      <Label className="inline-flex items-center gap-2">
        <input
          type="checkbox"
          checked={value.enabled}
          onChange={(e) =>
            onChange({ ...value, enabled: e.target.checked, agent_id: value.agent_id ?? (grader || null) })
          }
        />
        <LabelText field="reports_enabled">Write progress reports</LabelText>
      </Label>
      {value.enabled && (
        <div className="grid gap-4 sm:grid-cols-2">
          <Label className="grid min-w-0 gap-2">
            <LabelText field="reports_interval">Cadence</LabelText>
            <div className="flex gap-2">
              <Input
                type="number"
                min={1}
                step={1}
                aria-label="Report cadence amount"
                value={Number.isFinite(amount) ? amount : ''}
                onChange={(e) => onChange({ ...value, interval_ms: Math.round(Number(e.target.value) * unitMs(unit)) })}
              />
              <select
                aria-label="Report cadence unit"
                className="h-9 rounded-md border bg-background px-2"
                value={unit}
                onChange={(e) => {
                  const next = e.target.value as Unit
                  setUnit(next)
                  onChange({ ...value, interval_ms: Math.round(amount * unitMs(next)) })
                }}
              >
                {UNITS.map(([u]) => (
                  <option key={u} value={u}>
                    {u}
                  </option>
                ))}
              </select>
            </div>
            {error && <span className="text-xs text-status-danger">{error}</span>}
          </Label>
          <Label className="grid min-w-0 gap-2">
            <LabelText field="reports_agent">Reporting agent</LabelText>
            <select
              className="h-9 w-full min-w-0 rounded-md border bg-background px-2"
              value={value.agent_id ?? grader ?? ''}
              onChange={(e) => onChange({ ...value, agent_id: e.target.value || null })}
              required
            >
              <option value="">Select agent</option>
              {agents.map((a) => (
                <option key={a.id} value={a.id}>
                  {a.name}
                </option>
              ))}
            </select>
          </Label>
        </div>
      )}
    </fieldset>
  )
}

/** Report settings inside Graph settings. Saved on their own: no pause and no configuration revision. */
export function ReportSettingsSection({
  current,
  isMaintainer,
  busy,
  agents,
  command
}: {
  current: GraphSnapshot
  isMaintainer: boolean
  busy: boolean
  agents: Agent[]
  command: Command
}) {
  const saved = current.report_settings ?? defaultReportSettings
  const [value, setValue] = useState<GraphReportSettings>(saved)
  const readOnly = current.status === 'stopped' || !isMaintainer
  const changed =
    value.enabled !== saved.enabled || value.interval_ms !== saved.interval_ms || value.agent_id !== saved.agent_id
  return (
    <div className="space-y-2">
      <fieldset disabled={readOnly}>
        <ReportFields value={readOnly ? saved : value} onChange={setValue} agents={agents} grader={current.config.policy.grader} />
      </fieldset>
      {!readOnly && (
        <div className="flex items-center gap-2">
          <Button
            variant="outline"
            disabled={busy || !changed || (value.enabled && !!reportCadenceError(value.interval_ms))}
            onClick={() =>
              command('report_settings', {
                reports: { enabled: value.enabled, interval_ms: value.interval_ms, agent_id: value.agent_id }
              })
            }
          >
            Save report settings
          </Button>
          <span className="text-xs text-muted-foreground">Applies right away, even while the graph runs.</span>
        </div>
      )}
    </div>
  )
}

const STATUS: Record<GraphReportStatus, { label: string; className: string }> = {
  on_track: { label: 'On track', className: 'bg-status-success/10 text-status-success' },
  at_risk: { label: 'At risk', className: 'bg-status-warning/10 text-status-warning' },
  off_track: { label: 'Off track', className: 'bg-status-danger/10 text-status-danger' },
  achieved: { label: 'Achieved', className: 'bg-status-info/10 text-status-info' },
  unknown: { label: 'Unknown', className: 'bg-muted text-muted-foreground' }
}

function StatusBadge({ status }: { status: GraphReportStatus }) {
  const s = STATUS[status] ?? STATUS.unknown
  return <span className={`shrink-0 rounded px-2 py-0.5 text-xs font-medium ${s.className}`}>{s.label}</span>
}

/** Human wording for the last scheduled report run. */
export function reportOutcome(outcome: string | null | undefined): string {
  switch (outcome) {
    case undefined:
    case null:
      return 'No report yet'
    case 'queued':
    case 'manual_pending':
      return 'Report in progress'
    case 'reported':
      return 'Report written'
    case 'skipped_unchanged':
      return 'No changes since last report'
    case 'skipped_busy':
      return 'Skipped: the previous report is still running'
    case 'failed':
      return 'The last report failed; the next one runs on schedule'
    default:
      return outcome
  }
}

function List({ title, items }: { title: string; items: string[] }) {
  if (!items?.length) return null
  return (
    <section>
      <h5 className="mb-1 text-xs font-semibold uppercase tracking-wide text-muted-foreground">{title}</h5>
      <ul className="list-disc space-y-1 pl-5">
        {items.map((item, i) => (
          <li key={i}>{item}</li>
        ))}
      </ul>
    </section>
  )
}

function ReportCard({
  report,
  graph,
  agents,
  open,
  toggle
}: {
  report: GraphReport
  graph: GraphSnapshot
  agents: Agent[]
  open: boolean
  toggle: () => void
}) {
  const goalTitle = (id: string) => graph.nodes.find((n) => n.id === id)?.title ?? id
  const Chevron = open ? ChevronDown : ChevronRight
  return (
    <article className="rounded border" aria-label={report.title}>
      <button
        type="button"
        className="flex w-full items-start gap-3 p-4 text-left hover:bg-muted/30"
        aria-expanded={open}
        onClick={toggle}
      >
        <Chevron className="mt-0.5 h-4 w-4 shrink-0 text-muted-foreground" />
        <div className="min-w-0 flex-1">
          <div className="flex flex-wrap items-center gap-2">
            <h4 className="font-medium">{report.title}</h4>
            <StatusBadge status={report.overall} />
          </div>
          <p className="mt-1 text-xs text-muted-foreground">
            {stamp(report.created_at)}
            {report.period_start ? ` · covers since ${stamp(report.period_start)}` : ' · first report'}
            {report.agent_id ? ` · ${agents.find((a) => a.id === report.agent_id)?.name ?? report.agent_id}` : ''}
          </p>
          <p className="mt-2 text-sm">{report.summary}</p>
        </div>
      </button>
      {open && (
        <div className="space-y-4 border-t p-4 text-sm">
          {report.goals?.length > 0 && (
            <section>
              <h5 className="mb-2 text-xs font-semibold uppercase tracking-wide text-muted-foreground">Goals</h5>
              <ul className="space-y-2">
                {report.goals.map((g) => (
                  <li key={g.goal_id} className="grid gap-1">
                    <div className="flex items-center gap-2">
                      <span className="min-w-0 flex-1 truncate">{goalTitle(g.goal_id)}</span>
                      <StatusBadge status={g.status} />
                      <span className="w-10 text-right tabular-nums text-muted-foreground">
                        {Math.round(g.progress * 100)}%
                      </span>
                    </div>
                    <div className="h-1.5 rounded bg-muted" aria-hidden>
                      <div className="h-1.5 rounded bg-primary" style={{ width: `${Math.round(g.progress * 100)}%` }} />
                    </div>
                    {g.note && <p className="text-xs text-muted-foreground">{g.note}</p>}
                  </li>
                ))}
              </ul>
            </section>
          )}
          <List title="Changes since last report" items={report.changes_since_last} />
          <List title="Risks" items={report.risks} />
          <List title="Next steps" items={report.next_steps} />
          {report.body && <MessageMarkdown content={report.body} />}
        </div>
      )}
    </article>
  )
}

/** The Reports tab: schedule status and every report, newest first. */
export function GraphReports({
  teamId,
  graph,
  agents,
  isMaintainer,
  busy,
  command
}: {
  teamId: string
  graph: GraphSnapshot
  agents: Agent[]
  isMaintainer: boolean
  busy: boolean
  command: Command
}) {
  const settings = graph.report_settings ?? defaultReportSettings
  const [reports, setReports] = useState<GraphReport[]>([]),
    [hasMore, setHasMore] = useState(false),
    [loading, setLoading] = useState(false),
    [error, setError] = useState(''),
    [open, setOpen] = useState<string | null>(null)
  const load = useCallback(
    async (before?: number) => {
      setLoading(true)
      setError('')
      try {
        const page = await graphApi.reports(teamId, graph.id, before)
        setReports((current) => (before ? [...current, ...page.reports] : page.reports))
        setHasMore(page.has_more)
        if (!before && page.reports[0]) setOpen((o) => o ?? page.reports[0].id)
      } catch (e) {
        setError(errorText(e))
      } finally {
        setLoading(false)
      }
    },
    [teamId, graph.id]
  )
  // Refetch the first page whenever a new report lands; the snapshot carries only its timestamp.
  useEffect(() => {
    void load()
  }, [load, graph.latest_report_at])
  const canGenerate = isMaintainer && settings.enabled && graph.status === 'running'
  return (
    <DashboardPanel
      title="Reports"
      description="Progress reports from the reporting agent, newest first. Each compares the graph with the previous report."
    >
      <div className="mb-4 flex flex-col gap-2 rounded border bg-muted/30 p-3 text-sm sm:flex-row sm:items-center">
        <div className="min-w-0 flex-1">
          {settings.enabled ? (
            <>
              <p className="font-medium">
                Reports {cadenceLabel(settings.interval_ms)} by{' '}
                {agents.find((a) => a.id === settings.agent_id)?.name ?? 'the grading agent'}
              </p>
              <p className="text-xs text-muted-foreground">
                {settings.last_run_at ? `Last check ${stamp(settings.last_run_at)} · ` : ''}
                {reportOutcome(settings.last_outcome)}
                {graph.status === 'running'
                  ? settings.next_at
                    ? ` · Next ${stamp(settings.next_at)}`
                    : ''
                  : ' · Paused until the graph runs'}
              </p>
            </>
          ) : (
            <p className="text-muted-foreground">
              Reports are off. {isMaintainer ? 'Turn them on in Graph settings.' : 'An owner or maintainer can turn them on.'}
            </p>
          )}
        </div>
        {canGenerate && (
          <Button
            size="sm"
            variant="outline"
            disabled={busy || settings.last_outcome === 'queued' || settings.last_outcome === 'manual_pending'}
            title="Write a report now, even if nothing changed."
            onClick={() => command('report_now')}
          >
            Generate now
          </Button>
        )}
      </div>
      {error && (
        <p role="alert" className="mb-3 text-sm text-status-danger">
          {error}
        </p>
      )}
      <div className="space-y-3">
        {reports.map((r) => (
          <ReportCard
            key={r.id}
            report={r}
            graph={graph}
            agents={agents}
            open={open === r.id}
            toggle={() => setOpen(open === r.id ? null : r.id)}
          />
        ))}
        {!reports.length && !loading && !error && (
          <p className="py-6 text-center text-sm text-muted-foreground">No reports yet.</p>
        )}
        {hasMore && (
          <Button
            variant="outline"
            size="sm"
            disabled={loading}
            onClick={() => load(reports[reports.length - 1]?.created_at)}
          >
            {loading ? 'Loading…' : 'Load older reports'}
          </Button>
        )}
      </div>
    </DashboardPanel>
  )
}
