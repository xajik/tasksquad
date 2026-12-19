// Regenerates Tests/TaskSquadPortalTests/Fixtures/graph-layout-golden.json from the web's
// layout so GraphLayoutTests can prove the Swift port places everything identically.
//   bun packages/mobile/TaskSquadPortal/scripts/graph-layout-golden.ts
import { writeFileSync } from 'node:fs'
import { layoutGraph, projectionRoute, resolveCollisions, type LayoutEdge, type LayoutNode } from '../../../portal/src/lib/graphLayout'

const node = (id: string, kind = 'observed', created_at = 0): LayoutNode => ({ id, kind, created_at })
const edge = (id: string, from_id: string, to_id: string, lineage = false): LayoutEdge => ({ id, from_id, to_id, lineage })

// A deterministic pseudo-random graph: goal hierarchy plus a branching execution DAG with joins.
let seed = 7
const random = () => ((seed = (seed * 1103515245 + 12345) % 2147483648) / 2147483648)
const big: { nodes: LayoutNode[]; edges: LayoutEdge[] } = { nodes: [node('goal', 'goal')], edges: [] }
for (let i = 0; i < 4; i++) {
  big.nodes.push(node(`m${i}`, 'milestone', i + 1))
  big.edges.push(edge(`h${i}`, i ? `m${Math.floor(random() * i)}` : 'goal', `m${i}`, true))
}
for (let i = 0; i < 22; i++) big.nodes.push(node(`n${String(i).padStart(2, '0')}`, i ? 'outcome' : 'observed', 10 + i))
for (let i = 1; i < 22; i++) {
  const from = Math.floor(random() * i)
  big.edges.push(edge(`e${String(i).padStart(2, '0')}`, `n${String(from).padStart(2, '0')}`, `n${String(i).padStart(2, '0')}`))
  if (random() < 0.3) {
    const other = Math.floor(random() * i)
    big.edges.push(edge(`j${String(i).padStart(2, '0')}`, `n${String(other).padStart(2, '0')}`, `n${String(i).padStart(2, '0')}`))
  }
}

const cases: { name: string; nodes: LayoutNode[]; edges: LayoutEdge[]; guidance: boolean; overrides?: [string, { x: number; y: number }][]; projection?: [string, string]; move?: [string, { x: number; y: number }] }[] = [
  {
    name: 'hierarchy',
    nodes: [node('goal', 'goal'), node('m1', 'milestone'), node('m2', 'milestone'), ...['a', 'b', 'c', 'd'].map((id) => node(id))],
    edges: [edge('g1', 'goal', 'm1', true), edge('g2', 'm1', 'm2', true), edge('ab', 'a', 'b'), edge('bc', 'b', 'c'), edge('cd', 'c', 'd'), edge('ad', 'a', 'd')],
    guidance: true,
    projection: ['d', 'goal']
  },
  {
    name: 'dense',
    nodes: Array.from({ length: 12 }, (_, i) => node(String(i), 'outcome', i)),
    edges: [
      ...Array.from({ length: 8 }, (_, i) => edge(`branch-${i}`, '0', String(i + 1))),
      edge('join-a', '2', '9'), edge('join-b', '7', '9'), edge('long', '0', '9'), edge('cycle', '9', '0'),
      edge('parallel', '0', '1'), edge('self', '4', '4'), edge('separate', '10', '11')
    ],
    guidance: false
  },
  {
    name: 'manual',
    nodes: [node('a'), node('b', 'outcome', 1), node('c', 'outcome', 2)],
    edges: [edge('ab', 'a', 'b'), edge('ac', 'a', 'c')],
    guidance: true,
    overrides: [['b', { x: 700, y: 400 }]],
    move: ['c', { x: 60, y: 60 }]
  },
  { name: 'big', ...big, guidance: true, projection: ['n21', 'goal'], move: ['n05', { x: 50, y: 50 }] }
]

const out = cases.map((c) => {
  const layout = layoutGraph(c.nodes, c.edges, c.guidance, new Map(c.overrides ?? []))
  return {
    ...c,
    overrides: Object.fromEntries(c.overrides ?? []),
    order: [...layout.positions.keys()],
    positions: Object.fromEntries(layout.positions),
    edgeOrder: [...layout.edges.keys()],
    routes: Object.fromEntries(layout.edges),
    bounds: layout.bounds,
    projectionPoints: c.projection ? projectionRoute(layout, ...c.projection) : null,
    moved: c.move ? resolveCollisions(layout.positions, c.move[0], c.move[1]) : null
  }
})
writeFileSync(new URL('../Tests/TaskSquadPortalTests/Fixtures/graph-layout-golden.json', import.meta.url), JSON.stringify(out, null, 1) + '\n')
console.log(`wrote ${out.length} cases`)
