#!/usr/bin/env node
'use strict';
const fs = require('fs');
const path = require('path');
const { createHash } = require('crypto');
const { git, readJson, readText, slashes } = require('./common.js');
const locks = require('./process-lock.js');

const commandId = /^[a-zA-Z0-9_-]+$/;
const finished = c => typeof c?.id === 'string' && commandId.test(c.id) && c.report && typeof c.finished === 'string';
const ticketNumbers = c => (c.tickets || []).filter(n => Number.isSafeInteger(n) && n > 0);

function notifications(runs, board) {
  const notices = board.commands.filter(c => finished(c) && Number.isSafeInteger(c.manual_checks)).map(c => {
    const tickets = ticketNumbers(c);
    const subject = tickets.map(n => '#' + n).join(', ');
    const count = c.manual_checks;
    return { key: c.id, line: subject + ' finished, ' + count + ' ' + (count === 1 ? 'check' : 'checks') + ' for you' };
  });
  const old = path.join(runs, 'state.json');
  if (fs.existsSync(old)) {
    const state = readJson(old);
    const left = Array.isArray(state?.tickets) && state.tickets.filter(t => !['done', 'blocked', 'skipped'].includes(t?.status));
    if (!left || left.length) {
      const key = 'legacy-' + createHash('sha256').update(readText(old)).digest('hex');
      notices.push({ key, line: left
        ? 'An unfinished Factory run from an older version is saved in .factory/runs/state.json (' +
          left.length + (left.length === 1 ? ' ticket' : ' tickets') + ' left).'
        : 'Factory found unreadable run state from an older version in .factory/runs/state.json.' });
    }
  }
  return notices.filter(n => !fs.existsSync(path.join(runs, 'notices', n.key)));
}

function hook(runs, board, input) {
  if (input.hook_event_name === 'UserPromptSubmit') {
    if (/\breports?\b/i.test(input.prompt || '') && board.commands.some(finished)) {
      console.log('If the user is asking for the Factory combined report, run node "' + slashes(__filename) +
        '" report. An optional command ID selects an earlier report.');
    }
    if (/^\s*cancel (?:the )?(?:factory )?shutdown[.!]?\s*$/i.test(input.prompt || '') &&
        fs.existsSync(path.join(runs, 'shutdown.json'))) {
      console.log('To cancel the requested Factory shutdown, run node "' +
        slashes(path.join(__dirname, 'shutdown-guard.js')) + '" cancel from the project.');
    }
    return;
  }
  const folder = path.join(runs, 'notices');
  const session = input.session_id;
  const claimPath = n => path.join(folder, n.key + '.claim');
  const release = n => {
    const file = claimPath(n);
    if (readText(file) === session && session) fs.rmSync(file, { force: true });
  };
  if (input.hook_event_name === 'SessionEnd') {
    for (const n of notifications(runs, board)) release(n);
    return;
  }
  if (input.hook_event_name !== 'Stop' || !session) return;
  const notices = notifications(runs, board);
  if (!notices.length) return;
  const tail = (input.last_assistant_message || '').trimEnd().split(/\r?\n/);
  const delivered = new Set();
  const recent = [...notices].reverse();
  for (let i = tail.length - 1; i >= 0; i--) {
    const notice = recent.find(n => !delivered.has(n) && n.line === tail[i].trim());
    if (!notice) break;
    delivered.add(notice);
  }
  if (delivered.size) {
    fs.mkdirSync(folder, { recursive: true });
    for (const n of delivered) {
      try { fs.closeSync(fs.openSync(path.join(folder, n.key), 'wx')); }
      catch (e) { if (e.code !== 'EEXIST') throw e; }
      release(n);
    }
  }
  const pending = notices.filter(n => !delivered.has(n));
  if (input.stop_hook_active) {
    for (const n of pending) release(n);
    return;
  }
  if (!pending.length) return;
  fs.mkdirSync(folder, { recursive: true });
  const claimed = pending.filter(n => claim(claimPath(n), session) && !fs.existsSync(path.join(folder, n.key)));
  if (claimed.length) {
    console.log(JSON.stringify({ decision: 'block', reason: 'Finish your reply with exactly the following Factory notices, one per line. Keep them as plain text. The full report is shown only on request.\n' +
      claimed.map(n => n.line).join('\n') }));
  }
}

function claim(file, session) {
  // SessionEnd releases claims on a normal close. A short lifetime also recovers from a crash.
  const expired = stat => stat && Date.now() - stat.mtimeMs > 120000;
  if (expired(fs.statSync(file, { throwIfNoEntry: false }))) {
    if (expired(fs.statSync(file, { throwIfNoEntry: false }))) fs.rmSync(file, { force: true });
  }
  try { fs.writeFileSync(file, session, { flag: 'wx' }); return true; }
  catch (e) { if (e.code !== 'EEXIST') throw e; }
  return readText(file) === session;
}

const [action, id] = process.argv.slice(2);
const input = action === 'hook' ? readJson(0) : null;
// Hooks also run in headless worker sessions. Only the user's session delivers notices.
if (action === 'hook' && (!input?.cwd || process.env.FACTORY_WORKER)) process.exit(0);
const root = git(input?.cwd || process.cwd(), 'rev-parse', '--show-toplevel');
if (!root.ok || /[\\/]\.factory[\\/]worktrees[\\/]/i.test(root.out)) process.exit(action === 'hook' ? 0 : 1);
const runs = path.join(root.out, '.factory', 'runs');
const saved = readJson(path.join(runs, 'status', 'board.json'));
const board = Array.isArray(saved?.commands) ? saved : { commands: [] };
if (action === 'hook') hook(runs, board, input);
else if (action === 'status') {
  // The board still names a scheduler that was killed, so ask its lock.
  const by = locks.holder(path.join(runs, 'scheduler.lock'));
  console.log(JSON.stringify({ scheduler_running: by === 'unreadable' ? 'unknown' : by === 'owner', updated: board.updated || null,
    commands: board.commands.map(({ archived, ...c }) => c), tickets: board.tickets || [] }, null, 2));
}
else if (action === 'report') {
  const command = board.commands.filter(c => finished(c) && (!id || c.id === id))
    .sort((a, b) => a.finished.localeCompare(b.finished)).at(-1);
  const text = command && readText(path.join(runs, 'commands', command.id, 'report.md'));
  if (text) process.stdout.write(text);
  else { console.error('No completed Factory report found.'); process.exitCode = 1; }
}
