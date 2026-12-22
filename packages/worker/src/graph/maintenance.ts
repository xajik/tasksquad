import type { Env } from '../types.js'
import {
  assignment,
  commit,
  configuration,
  graph,
  rows,
  sql,
  type Assignment,
  type Attempt,
  releaseRecovery
} from './store.js'
import { retryDelay } from './engine.js'
import { DISPATCH_TIMEOUT_MS, hash } from './contracts.js'
import { planContext } from './engine/shared.js'
import { abandonStranded } from './engine/owner.js'
import { reportJob } from './reports.js'

/** What the steps that tried to reach a deactivated node reported (newest first), so a replan builds on
 * the previous run instead of repeating it: execution and recovery results reached through the node's own
 * assignments or the action edges that target it. */
const PRIOR_RESULTS = `(SELECT json_group_array(json(x)) FROM (
  SELECT json_object('role',a.role,'outcome',json_extract(r.parsed,'$.outcome'),
    'decision',json_extract(r.parsed,'$.decision'),'restored',json_extract(r.parsed,'$.restored'),
    'title',json_extract(r.parsed,'$.title'),'description',json_extract(r.parsed,'$.description'),
    'body',substr(json_extract(r.parsed,'$.body'),1,800)) AS x
  FROM graph_results r JOIN graph_attempts t ON t.id=r.attempt_id JOIN graph_assignments a ON a.id=t.assignment_id
  WHERE a.graph_id=n.graph_id AND r.status='accepted' AND a.role IN ('execute','undo','reconcile','continue')
    AND (a.node_id=n.id OR a.edge_id IN (SELECT e.id FROM graph_edges e WHERE e.to_id=n.id))
  ORDER BY r.accepted_at DESC LIMIT 3))`

