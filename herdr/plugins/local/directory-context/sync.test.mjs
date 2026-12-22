import assert from 'node:assert/strict';
import { test } from 'node:test';
import { directoryUpdates } from './sync.mjs';

function fourTabs() {
  return {
    panes: ['alpha', 'beta', 'gamma', 'delta'].map((name, i) => ({
      pane_id: `space:p${i}`, tab_id: `space:t${i}`, workspace_id: 'space',
      cwd: '/repo/original', foreground_cwd: `/repo/${name}`,
    })),
    layouts: [0, 1, 2, 3].map(i => ({
      tab_id: `space:t${i}`, focused_pane_id: `space:p${i}`,
    })),
    workspaces: [{ workspace_id: 'space', active_tab_id: 'space:t0' }],
  };
}

const spaceDirectory = snapshot => directoryUpdates(snapshot)
  .find(update => update.kind === 'workspace')?.value;

test('Space hides matching directory names case-insensitively without hiding agent directories', () => {
  for (const label of ['alpha', 'ALPHA', 'AlPhA']) {
    const snapshot = fourTabs();
    snapshot.workspaces[0].label = label;
    snapshot.workspaces[0].tokens = { active_directory: 'alpha' };
    const updates = directoryUpdates(snapshot);
    assert.equal(updates.find(update => update.kind === 'workspace').value, null);
    assert.equal(updates.find(update => update.id === 'space:p0').value, 'alpha');
    snapshot.workspaces[0].tokens = {};
    assert.equal(spaceDirectory(snapshot), undefined);
    snapshot.workspaces[0].active_tab_id = 'space:t1';
    assert.equal(spaceDirectory(snapshot), 'beta');
    snapshot.workspaces[0].active_tab_id = 'space:t0';
    snapshot.workspaces[0].label = 'renamed';
    assert.equal(spaceDirectory(snapshot), 'alpha');
  }
});

test('four agents in one Space retain four independent pane directories', () => {
  const snapshot = fourTabs();
  assert.deepEqual(directoryUpdates(snapshot).filter(update => update.kind === 'pane')
    .map(({ id, value }) => [id, value]), [
    ['space:p0', 'alpha'], ['space:p1', 'beta'],
    ['space:p2', 'gamma'], ['space:p3', 'delta'],
  ]);
  for (let i = 0; i < 4; i++) {
    snapshot.workspaces[0].active_tab_id = `space:t${i}`;
    assert.equal(spaceDirectory(snapshot), ['alpha', 'beta', 'gamma', 'delta'][i]);
  }
});

test('Space follows the selected pane rather than the first pane of a split tab', () => {
  const snapshot = fourTabs();
  snapshot.layouts[0].focused_pane_id = 'space:p3';
  assert.equal(spaceDirectory(snapshot), 'delta');
});

test('shell directory report wins over a not-yet-updated runtime cwd', () => {
  const snapshot = fourTabs();
  const updates = directoryUpdates(snapshot, { pane_id: 'space:p0', cwd: '/new/path with spaces/中文目录' });
  assert.equal(updates.find(update => update.id === 'space:p0').value, '中文目录');
  assert.equal(updates.find(update => update.kind === 'workspace').value, '中文目录');
  assert.equal(updates.find(update => update.id === 'space:p1').value, 'beta');
});

test('missing cwd clears old directory, root remains visible, values obey metadata limits', () => {
  const snapshot = fourTabs();
  snapshot.panes[0] = { ...snapshot.panes[0], cwd: null, foreground_cwd: null, tokens: { directory: 'stale' } };
  snapshot.workspaces[0].tokens = { active_directory: 'stale' };
  snapshot.panes[1].foreground_cwd = '/';
  snapshot.panes[2].foreground_cwd = `/repo/${'长'.repeat(90)}`;
  snapshot.panes[3].foreground_cwd = '/repo/line\nbreak';
  const values = directoryUpdates(snapshot).map(update => update.value);
  assert.deepEqual(values, [null, '/', '长'.repeat(80), 'linebreak', null]);
});

test('unchanged metadata produces no writes and pane moves update their new Space', () => {
  const snapshot = fourTabs();
  for (const pane of snapshot.panes) pane.tokens = { directory: pane.foreground_cwd.split('/').at(-1) };
  snapshot.workspaces[0].tokens = { active_directory: 'alpha' };
  assert.deepEqual(directoryUpdates(snapshot), []);
  snapshot.panes[3] = { ...snapshot.panes[3], pane_id: 'other:p0', workspace_id: 'other', tab_id: 'other:t0' };
  snapshot.layouts.push({ tab_id: 'other:t0', focused_pane_id: 'other:p0' });
  snapshot.workspaces.push({ workspace_id: 'other', active_tab_id: 'other:t0' });
  assert.deepEqual(directoryUpdates(snapshot), [
    { kind: 'workspace', id: 'other', token: 'active_directory', value: 'delta' },
  ]);
});
