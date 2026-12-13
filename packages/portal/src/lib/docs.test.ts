import { expect, it } from 'vitest';
import { getDocByPath, getFlatDocs } from './docs';

it('keeps the Graph overview and its phase pages linked and searchable', () => {
  const overview = getDocByPath('graph');
  const phases = ['plan', 'execution', 'grading', 'recovery'].map(name => `graph/${name}`);
  expect(overview?.children?.map(child => child.path)).toEqual(phases);

  const paths = getFlatDocs().map(doc => doc.path);
  expect(paths).toContain('graph');
  for (const path of phases) {
    expect(paths).toContain(path);
    expect(overview?.content).toContain(`(/docs/${path})`);
    expect(getDocByPath(path)?.content).toContain('(/docs/graph)');
  }
});