export async function maintenance(env: Pick<Env, 'DB'>, graphId: string): Promise<void> {
  const db = env.DB,
    g = await graph(db, graphId),
    c = await configuration(db, g),
    now = Date.now()
  // Coalesce legacy, unstarted decomposition revisions. Never cancel an attempt
  // that may already be executing or awaiting review.
  const redundant = await rows<{ id: string }>(
    db,
    `SELECT id FROM graph_assignments
    WHERE graph_id=? AND role='decompose' AND status='pending' AND attempt_count=0
    ORDER BY created_at DESC,id DESC`,
    g.id
  )
  if (redundant.length > 1)
    await commit(
      db,
      g,
      'decomposition_superseded',
      null,
      {},
      redundant
        .slice(1)
        .map((a) =>
          sql(
            db,
            "UPDATE graph_assignments SET status='cancelled',cancel_reason='superseded' WHERE id=?",
            a.id
          )
        )
    )
  const reviews = await rows<{ id: string; status: string; attempt_count: number }>(
    db,
    `SELECT id,status,attempt_count FROM graph_assignments
    WHERE graph_id=? AND role='project' AND json_extract(input,'$.operation')='decomposition_review'
    AND status IN ('pending','running','review','blocked','error','continuation')
    ORDER BY CASE WHEN status='pending' AND attempt_count=0 THEN 1 ELSE 0 END,created_at DESC,id DESC`,
    g.id
  )
  const superseded = reviews.slice(1).filter((a) => a.status === 'pending' && a.attempt_count === 0)
  if (superseded.length)
    await commit(
      db,
      g,
      'decomposition_reviews_superseded',
      null,
      {},
      superseded.map((a) =>
        sql(db, "UPDATE graph_assignments SET status='cancelled',cancel_reason='superseded' WHERE id=?", a.id)
      )
    )
  const expired = await rows<
    Attempt & {
      role: Assignment['role']
      input: string
      node_id: string | null
      edge_id: string | null
      attempt_count: number
      max_attempts: number
    }
  >(
    db,
    `SELECT t.*,a.role,a.input,a.node_id,a.edge_id,a.attempt_count,a.max_attempts FROM graph_attempts t JOIN graph_assignments a ON a.id=t.assignment_id WHERE a.graph_id=? AND t.status IN ('pending','running') AND (t.deadline<=? OR (t.status='pending' AND t.created_at<=?)) AND NOT EXISTS(SELECT 1 FROM graph_results r WHERE r.attempt_id=t.id AND r.status!='stale')`,
    g.id,
    now,
    now - DISPATCH_TIMEOUT_MS
  )
  for (const t of expired) {
    const ops = [
      sql(db, "UPDATE graph_attempts SET status='timeout',completed_at=? WHERE id=?", now, t.id),
      sql(db, "UPDATE tasks SET status='failed',completed_at=? WHERE id=?", now, t.task_id)
    ]
    if (t.role === 'execute' || t.role === 'undo') {
      if (t.session_id) {
        const next = await assignment(
          db,
          g,
          'reconcile',
          {
            interrupted_attempt: t.id,
            session_id: t.session_id,
            task_id: t.task_id,
            plan: JSON.parse(t.input).plan,
            reason: 'deadline_or_stop'
          },
          { parent: t.assignment_id, node: t.node_id, edge: t.edge_id }
        )
        ops.push(
          ...next.statements,
          sql(db, "UPDATE graph_assignments SET status='reconciling' WHERE id=?", t.assignment_id)
        )
      } else
        ops.push(
          sql(
            db,
            'UPDATE graph_assignments SET status=?,available_at=? WHERE id=?',
            t.attempt_count < t.max_attempts && g.status === 'running' ? 'pending' : 'error',
            now + retryDelay(t.attempt_count),
            t.assignment_id
          ),
          sql(db, 'DELETE FROM graph_reservations WHERE attempt_id=?', t.id)
        )
    } else
      ops.push(
        sql(
          db,
          'UPDATE graph_assignments SET status=?,available_at=? WHERE id=?',
          t.attempt_count < t.max_attempts ? 'pending' : 'error',
          now + retryDelay(t.attempt_count),
          t.assignment_id
        ),
        sql(db, 'DELETE FROM graph_reservations WHERE attempt_id=?', t.id)
      )
    if (t.role === 'execute' && !t.session_id)
      ops.push(
        releaseRecovery(db, g.id, Number(JSON.parse(t.input).plan.recovery_cost))
      )
    await commit(db, g, 'timeout', t.id, { phase: t.session_id ? 'execution' : 'dispatch' }, ops)
  }
  // Close ancestors stranded by older successful continuations. A blocked continuation
  // is still the active owner-input path, including when its reply was repaired.
  const continued = await rows<{ id: string }>(
    db,
    `WITH RECURSIVE lineage(ancestor_id, child_id, child_role, child_status) AS (
       SELECT a.id, child.id, child.role, child.status
       FROM graph_assignments a JOIN graph_assignments child ON child.parent_id=a.id
       WHERE a.graph_id=? AND a.status='continuation' AND child.graph_id=a.graph_id AND child.role='continue'
       UNION
       SELECT l.ancestor_id, child.id, child.role, child.status
       FROM lineage l JOIN graph_assignments child ON child.parent_id=l.child_id
       WHERE child.graph_id=? AND (
          (l.child_status='continuation' AND child.role='continue') OR
          (l.child_role='continue' AND l.child_status='accepted' AND child.role='repair' AND child.status='accepted')
       )
     )
     SELECT DISTINCT l.ancestor_id AS id FROM lineage l
     JOIN graph_attempts t ON t.assignment_id=l.child_id
     JOIN graph_results r ON r.attempt_id=t.id
     WHERE l.child_status='accepted' AND r.status='accepted'
       AND json_extract(r.parsed,'$.decision') IN ('resume','restart','replan')`,
    g.id,
    g.id
  )
  if (continued.length) {
    await commit(db, g, 'continuations_reconciled', null, { count: continued.length }, [
      sql(db,
        `UPDATE graph_assignments SET status='cancelled',cancel_reason='continued'
         WHERE graph_id=? AND status='continuation' AND id IN (SELECT value FROM json_each(?))`,
        g.id, JSON.stringify(continued.map(({ id }) => id))
      ),
      sql(db, "UPDATE graph_maintenance SET next_at=MIN(next_at,?) WHERE graph_id=? AND kind='revival'", now, g.id)
    ])
  }
  // Yolo has no owner to answer a blocked step: close stranded chains and replan right away.
  if (g.status === 'running' && c.policy.review === 'yolo' && (await abandonStranded(db, g)))
    await sql(db, "UPDATE graph_maintenance SET next_at=MIN(next_at,?) WHERE graph_id=? AND kind='revival'", now, g.id).run()
  const jobs = await rows<{ kind: string; last_trigger: string | null }>(
    db,
    'SELECT kind,last_trigger FROM graph_maintenance WHERE graph_id=? AND next_at<=?',
    g.id,
    now
  )
  for (const job of jobs) {
    // `manual_pending` is set by run_maintenance; any other due run is the schedule.
    const trigger = job.last_trigger === 'manual_pending' ? 'manual' : 'schedule'
    const record = (outcome: string) =>
      sql(
        db,
        'UPDATE graph_maintenance SET last_run_at=?,last_outcome=?,last_trigger=? WHERE graph_id=? AND kind=?',
        now,
        outcome,
        trigger,
        g.id,
        job.kind
      )
    const ops: D1PreparedStatement[] = [
      sql(
        db,
        'UPDATE graph_maintenance SET next_at=? WHERE graph_id=? AND kind=?',
        now + (job.kind === 'timeout' ? 30_000 : c.policy.maintenance_ms),
        g.id,
        job.kind
      )
    ]
    let outcome = 'nothing_to_do'
    if (job.kind === 'timeout' && expired.length) outcome = `timed_out:${expired.length}`
    if (job.kind === 'cleanup') {
      // Work queued behind a blocked or reconciling step is starved, not stale:
      // expiring it would deactivate healthy nodes until the owner unblocks the graph.
      const stalled = await sql(
        db,
        "SELECT 1 FROM graph_assignments WHERE graph_id=? AND role!='report' AND status IN ('blocked','error','reconciling') LIMIT 1",
        g.id
      ).first()
      if (stalled) outcome = 'skipped_stalled'
      const stale = stalled ? [] : await rows<Assignment>(
        db,
        "SELECT * FROM graph_assignments WHERE graph_id=? AND status='pending' AND role IN ('plan','merge','execute') AND available_at<?",
        g.id,
        now - c.policy.ttl_ms
      )
      if (stale.length) outcome = `expired:${stale.length}`
      for (const a of stale) {
        ops.push(sql(db, "UPDATE graph_assignments SET status='expired' WHERE id=?", a.id))
        if (a.node_id)
          ops.push(
            sql(
              db,
              "INSERT INTO graph_node_states(graph_id,node_id,state,reason,created_at) VALUES(?,?,'deactivated','expired',?)",
              g.id,
              a.node_id,
              now
            )
          )
      }
    }
    if (['revival', 'decomposition'].includes(job.kind) && g.status !== 'running') outcome = 'skipped_not_running'
    if (job.kind === 'revival' && g.status === 'running') {
      const busy = await sql(
        db,
        "SELECT 1 FROM graph_assignments WHERE graph_id=? AND role!='report' AND status IN ('pending','running','review','grading','blocked','continuation','reconciling') LIMIT 1",
        g.id
      ).first()
      if (busy) outcome = 'skipped_busy'
      if (!busy) {
        const paths = (
          await rows<{ prior_results: string | null }>(
            db,
            `SELECT n.id,n.title,n.description,n.body,s.reason,${PRIOR_RESULTS} AS prior_results
             FROM graph_nodes n JOIN graph_node_states s ON s.id=(SELECT MAX(id) FROM graph_node_states WHERE node_id=n.id)
             WHERE n.graph_id=? AND s.state='deactivated' `,
            g.id
          )
        ).map(({ prior_results, ...path }) => ({ ...path, prior_results: JSON.parse(prior_results ?? '[]') }))
        if (paths.length) {
          outcome = `planned:${paths.length}`
          const next = await assignment(db, g, 'plan', {
            task: 'Propose bounded alternatives that advance the graph goal. Use only active observations as action sources. Preserve user gates. Each path lists prior_results from the run that tried it: do not repeat an approach that already failed; address the reported cause or take a different route.',
            goal: g.body,
            success_rule: c.rule,
            paths,
            ...await planContext(db, g.id)
          })
          ops.push(...next.statements)
        }
      }
    }
    if (job.kind === 'decomposition' && g.status === 'running') {
      const busy = await sql(
        db,
        `SELECT 1 FROM graph_assignments WHERE graph_id=?
         AND (role='decompose' OR (role='project' AND json_extract(input,'$.operation')='decomposition_review'))
         AND status IN ('pending','running','review','blocked','error','continuation') LIMIT 1`,
        g.id
      ).first()
      if (busy) outcome = 'skipped_busy'
      if (!busy) {
        const milestones = await rows(
          db,
          `SELECT id,title,description,body FROM graph_nodes n WHERE graph_id=? AND kind='milestone'
           AND NOT EXISTS(SELECT 1 FROM graph_node_states s WHERE s.id=(SELECT MAX(id) FROM graph_node_states WHERE node_id=n.id) AND s.state='deactivated') ORDER BY n.id`,
          g.id
        )
        const evidence = await rows(db, 'SELECT * FROM graph_evidence WHERE graph_id=? AND expires_at>? ORDER BY id', g.id, now)
        const contextHash = await hash(JSON.stringify([c.version, milestones, evidence]))
        const reviewed = await sql(
          db,
          `SELECT 1 FROM graph_assignments WHERE graph_id=? AND role='project'
          AND json_extract(input,'$.review_context_hash')=? AND status NOT IN ('cancelled','expired') LIMIT 1`,
          g.id,
          contextHash
        ).first()
        if (reviewed) {
          await db.batch([ops[0], record('skipped_unchanged')])
          continue
        }
        outcome = 'review_queued'
        const next = await assignment(db, g, 'project', {
          operation: 'decomposition_review',
          review_context_hash: contextHash,
          private_goal: g.body,
          rule: c.rule,
          hierarchy: milestones,
          evidence
        })
        ops.push(
          sql(
            db,
            "INSERT INTO graph_serial_queue(graph_id,kind,work_id,created_at) VALUES(?,'assignment',?,?)",
            g.id,
            next.id,
            Date.now()
          )
        )
        ops.push(...next.statements)
      }
    }
    if (ops.length === 1) {
      await db.batch([ops[0], record(outcome)])
      continue
    }
    ops.push(record(outcome))
    await commit(db, g, `maintenance_${job.kind}`, null, {}, ops)
  }
  // Reports have their own cadence and settings (graph_report_settings), outside the maintenance interval.
  await reportJob(db, await graph(db, g.id), now)
}
