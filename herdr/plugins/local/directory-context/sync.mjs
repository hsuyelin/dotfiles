import { execFileSync } from 'node:child_process';
import { basename } from 'node:path';
import { pathToFileURL } from 'node:url';

const source = 'dotfiles:directory-context';

function directoryName(cwd) {
  if (!cwd) return null;
  const value = (basename(cwd) || '/').replace(/\p{Cc}/gu, '').trim();
  return [...value].slice(0, 80).join('') || null;
}

export function directoryUpdates(snapshot, current) {
  const panes = new Map(snapshot.panes.map(pane => [pane.pane_id, pane]));
  const layouts = new Map(snapshot.layouts.map(layout => [layout.tab_id, layout]));
  const updates = [];
  const directory = pane => directoryName(
    current?.pane_id === pane.pane_id
      ? current.cwd
      : pane.foreground_cwd || pane.cwd,
  );

  for (const pane of panes.values()) {
    const value = directory(pane);
    if ((pane.tokens?.directory ?? null) !== value) {
      updates.push({ kind: 'pane', id: pane.pane_id, token: 'directory', value });
    }
  }
  for (const workspace of snapshot.workspaces) {
    const layout = layouts.get(workspace.active_tab_id);
    const pane = panes.get(layout?.focused_pane_id);
    const name = pane ? directory(pane) : null;
    const value = name?.toLowerCase() === workspace.label?.toLowerCase() ? null : name;
    if ((workspace.tokens?.active_directory ?? null) !== value) {
      updates.push({
        kind: 'workspace', id: workspace.workspace_id,
        token: 'active_directory', value,
      });
    }
  }
  return updates;
}

function herdr(...args) {
  const output = execFileSync(process.env.HERDR_BIN_PATH || 'herdr', args, {
    encoding: 'utf8', maxBuffer: 8 * 1024 * 1024, timeout: 5000,
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  // Metadata writes succeed silently; inspection commands return JSON.
  return output.trim() ? JSON.parse(output).result : undefined;
}

function main() {
  if (process.env.HERDR_ENV !== '1') return;
  // Capture before reading state so an older snapshot cannot overwrite a newer one.
  const seq = String(process.hrtime.bigint() / 1000n);
  let current;
  if (process.argv[2] === '--current-cwd') {
    const { pane } = herdr('pane', 'current', '--current');
    current = { pane_id: pane.pane_id, cwd: process.argv[3] };
  }
  const { snapshot } = herdr('api', 'snapshot');
  for (const update of directoryUpdates(snapshot, current)) {
    const args = [
      update.kind, 'report-metadata', update.id, '--source', source, '--seq', seq,
      ...(update.value === null
        ? ['--clear-token', update.token]
        : ['--token', `${update.token}=${update.value}`]),
    ];
    try {
      herdr(...args);
    } catch (error) {
      // A pane can close between the snapshot and its metadata report.
      const response = error.stdout?.toString() || error.stderr?.toString();
      if (!response || !['pane_not_found', 'workspace_not_found'].includes(
        JSON.parse(response).error?.code,
      )) throw error;
    }
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main();
}
