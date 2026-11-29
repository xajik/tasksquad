import { id, json, sql, type Data } from '../../store.js'
import { actionLedger, findDuplicate, MAX_OPEN_PROPOSALS_PER_STATE, nearDuplicates, openProposals } from '../../dedup.js'
import { assertPlanActions, executionNodes } from '../shared.js'

import type { AcceptCtx } from './context.js'

export async function acceptPlan(x: AcceptCtx): Promise<void> {
  const { db, g, r, original, d, ops, enqueue, semantic } = x
  await assertPlanActions(db, g.id, d)
  for (const action of d.actions as Data[]) {
    // Dedup before spending a reviewer: an action that restates one already tried is dropped (recorded as
    // rejected), and a state with enough open proposals takes no more until they resolve.
    const proposalId = id()
    const duplicateOf = await findDuplicate(db, g, action, semantic)
    if (duplicateOf || (await openProposals(db, g.id, String(action.from_id))) >= MAX_OPEN_PROPOSALS_PER_STATE) {
      ops.push(
        sql(
          db,
          "INSERT INTO graph_proposals(id,graph_id,source_result_id,content,status,created_at) VALUES(?,?,?,?,'rejected',?)",
          proposalId,
          g.id,
          r.id,
          json({ ...action, duplicate_of: duplicateOf }),
          Date.now()
        )
      )
      continue
    }
    ops.push(
      sql(
        db,
        'INSERT INTO graph_proposals(id,graph_id,source_result_id,content,created_at) VALUES(?,?,?,?,?)',
        proposalId,
        g.id,
        r.id,
        json(action),
        Date.now()
      )
    )
    await enqueue(
      'merge',
      {
        proposal_id: proposalId,
        action,
        existing_states: await executionNodes(db, g.id),
        existing_actions: await actionLedger(db, g.id),
        near_duplicates: await nearDuplicates(db, g, action, semantic)
      },
      { node: original.node_id }
    )
  }
}
