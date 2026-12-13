import { expect, it } from 'vitest';
import { getDocByPath, getFlatDocs } from './docs';
import { graphViews } from './graphDashboard';
import { graphPhase } from './graphPhase';
import { defaultGraphPolicy } from './graph';
import roles from '../../../worker/src/graph/role-agents.json';

it('links every Graph phase and reference page from the overview and back', () => {
  const overview = getDocByPath('graph');
  const pages = getFlatDocs().filter(doc => doc.path.startsWith('graph/'));
  expect(pages.slice(0, 4).map(page => page.title)).toEqual(['Plan', 'Execution', 'Grading', 'Recovery']);
  expect(pages.map(page => page.path)).toEqual(overview?.children?.map(child => child.path));
  for (const page of pages) {
    expect(overview?.content).toContain(`(/docs/${page.path})`);
    expect(page.content).toContain('(/docs/graph)');
  }
  for (const page of [overview, ...pages]) {
    for (const [, path] of (page?.content ?? '').matchAll(/\]\(\/docs\/([^)#]+)\)/g)) {
      expect(getDocByPath(path)?.content, path).toBeTruthy();
    }
  }
});

it('covers every dashboard tab and places worker roles under their dashboard phases', () => {
  const dashboard = getDocByPath('graph/dashboard');
  for (const [, label] of graphViews) expect(dashboard?.content).toContain(`| ${label} |`);
  for (const role of Object.keys(roles)) {
    const phase = graphPhase(role).toLowerCase();
    expect(getDocByPath(`graph/${phase}`)?.content).toContain(`**${role}**`);
  }
});

it('matches the Graph limits table to the shared policy defaults', () => {
  const policy = defaultGraphPolicy;
  const limits = getDocByPath('graph/limits')?.content;
  const defaults = {
    'Attempts per assignment': policy.max_attempts,
    'Total attempt budget': policy.attempt_budget,
    'Planning attempt budget': policy.planning_budget,
    'Declared execution cost limit': policy.cost_budget,
    'Reserved recovery cost limit': policy.recovery_budget,
    'Job deadline': `${policy.deadline_ms / 60_000} min`,
    'Candidate TTL': `${policy.ttl_ms / 3_600_000} h`,
    'Maintenance interval': `${policy.maintenance_ms / 60_000} min`,
    'Evidence freshness': `${policy.freshness_ms / 3_600_000} h`,
  };
  for (const [label, value] of Object.entries(defaults)) {
    expect(limits).toContain(`| ${label} | ${value} |`);
  }
});
