#!/usr/bin/env node
// scheduler.js: run queued tickets in the background, side by side up to max_parallel_tickets, and merge
// each one that passes. Merges happen one at a time. A ticket starts when its blockers are merged and the
// tickets it was told to wait for are too; a ticket whose blocker is blocked keeps waiting, and one whose
// blocker is open and not queued isn't started, both saying why on the board.
//
// Usage (from the project's main folder):
//   node scheduler.js queue [--parent <expanded-parent>]... [--wait <ticket>:<other>[:<files>]]... <ticket>...
//                                          queue these tickets as one command for the branch you are on.
//                                          --wait says <ticket> waits for <other> to be merged because both
//                                          change the same part of <files> (comma-separated)
//   node scheduler.js resume               go on with what is left, such as a merge your files were in the way of
//   node scheduler.js fix <ticket> [--still] [--saved]
//                                          a play-test fix: run a merged ticket again to fix what the user said
//                                          about it, which is on stdin, word for word. --still: the last fix was
//                                          for the same problem, and it is still wrong. --saved: read no stdin;
//                                          they are saved already (directions.js add), and not in the merged work
// Queue, resume and fix accept --mode <auto|light|full>, --engine <role>=<name> (repeatable),
// --fallback <name>, --watch or --no-watch, --shutdown, and --usage-since <epoch seconds>.
// Queue also accepts --ready-only <ticket> and --explicit <ticket> in place of bare ticket numbers.
// Resume accepts --current-branch to limit recovery to the branch checked out here.
//
// Each writes one request file to .factory/runs/requests/, starts the scheduler if it isn't running, and
// prints one JSON line:
//   {"ok":true,"request":"<id>","scheduler":<process id>,"board":"<path>","warning":null}
//   {"ok":false,"refused":"lock|setup","problem":"...","how_to_clear":["..."]}
// fix adds "attempt", and can also be refused as "ticket", when that can't be fixed now, or as "attempts", after
// two attempts at the same problem, with what was done in "tried". Its words are not saved then.
// Exit codes: 0 asked, 1 refused (a request that was written is kept, and carried out by the next scheduler),
// 2 bad usage. A request is { "version": 1, "kind": "queue", "tickets": [12, 13], "work_branch": "...",
// "ready_again": [13] (merged tickets that have the ready label again),
// "waits": [{ "ticket": 13, "after": 12, "files": ["src/a.js"] }] } or { "version": 1, "kind": "resume" },
// or { "version": 1, "kind": "fix", "tickets": [12], "still": false, "work_branch": "..." }.
//
// The scheduler is a process of its own that goes on when the session that started it closes. For each
// ticket it starts a runner (ticket-runner.js) and merges the ticket when that ends as done (see
// merge-ticket.js). It doesn't judge a failing suite: the ticket's runner does. A conflict or new suite
// failures go back to that runner, which judges them, fixes them and has the fix reviewed; after two failed
// tries the ticket is blocked, which leaves the work branch as it was. A ticket that is already on the board
// is not queued twice, unless it ended as blocked or out of usage; if only its merge had failed, only that
// is done again. When an engine runs out of usage the other runners switch on their next step (see
// engine-usage.js). No other ticket is started until the next request. Resume resets the recorded outages, and so
// does queue when no ticket is being worked on. It ends when nothing can go on, and a new one continues from the board. Nothing is pushed.
//
// Writes, under .factory/runs/:
//   status/board.json   every ticket and command; only the scheduler writes it, whole. See newBoard and queue
//   scheduler.lock      the live scheduler (see process-lock.js); removed at the end
//   scheduler.log       what it did
//   commands/<id>/report.md  one report after Docs and GitHub updates
//   <ticket>/report.md  again, once the ticket is merged or its merge failed
//   <ticket>/merge-<n>.*  the suite after a merge (see run-step.sh --role suite)
//
// Environment: as ticket-runner.js. Runners get the environment of the command that started the scheduler.

'use strict';
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { spawn, execFile } = require('child_process');
const locks = require('./process-lock.js');
const engineUsage = require('./engine-usage.js');
const { progressLabels, finishCommands } = require('./finish-command.js');
const { reportText } = require('./report.js');
const { mergeTicket, suiteAt, NewDirections, removeWorktree, pause } = require('./merge-ticket.js');
const { claimPort, portEnv } = require('./worktree-prep.js');
const directions = require('./directions.js');
const { WINDOWS, MAX_PLAY_FIXES, Blocked, slashes, git, ghAsync, lastLines, readText, readJson, places, ignoredFolder, withoutSecrets, mainFolder,
  idInUse, launch, answerer, outliveWarning, printAnswer, printUsage, loadSettings, run, needsMergeReview, findBash, spawnBash } = require('./common.js');

const VERSION = 1;
function files(main) {
  const runs = path.join(main, '.factory', 'runs');
  return { runs, requests: path.join(runs, 'requests'), board: path.join(runs, 'status', 'board.json'),
    lock: path.join(runs, 'scheduler.lock'), log: path.join(runs, 'scheduler.log') };
}

// ---------------------------------------------------------------------------------------------
// What blocks a ticket: the "Blocked by" part of its issue, and GitHub's own blocking links.
// ---------------------------------------------------------------------------------------------
function blockedBy(body) {
  if (!body) return [];
  const found = [];
  let section = false;
  let hasList = false;
  const extract = (text) => {
    for (const m of String(text).matchAll(/(?:#|\/issues\/)(\d+)\b/g)) found.push(Number(m[1]));
  };
  const heading = /^\s*(?:#{1,6}\s|---+\s*$|(?:\*\*|__)[A-Za-z][^:\n]*(?::)?(?:\*\*|__)\s*:?\s*$|[A-Za-z][\w /&-]*:\s*$)/;
  const listItem = /^\s*(?:[-*+]|\d+[.)])\s/;
  const refLine = /^\s*(?:(?:#\d+|\/issues\/\d+)[\s,;]*)+$/;
  for (const raw of String(body).split(/\r?\n/)) {
    const line = raw.trimEnd();
    const match = /^\s*(?:[-*+]\s+)?(?:#{1,6}\s+)?(?:\*\*|__)?\s*blocked\s+by\b\s*(?:\*\*|__)?\s*:?\s*(?:\*\*|__)?\s*(.*)$/i.exec(line);
    if (match) {
      extract(match[1]);
      section = true;
      hasList = Boolean(match[1]);
      continue;
    }
    if (section) {
      if (heading.test(line)) section = false;
      else if (listItem.test(line) || refLine.test(line)) { extract(line); hasList = true; }
      else if (hasList && line) section = false;
    }
  }
  return [...new Set(found)];
}

function parseWait(spec) {
  const parts = String(spec || '').split(':');
  if (parts.length < 2 || parts.length > 3) return null;
  if (!/^[1-9]\d*$/.test(parts[0]) || !/^[1-9]\d*$/.test(parts[1])) return null;
  const ticket = Number(parts[0]), after = Number(parts[1]);
  if (!Number.isSafeInteger(ticket) || !Number.isSafeInteger(after) || ticket === after) return null;
  const files = parts[2] ? parts[2].split(',').map((f) => f.trim()).filter(Boolean) : [];
  if (parts.length === 3 && !files.length) return null;
  return { ticket, after, files };
}

// ---------------------------------------------------------------------------------------------
// The caller's side: write a request, and see that a scheduler runs.
// ---------------------------------------------------------------------------------------------
// A command that is still to get its report owns its tickets. Older commands never get one.
const unfinished = (board, t) => !ENDED.includes(t.state) ||
  board.commands.some(c => c.id === t.command && !c.report && !c.historical);

// Which merged tickets have the ready label again. The list they were picked from can be from before their
// command finished and took the label off, so the label is read once more.
function readyAgain(main, tickets, board) {
  const again = [], unread = [];
  const merged = tickets.filter(n => board.tickets.some(t => t.ticket === n && t.state === 'merged' && t.final_label && !unfinished(board, t)));
  if (!merged.length) return { again, unread };
  let label;
  try { label = loadSettings(main).ready_label; } catch { return { again, unread: merged }; }
  const bin = process.env.FACTORY_GH_BIN || 'gh';
  for (const n of merged) {
    const args = ['issue', 'view', String(n), '--json', 'labels'], options = { cwd: main, timeout: 60000 };
    const r = bin.endsWith('.js') ? run(process.execPath, [bin, ...args], options) : run(bin, args, options);
    try {
      if (!r.ok) throw new Error(r.err);
      if (JSON.parse(r.out).labels.some(l => (l.name || l) === label)) again.push(n);
    } catch { unread.push(n); }
  }
  return { again, unread };
}

const attemptsAt = (main, ticket) => readJson(places(main, ticket).state)?.play?.attempts || 0;
// Whether a play-test fix got as far as a run of its own. Until then, the state is the merged run's.
const fixRan = (entry, state) => !!(state?.play && entry.started && state.started >= entry.started);
// Why a ticket can't get a play-test fix on that branch now, or null. still: for the same problem as its last.
function fixRefusal(main, board, ticket, still, branch) {
  const t = board.tickets.find((one) => one.ticket === ticket), at = places(main, ticket), n = `#${ticket}`;
  const no = (problem, how_to_clear = [], more = {}) => ({ ok: false, refused: 'ticket', problem, how_to_clear, ...more });
  const commit = t && (t.state === 'merged' ? t.commit : t.play?.commit);
  if (!commit) return no(`${n} hasn't been merged by the factory, so it can't get a play-test fix`);
  if (!['merged', 'blocked'].includes(t.state)) {
    return no(`${n} has a fix that isn't finished (${t.state.replace(/_/g, ' ')})`, ['Save what the user says as a direction (directions.js add), which that fix gets']);
  }
  if (branch === at.branch) return no(`${branch} is checked out, which is ${n}'s own branch`, [`Switch to the work branch, such as ${t.work_branch}`]);
  if (!git(main, 'merge-base', '--is-ancestor', commit, `refs/heads/${branch}`).ok) {
    return no(`${n} was merged into ${t.work_branch}, and ${branch} doesn't have that`, [`Switch to ${t.work_branch}, or merge it into ${branch}`]);
  }
  const state = readJson(at.state);
  if (still && attemptsAt(main, ticket) >= MAX_PLAY_FIXES) {
    const tried = state.tried || [];
    return no(`${attemptsAt(main, ticket)} attempts at this problem of ${n} didn't work. Tried: ${tried.join('; ')}`,
      ['Ask the user how to go on. With something new to try, start a fix without --still'], { refused: 'attempts', tried });
  }
  if (t.state === 'blocked' && fs.existsSync(at.worktree)) {
    return no(`the last fix of ${n} was blocked (${t.reason}), and its worktree is still there`, state?.status === 'done' && (!t.play || fixRan(t, state))
      ? [`Only its merge failed. Save what the user says as a direction (directions.js add), and queue ${ticket} again`]
      : [`See what it holds: git -C "${slashes(at.worktree)}" status, and git log ${branch}..${at.branch}`,
        `Remove it, and ask again: git worktree remove "${slashes(at.worktree)}"   (its commits are kept)`]);
  }
  return null;
}

function ask(kind, { tickets, parents, waits, options, ready, explicit, currentBranch, still, words }) {
  const refuse = (problem) => ({ ok: false, refused: 'setup', problem, how_to_clear: [] });
  const { main, problem } = mainFolder(`${kind} tickets`);
  if (problem) return refuse(problem);
  // One scheduler for a repository, so always the same folder.
  const folders = ['--absolute-git-dir', '--git-common-dir'].map((f) => path.resolve(main, git(main, 'rev-parse', f).out));
  if (folders[0] !== folders[1]) return refuse(`this is a git worktree; ${kind} tickets from the main folder`);
  const request = { version: VERSION, kind, options };
  if (kind === 'queue') {
    request.tickets = tickets;
    request.expanded_parents = parents;
    request.waits = waits;
    request.ready_only = ready;
    request.explicit = explicit;
    request.work_branch = git(main, 'symbolic-ref', '--short', '-q', 'HEAD').out;
    if (!request.work_branch) return refuse('the main folder is not on a branch; switch to the work branch first');
  }
  if (kind === 'resume' && (currentBranch || Object.keys(options).length)) {
    request.work_branch = git(main, 'symbolic-ref', '--short', '-q', 'HEAD').out;
    if (!request.work_branch) return refuse('the main folder is not on a branch; switch to the work branch first');
  }
  const at = files(main);
  if (kind === 'fix') {
    const [ticket] = tickets;
    Object.assign(request, { tickets, still, work_branch: git(main, 'symbolic-ref', '--short', '-q', 'HEAD').out });
    if (!request.work_branch) return refuse('the main folder is not on a branch; switch to the work branch first');
    let refusal;
    try { refusal = fixRefusal(main, loadBoard(at.board), ticket, still, request.work_branch); } catch (e) { return refuse(e.message); }
    if (refusal) return refusal;
    const there = places(main, ticket);
    if (words === null) {
      const merged = directions.merged(there, readJson(there.state));
      if (directions.readDirections(there).every((d) => merged.includes(d.id))) return refuse(`there is no saved direction for #${ticket} that isn't in the merged work`);
    } else {
      const added = directions.add(ticket, words);
      if (!added.ok) return added;
    }
  }
  let unread = [];
  if (kind === 'queue' && ready.length) {
    let board;
    try { board = loadBoard(at.board); } catch { board = newBoard(); } // the scheduler says what is wrong with it
    const found = readyAgain(main, ready, board);
    request.ready_again = found.again;
    unread = found.unread;
  }
  process.chdir(main);
  ignoredFolder(at.runs);
  fs.mkdirSync(at.requests, { recursive: true });
  // In the order they were written.
  const id = `${new Date().toISOString().replace(/\D/g, '')}-${crypto.randomBytes(4).toString('hex')}`;
  locks.writeWhole(path.join(at.requests, `${id}.json`), JSON.stringify(request) + '\n');
  // A live scheduler looks for requests once more after it gives up its lock, so it can't miss this one.
  const answer = locks.holder(at.lock) === 'owner' ? { ok: true, pid: (readJson(at.lock) || {}).pid, warning: null }
    : launch(__filename, ['_run'], { folder: at.runs, what: 'scheduler', log: at.log });
  if (!answer.ok) return { ...answer, problem: `${answer.problem} (The request is kept for when a scheduler runs.)` };
  const warning = [answer.warning, unread.length &&
    `could not read whether ${unread.map(n => '#' + n).join(', ')} should run again, so not queued; use --explicit to run it anyway`].filter(Boolean).join(' ') || null;
  return { ok: true, request: id, scheduler: answer.pid, board: slashes(at.board), warning,
    ...(kind === 'fix' ? { attempt: still ? attemptsAt(main, tickets[0]) + 1 : 1 } : {}) };
}

// ---------------------------------------------------------------------------------------------
// The scheduler.
// ---------------------------------------------------------------------------------------------
// scheduler: { pid, warning } while one runs. commands: { id, requested, tickets, already_on_board }.
const newBoard = () => ({ version: VERSION, updated: null, scheduler: null, commands: [], tickets: [] });
const ENDED = ['merged', 'blocked', 'skipped', 'out_of_usage'];
const ROLES = ['implementer', 'fixer', 'reviewer', 'tester', 'runner'];
const engineName = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;
const object = value => value && typeof value === 'object' && !Array.isArray(value);
function validOptions(options) {
  return object(options) && Object.keys(options).every(key => {
    const value = options[key];
    if (key === 'mode') return ['auto', 'light', 'full'].includes(value);
    if (key === 'roles') return object(value) && Object.entries(value).every(([role, engine]) =>
      ROLES.includes(role) && typeof engine === 'string' && engineName.test(engine));
    if (key === 'fallback_engine') return typeof value === 'string' && engineName.test(value);
    if (key === 'watch' || key === 'shutdown') return typeof value === 'boolean';
    if (key === 'usage_since') return Number.isSafeInteger(value) && value > 0;
    return false;
  });
}

function loadBoard(file) {
  if (!fs.existsSync(file)) return newBoard();
  const board = readJson(file);
  if (!board || !Array.isArray(board.tickets) || !Array.isArray(board.commands)) throw new Error(`${slashes(file)} can't be read; move it away to start a new one`);
  if (board.version !== VERSION) throw new Error(`${slashes(file)} has format version ${board.version}, and this scheduler knows only ${VERSION}`);
  // Before command completion existed, finished commands had no report or parent list.
  // Don't replay their external actions on upgrade. Keep active commands eligible.
  for (const c of board.commands) {
    if (c.expanded_parents || c.report || c.docs) continue;
    const active = board.tickets.some(t => t.command === c.id && !['merged', 'blocked', 'skipped'].includes(t.state));
    if (active) c.expanded_parents = [];
    else c.historical = true;
  }
  return board;
}

class Scheduler {
  constructor(main, lock, log, warning) {
    Object.assign(this, { main, lock, log, at: files(main), written: null });
    this.board = loadBoard(this.at.board);
    this.board.scheduler = { pid: process.pid, warning };
    this.completing = new Map();
    this.progressUpdates = new Map();
    this.held = new Set(); // tickets whose merge waits for the user, tried since the last request
    this.outOfUsage = null; // the ticket that ran out of usage since then
    this.tasks = new Map(); // ticket -> promise of its trip from start to merge or end
    this.mergeTail = Promise.resolve(); // merges, including Docs, one at a time
    this.issueBlockers = new Map(); // ticket -> the numbers its issue says block it
    this.issueErrors = new Map(); // ticket -> { at, why } when its issue could not be read
    this.blockerStates = new Map(); // a blocker not on the board -> { state: OPEN|CLOSED|UNKNOWN, at, why }
    this.requestVersion = 0;
    this.justFinished = false;
    this.maxParallelTickets = this.readMaxParallel();
    for (const t of this.board.tickets) {
      if (!Array.isArray(t.waits_on)) t.waits_on = [];
      if (!Array.isArray(t.blocked_by)) t.blocked_by = [];
      if (t.state === 'merging' && t.waits_for) t.merge_pending = true;
    }
  }

  readMaxParallel() {
    let value;
    try { value = loadSettings(this.main).max_parallel_tickets; } catch { value = 2; }
    return Number.isSafeInteger(value) && value >= 1 ? value : 2;
  }

  activeEntries() {
    return this.board.tickets.filter((t) => t.state === 'running' || (t.state === 'merging' && !t.merge_pending));
  }

  watches(entry) {
    const c = this.board.commands.find(c => c.id === entry.command);
    if (typeof c?.options?.watch === 'boolean') return c.options.watch;
    try { return loadSettings(this.main).watch === true; } catch { return false; }
  }

  isWaiting(entry) {
    return entry.state === 'waiting' || (entry.merge_pending && !this.held.has(entry.ticket));
  }

  branchTip(branch) {
    branch ||= git(this.main, 'symbolic-ref', '--short', '-q', 'HEAD').out;
    return branch ? git(this.main, 'rev-parse', '--verify', '--quiet', `refs/heads/${branch}^{commit}`).out : '';
  }

  // What a waiting ticket waits for, or null when it can start now: { tickets, files, why }.
  waitInfo(entry, base) {
    if (!this.issueBlockers.has(entry.ticket)) {
      const error = this.issueErrors.get(entry.ticket);
      return { tickets: [], files: [], why: error ? `could not read what blocks it: ${error.why}` : 'checking what blocks it' };
    }
    const targets = new Map(); // ticket -> { blocker, files }
    const add = (n, blocker, files = []) => {
      if (!Number.isSafeInteger(n) || n <= 0 || n === entry.ticket) return;
      const item = targets.get(n) || { blocker: false, files: [] };
      if (blocker) item.blocker = true;
      for (const f of files) if (!item.files.includes(f)) item.files.push(f);
      targets.set(n, item);
    };
    // What blocked a merged ticket is over, also for its play-test fix.
    if (!entry.play) for (const n of this.issueBlockers.get(entry.ticket)) add(n, true);
    for (const w of entry.waits_on || []) add(w.ticket, false, w.files || []);
    const unmet = [], tickets = [];
    for (const [n, item] of targets) {
      const other = this.board.tickets.find((t) => t.ticket === n);
      let state;
      // A ticket stays merged during a play-test fix. Only one that changes the same files waits for that.
      const fixing = other?.play && other.state !== 'merged' &&
        ((item.blocker && !item.files.length) || ENDED.includes(other.state));
      if (fixing) state = 'merged';
      else if (other) state = other.state;
      else {
        const known = this.blockerStates.get(n);
        if (!known) return { tickets: [], files: [], why: `checking what blocks it (#${n})` };
        state = known.state;
      }
      if (state === 'merged' || state === 'CLOSED') {
        base ??= this.branchTip(entry.work_branch);
        // A closed issue alone is not evidence of integration. The local ticket branch
        // can supply the commit when the issue was finished outside this board.
        const commit = fixing ? other.play.commit : other ? other.commit : this.branchTip(places(this.main, n).branch);
        if (base && /^[0-9a-f]{40,64}$/.test(commit || '') &&
            git(this.main, 'merge-base', '--is-ancestor', commit, base).ok) continue;
        tickets.push(n);
        unmet.push(`waiting for #${n}: its merge could not be verified on ${entry.work_branch || 'the work branch'}`);
        continue;
      }
      tickets.push(n);
      const files = item.files;
      const same = files.length ? ` because both change the same part of ${files.join(', ')}` : '';
      if (item.blocker && !files.length) {
        if (state === 'blocked') unmet.push(`blocked by #${n}, which is blocked`);
        else if (state === 'skipped') unmet.push(`blocked by #${n}, which was skipped`);
        else if (state === 'out_of_usage') unmet.push(`blocked by #${n}, which is out of usage`);
        else if (state === 'OPEN') unmet.push(`blocked by #${n}, which is open and not queued`);
        else if (state === 'UNKNOWN') unmet.push(`blocked by #${n}, whose state could not be read`);
        else unmet.push(`blocked by #${n}, which is not merged yet`);
      } else {
        if (state === 'blocked') unmet.push(`waiting for #${n}, which is blocked${same}`);
        else if (state === 'skipped') unmet.push(`waiting for #${n}, which was skipped${same}`);
        else if (state === 'out_of_usage') unmet.push(`waiting for #${n}, which is out of usage${same}`);
        else if (state === 'OPEN') unmet.push(`waiting for #${n}, which is open and not queued${same}`);
        else if (state === 'UNKNOWN') unmet.push(`waiting for #${n}, whose state could not be read${same}`);
        else unmet.push(`waiting for #${n} to be merged${same}`);
      }
    }
    if (unmet.length) return { tickets, files: [], why: unmet.join('; ') };
    if (this.outOfUsage) return { tickets: [this.outOfUsage], files: [], why: 'an engine is out of usage; resume once it has usage again' };
    const watched = this.watches(entry) && this.activeEntries().find(t => t.watching ?? this.watches(t));
    if (watched) return { tickets: [watched.ticket], files: [], why: 'waiting for the live view of #' + watched.ticket };
    const active = this.activeEntries().map((t) => t.ticket);
    const max = this.maxParallelTickets;
    if (active.length >= max) {
      return { tickets: active, files: [],
        why: max === 1 ? 'one ticket runs at a time' : `waiting for a free slot (${active.length} of ${max} run at once)` };
    }
    return null;
  }

  save() {
    for (const t of this.board.tickets) {
      if (this.isWaiting(t)) t.waits_for = this.waitInfo(t);
    }
    const text = JSON.stringify(this.board);
    if (text === this.written) return;
    fs.mkdirSync(path.dirname(this.at.board), { recursive: true });
    locks.writeWhole(this.at.board, withoutSecrets(JSON.stringify({ ...this.board, updated: new Date().toISOString() }, null, 2)) + '\n');
    this.written = text;
  }

  // Carries out the requests there are, in order. False if there were none.
  takeRequests() {
    const names = requestsIn(this.at.requests);
    for (const name of names) {
      const file = path.join(this.at.requests, name), request = readJson(file);
      if (!request) { // perhaps it is still being written
        let age;
        try { age = Date.now() - fs.statSync(file).mtimeMs; } catch { continue; }
        if (age > 5000) this.setAside(file, 'it is not JSON');
        continue;
      }
      // Leave a retry queued until the old run has finished updating the same issues.
      if (Array.isArray(request.tickets) && [...this.completing.keys()].some(c =>
        c.tickets.some(n => request.tickets.includes(n)))) continue;
      const wrong = this.carryOut(name.replace(/\.json$/, ''), request);
      if (wrong) this.setAside(file, wrong); else locks.remove(file);
    }
    return names.length > 0;
  }
  setAside(file, why) {
    this.log(`request ${path.basename(file)} is set aside as .bad: ${why}`);
    locks.patiently(() => fs.renameSync(file, `${file}.bad`));
  }
  // Returns what is wrong with the request, if anything.
  carryOut(id, request) {
    if (request.version !== VERSION) return `its version is ${request.version}, not ${VERSION}`;
    const { options = {} } = request;
    if (!validOptions(options)) return 'invalid command options';
    if (request.kind === 'resume') {
      this.log('resume');
      engineUsage.clearOut(this.main);
      const pending = this.board.tickets.filter(t => !['merged', 'blocked', 'skipped'].includes(t.state) &&
        (!request.work_branch || !t.work_branch || t.work_branch === request.work_branch));
      this.addOptions(pending, options);
      for (const t of pending.filter(t => t.state === 'out_of_usage')) this.retryUsage(t);
    }
    else if (request.kind === 'queue') {
      const { tickets, waits = [] } = request;
      if (!Array.isArray(tickets) || !tickets.length || !tickets.every((n) => Number.isSafeInteger(n) && n > 0)) return 'its tickets are not a list of numbers';
      if (request.work_branch != null && typeof request.work_branch !== 'string') return 'invalid work branch';
      const parents = request.expanded_parents || [];
      const ready = request.ready_only || [];
      const explicit = request.explicit || [];
      const again = request.ready_again || [];
      if (!Array.isArray(ready) || !ready.every(n => tickets.includes(n))) return 'invalid ready-only tickets';
      if (!Array.isArray(again) || !again.every(n => ready.includes(n))) return 'invalid tickets that are ready again';
      if (!Array.isArray(explicit) || !explicit.every(n => tickets.includes(n))) return 'invalid explicit tickets';
      if (!Array.isArray(parents) || !parents.every(n => Number.isSafeInteger(n) && n > 0)) return 'invalid expanded parents';
      const waitsOk = Array.isArray(waits) && waits.every((w) => w && Number.isSafeInteger(w.ticket) && w.ticket > 0 &&
        Number.isSafeInteger(w.after) && w.after > 0 && w.ticket !== w.after && (w.files === undefined ||
        (Array.isArray(w.files) && w.files.every((f) => typeof f === 'string' && f.trim()))));
      if (!waitsOk) return 'invalid waits';
      // Preflight can race a previous command. A ready-list selection belongs to that command
      // until it has its report, even if the ticket itself has stopped.
      const selected = tickets.filter(n => !ready.includes(n) ||
        !this.board.tickets.some(t => t.ticket === n && unfinished(this.board, t)));
      const rerun = this.board.tickets.filter(t => (explicit.includes(t.ticket) || again.includes(t.ticket)) && t.state === 'merged' &&
        t.work_branch === request.work_branch && !t.worktree &&
        this.board.commands.some(c => c.id === t.command && c.report)).map(t => t.ticket);
      const selectedWaits = waits.filter(w => selected.includes(w.ticket) || !ready.includes(w.ticket));
      for (const w of selectedWaits) {
        const target = this.board.tickets.find(t => t.ticket === w.ticket);
        const queueable = tickets.includes(w.ticket) && (!target || rerun.includes(w.ticket) || ['blocked', 'out_of_usage'].includes(target.state));
        if (target?.state !== 'waiting' && !target?.merge_pending && !queueable) {
          return `cannot add a wait to #${w.ticket}: it is not queued or awaiting a merge retry`;
        }
      }
      // An outage of an earlier run may be over. One that a runner has just met still counts.
      if (!this.activeEntries().length) engineUsage.clearOut(this.main);
      this.queue(id, [...new Set(selected)], request.work_branch || null, {
        parents, options, rerun, waits: selectedWaits.map(w => ({ ...w, files: [...(w.files || [])] })),
        skipped: tickets.filter(n => !selected.includes(n))
      });
    } else if (request.kind === 'fix') {
      const { tickets, still, work_branch: branch } = request;
      if (!Array.isArray(tickets) || tickets.length !== 1 || !Number.isSafeInteger(tickets[0]) || tickets[0] < 1) return 'it does not name one ticket';
      if (!branch || typeof branch !== 'string') return 'invalid work branch';
      const [n] = tickets, { board } = this;
      if (!board.commands.some(c => c.id === id)) { // else carried out just before a scheduler was ended
        const refusal = fixRefusal(this.main, board, n, still, branch);
        if (refusal) return refusal.problem;
        if (!this.activeEntries().length) engineUsage.clearOut(this.main);
        const old = board.tickets.find(t => t.ticket === n);
        this.queue(id, [n], branch, { parents: [], options, waits: [], skipped: [], rerun: [n],
          play: { commit: old.state === 'merged' ? old.commit : old.play.commit, attempts: still ? attemptsAt(this.main, n) : 0 } });
      }
    } else return `its kind is ${request.kind}`;
    this.held.clear();
    this.outOfUsage = null;
    this.maxParallelTickets = this.readMaxParallel();
    this.issueBlockers.clear();
    this.issueErrors.clear();
    this.blockerStates.clear();
    this.requestVersion++;
    this.save();
    return null;
  }
  // Options given when asking again for these tickets go to the commands they belong to.
  addOptions(tickets, options) {
    for (const c of this.board.commands.filter(c => tickets.some(t => t.command === c.id))) {
      const previous = c.options || {};
      c.options = { ...previous, ...options, roles: { ...previous.roles, ...options.roles } };
      if (options.shutdown) { delete c.shutdown_guard; delete c.shutdown_error; }
    }
  }
  // play: for a play-test fix, { commit, attempts }: the ticket's merged commit, and the attempts at this problem so far
  queue(id, tickets, workBranch, { parents, waits, options, skipped, rerun, play }) {
    const { board } = this;
    if (board.commands.some((c) => c.id === id)) return; // carried out just before a scheduler was ended
    const there = (n) => !rerun.includes(n) && board.tickets.some((t) => t.ticket === n && !['blocked', 'out_of_usage'].includes(t.state));
    const fresh = tickets.filter((n) => !there(n)), now = new Date().toISOString();
    const before = board.tickets.filter((t) => fresh.includes(t.ticket));
    // Retrying an unfinished ticket continues its original command. Only one command should
    // run Docs and comment on this result, even when the retry came from queue instead of resume.
    const resumed = before.filter(t => t.state === 'out_of_usage');
    const owned = fresh.filter(n => !resumed.some(t => t.ticket === n));
    this.addOptions(resumed, options);
    board.commands.push({ id, requested: now, tickets: owned, expanded_parents: parents, options,
      already_on_board: [...skipped, ...tickets.filter(n => !owned.includes(n))] });
    // A command that is still to be reported needs what its ticket was.
    for (const t of before.filter(t => t.state === 'blocked' || (play && t.state === 'merged'))) {
      const previous = board.commands.find(c => c.id === t.command);
      if (previous && !previous.report) {
        (previous.archived ||= {})[t.ticket] = { t, state: readJson(places(this.main, t.ticket).state) };
      }
    }
    const waitsOf = (n) => waits.filter((w) => w.ticket === n).map((w) => ({ ticket: w.after, files: [...w.files] }));
    const addWaits = (entry) => {
      const merged = [...(entry.waits_on || [])];
      for (const w of waitsOf(entry.ticket)) {
        const at = merged.findIndex((x) => x.ticket === w.ticket);
        if (at < 0) merged.push(w);
        else merged[at] = { ticket: w.ticket, files: [...new Set([...(merged[at].files || []), ...w.files])] };
      }
      entry.waits_on = merged;
    };
    // A ticket already waiting can be told to wait for another as well.
    for (const n of new Set(waits.map((w) => w.ticket))) {
      const waiting = board.tickets.find((t) => t.ticket === n && (t.state === 'waiting' || t.merge_pending) && !fresh.includes(n));
      if (waiting) addWaits(waiting);
    }
    board.tickets = board.tickets.filter((t) => !fresh.includes(t.ticket));
    for (const ticket of fresh) {
      const at = places(this.main, ticket);
      const previous = resumed.find(t => t.ticket === ticket);
      const old = before.find(t => t.ticket === ticket);
      if (previous) {
        this.retryUsage(previous);
        addWaits(previous);
        board.tickets.push(previous);
        continue;
      }
      // A play-test fix that was blocked and is queued again is still one.
      // It gets its attempts again, unless it never ran.
      const ran = !!old?.play && fixRan(old, readJson(at.state));
      const fixing = play || (old?.state === 'blocked' && old.play && { ...old.play, attempts: ran ? 0 : old.play.attempts });
      board.tickets.push({ ticket, title: '', command: id, state: 'waiting', step: null,
        ...(fixing ? { play: fixing } : rerun.includes(ticket) ? { rerun: true } : {}),
        waits_for: null, // { tickets, files, why }: what it waits for, and files of the user's that are in the way
        waits_on: [...(!play && old?.waits_on || []), ...waitsOf(ticket)], blocked_by: [],
        reason: null, problems: [], how_to_clear: [], // of a ticket that ended without being merged
        work_branch: workBranch, branch: at.branch, commit: null, worktree: null, removing: !!(fixing && !ran && old.removing), report: null,
        queued: now, started: null, finished: null });
      this.issueBlockers.delete(ticket);
      if (old && !play && (!old.play || ran)) this.mergeAgain(board.tickets.at(-1), old.state === 'blocked');
    }
    this.log(`queued ${tickets.map((n) => `#${n}`).join(', ')} as ${id}${fresh.length < tickets.length ? `; already on the board: ${tickets.filter(there).filter((n) => !fresh.includes(n)).map((n) => `#${n}`).join(', ')}` : ''}`);
  }

  retryUsage(entry) {
    this.mergeAgain(entry);
    if (entry.state === 'out_of_usage') {
      Object.assign(entry, { state: 'waiting', finished: null, reason: null, problems: [], how_to_clear: [], resume_runner: true });
      delete entry.watching;
      if (!fs.existsSync(path.join(places(this.main, entry.ticket).worktree, '.git'))) {
        // The user removed what it had, so it starts from the beginning.
        delete entry.resume_runner;
        Object.assign(entry, { step: null, started: null, commit: null, worktree: null, report: null });
      }
    }
  }

  // A ticket that was finished, and only couldn't be merged, goes back to its merge. fresh: it was
  // blocked, and asking for it again gives its merge fixes two new tries.
  mergeAgain(entry, fresh = false) {
    const at = places(this.main, entry.ticket), s = readJson(at.state);
    if (!s || s.status !== 'done' || !fs.existsSync(path.join(at.worktree, '.git'))) return;
    if (fresh) entry.fresh_tries = true;
    Object.assign(entry, { state: 'merging', merge_pending: true, step: 'merge', title: s.title, waits_for: null, reason: null, problems: [], how_to_clear: [],
      work_branch: s.work_branch, commit: s.commit, worktree: s.worktree, report: slashes(at.report), started: s.started, finished: null });
    this.log(`#${entry.ticket} is finished already, so it goes back to its merge`);
  }

  // Until nothing can go on.
  async run() {
    for (let idle = 0; ;) {
      await finishCommands(this);
      this.takeRequests();
      const arming = this.armShutdown();
      const seen = this.requestVersion;
      await this.refreshBlockers();
      this.adoptTasks();
      this.launchWaiting();
      this.save();
      const pending = [...this.tasks.values(), ...this.completing.values(), ...this.progressUpdates.values(),
        ...(arming ? [arming] : [])];
      if (this.tasks.size || pending.length) {
        idle = 0;
        await Promise.race([...pending, pause(250)]);
        if (this.justFinished) {
          this.justFinished = false;
          await this.cleanUp();
          this.save();
        }
        continue;
      }
      const clean = await this.cleanUp();
      if (this.tasks.size || this.requestVersion !== seen) continue;
      if (this.launchWaiting()) { this.save(); continue; }
      if (requestsIn(this.at.requests).length) await pause(300);
      else if (!clean && ++idle < 4) await pause(1000);
      else break;
    }
    this.board.scheduler = null;
    this.save();
    this.finishShutdown();
  }

  shutdownGuard(command, ...args) {
    const result = run(process.execPath, [path.join(__dirname, 'shutdown-guard.js'), command,
      '--runs', this.at.runs, ...args], { cwd: this.main, timeout: 15000 });
    if (!result.ok) this.log('shutdown guard: ' + (result.out || result.err));
    try { return result.ok ? JSON.parse(result.out) : null; } catch { return null; }
  }

  // Starting a guard can take PowerShell 60s, and the guard 10s more, so the tickets go on meanwhile.
  armGuard(idle) {
    return new Promise((resolve) => {
      execFile(process.execPath, [path.join(__dirname, 'shutdown-guard.js'), 'arm', '--runs', this.at.runs, '--idle', idle + 'm'],
        { cwd: this.main, timeout: 90000, windowsHide: true }, (error, out, err) => {
          let answer = null;
          try { answer = JSON.parse(out); } catch { /* below */ }
          if (!error && answer?.ok) return resolve({ pid: answer.pid });
          const problem = answer?.problem || lastLines(err, 2) || (error?.killed ? 'it did not start in time' : error?.message) || 'no usable answer';
          this.log('shutdown guard: ' + problem);
          resolve({ problem });
        });
    });
  }

  // Starts a guard for the commands that ask for one. The promise while that goes on, else null.
  armShutdown() {
    if (this.arming) return this.arming;
    const pending = this.board.commands.filter(c => c.options?.shutdown && !c.shutdown_guard && !c.report && !c.historical && c.tickets.length);
    if (!pending.length) return null;
    this.arming = this.arm(pending).finally(() => { this.arming = null; });
    return this.arming;
  }

  async arm(pending) {
    let settings;
    try { settings = loadSettings(this.main); } catch (e) {
      this.log('shutdown guard: using the default idle time: ' + e.message);
      settings = readJson(path.join(__dirname, '..', 'defaults.json')) || {};
    }
    const idle = Math.max(Number(settings.shutdown_idle_minutes) || 90,
      ...Object.values(settings.timeout_minutes || {}).map(value => (Number(value) || 0) + 30));
    let guard;
    for (let tries = 0; tries < 2 && !guard?.pid; tries++) {
      guard = await this.armGuard(idle);
      if (guard.pid) break;
      // It may have started after all, just too late to be seen.
      const now = this.shutdownGuard('status');
      if (now?.running && now.status === 'armed') guard = { pid: now.pid };
    }
    if (!guard.pid) this.shutdownGuard('cancel'); // so that one that still starts ends at once
    for (const c of pending) {
      c.shutdown_guard = guard.pid || 'failed';
      if (!guard.pid) c.shutdown_error = 'The computer will not shut down: the shutdown guard could not be started (' + guard.problem + ')';
    }
    // All pending shutdown commands use the same guard, including after a later queue request.
    if (guard?.pid) for (const c of this.board.commands) {
      if (c.options?.shutdown && !c.report && Number.isInteger(c.shutdown_guard)) c.shutdown_guard = guard.pid;
    }
    this.save();
  }

  finishShutdown() {
    if (requestsIn(this.at.requests).length || this.activeEntries().length) return;
    const requested = this.board.commands.filter(c => c.options?.shutdown && c.report && Number.isInteger(c.shutdown_guard));
    if (!requested.length) return;
    const guard = this.shutdownGuard('status');
    if (guard?.running && guard.status === 'armed' && requested.some(c => c.shutdown_guard === guard.pid)) {
      this.shutdownGuard('now', '--armed-pid', String(guard.pid), '--reason', 'the factory command finished');
    }
  }

  startTask(entry, base = null) {
    if (this.tasks.has(entry.ticket)) return;
    if (entry.merge_pending) {
      delete entry.merge_pending;
      entry.watching = this.watches(entry);
      entry.waits_for = null;
      this.save();
    }
    const ticket = entry.ticket;
    let promise;
    promise = this.take(entry, base).catch((e) => { this.log(`#${ticket}: ${e.stack || e.message}`); }).finally(() => {
      if (this.tasks.get(ticket) === promise) this.tasks.delete(ticket);
      this.justFinished = true;
    });
    this.tasks.set(ticket, promise);
  }

  // Picks up runners that were already running, or finished and waiting to merge.
  adoptTasks() {
    for (const entry of this.board.tickets) {
      if (!['running', 'merging'].includes(entry.state)) continue;
      if (entry.merge_pending || this.tasks.has(entry.ticket)) continue;
      this.startTask(entry, null);
    }
  }

  // Starts waiting tickets whose blockers are merged, up to max_parallel_tickets. They all get the same
  // starting commit of a work branch, taken before any of them can merge, so they don't see each other.
  launchWaiting() {
    const tips = new Map();
    const currentBranch = () => git(this.main, 'symbolic-ref', '--short', '-q', 'HEAD').out;
    const tipOf = (branch) => {
      if (!tips.has(branch)) tips.set(branch, this.branchTip(branch));
      return tips.get(branch);
    };
    let started = 0;
    const queued = this.board.tickets.filter(t => this.isWaiting(t));
    const ordered = [...queued.filter(t => t.merge_pending), ...queued.filter(t => !t.merge_pending)];
    for (const entry of ordered) {
      if (this.tasks.has(entry.ticket)) continue;
      if (this.activeEntries().length >= this.maxParallelTickets) break;
      const branch = entry.work_branch || currentBranch();
      const base = tipOf(branch);
      if (this.waitInfo(entry, base) !== null) continue;
      if (branch) entry.work_branch = branch;
      this.startTask(entry, base || null);
      started++;
    }
    return started;
  }

  // Reads which tickets block each waiting ticket, and the state of blockers that aren't queued.
  async refreshBlockers() {
    const waiting = () => this.board.tickets.filter(t => this.isWaiting(t));
    const version = this.requestVersion;
    const missing = waiting().filter((t) => {
      if (this.issueBlockers.has(t.ticket)) return false;
      const error = this.issueErrors.get(t.ticket);
      return !error || Date.now() - error.at >= 3000;
    });
    if (missing.length) {
      await Promise.all(missing.map(async (entry) => {
        const result = await this.loadBlockers(entry.ticket);
        if (version !== this.requestVersion) return;
        if (result.ok) {
          this.issueBlockers.set(entry.ticket, result.blockers);
          entry.blocked_by = result.blockers;
          this.issueErrors.delete(entry.ticket);
        } else {
          const previous = this.issueErrors.get(entry.ticket);
          if (!previous || previous.why !== result.why) this.log(`#${entry.ticket}: its issue could not be read for what blocks it: ${result.why}`);
          this.issueErrors.set(entry.ticket, { at: Date.now(), why: result.why });
        }
      }));
      this.save();
    }
    if (version !== this.requestVersion) return;
    const targets = new Set();
    for (const entry of waiting()) {
      for (const n of this.issueBlockers.get(entry.ticket) || []) targets.add(n);
      for (const w of entry.waits_on || []) targets.add(w.ticket);
    }
    const checks = [];
    for (const n of targets) {
      if (this.board.tickets.some((t) => t.ticket === n)) continue;
      const known = this.blockerStates.get(n);
      if (known && (known.state === 'CLOSED' || Date.now() - known.at < 3000)) continue;
      checks.push((async () => {
        const result = await this.loadBlockerState(n);
        if (version !== this.requestVersion) return;
        const previous = this.blockerStates.get(n);
        if (result.state === 'UNKNOWN' && (!previous || previous.why !== result.why)) {
          this.log(`#${n}, which blocks another ticket, could not be read: ${result.why}`);
        }
        this.blockerStates.set(n, { state: result.state, at: Date.now(), why: result.why });
      })());
    }
    if (checks.length) { await Promise.all(checks); this.save(); }
  }

  async loadBlockers(ticket) {
    let data;
    try {
      data = JSON.parse(await ghAsync(this.main, 'issue', 'view', String(ticket), '--json', 'number,body,state'));
      if (!data || (data.body != null && typeof data.body !== 'string')) throw new Error('invalid issue body');
    } catch (e) {
      return { ok: false, why: e.message };
    }
    let native = [];
    try {
      const out = await ghAsync(this.main, 'api', `repos/{owner}/{repo}/issues/${ticket}/dependencies/blocked_by`, '--paginate', '--jq', '.[].number');
      native = out.split(/\s+/).filter(Boolean).map(Number).filter((n) => Number.isSafeInteger(n) && n > 0);
    } catch (e) {
      return { ok: false, why: `GitHub blocking links: ${e.message}` };
    }
    const blockers = [...new Set([...blockedBy(data.body), ...native])].filter((n) => n !== ticket);
    return { ok: true, blockers };
  }

  async loadBlockerState(n) {
    try {
      const data = JSON.parse(await ghAsync(this.main, 'issue', 'view', String(n), '--json', 'number,state'));
      const state = String(data.state || '').toUpperCase();
      if (!['OPEN', 'CLOSED'].includes(state)) throw new Error('invalid issue state');
      return { state };
    } catch (e) {
      return { state: 'UNKNOWN', why: e.message };
    }
  }

  // Runs one ticket's work, then merges it one at a time, until it is merged, has ended otherwise,
  // or waits for the user.
  async take(entry, base = null) {
    try {
      if (entry.state !== 'merging') await this.runTicket(entry, base);
      if (entry.state === 'merging') await this.merge(entry);
    } catch (e) {
      if (e.inTheWay) {
        this.held.add(entry.ticket);
        Object.assign(entry, { merge_pending: true, step: null, waits_for: { tickets: [], ...e.inTheWay } });
        this.log(`#${entry.ticket} can't be merged now: ${e.message}${e.inTheWay.files.length ? `: ${e.inTheWay.files.join(', ')}` : ''}`);
        return this.save();
      }
      if (!(e instanceof Blocked) && !e.outOfUsage) this.log(e.stack);
      this.end(entry, e.outOfUsage ? 'out_of_usage' : 'blocked', { reason: e.message, problems: e.problems || [], how_to_clear: e.howToClear || [] });
    }
  }
  end(entry, state, changes) {
    if (state === 'out_of_usage') this.outOfUsage = entry.ticket;
    if (state !== 'out_of_usage') delete entry.fresh_tries;
    Object.assign(entry, { step: null, waits_for: null, finished: new Date().toISOString() }, changes, { state });
    this.log(`#${entry.ticket} ${state.replace(/_/g, ' ')}${entry.reason ? `: ${entry.reason}` : ''}`);
    this.save();
  }

  async runTicket(entry, base = null) {
    const at = places(this.main, entry.ticket);
    const state = () => { const s = readJson(at.state); return s && entry.started && s.started >= entry.started ? s : null; }; // not an earlier run's
    // A scheduler that was ended may have left its runner at work, or finished.
    const saved = state();
    const resume = entry.resume_runner && saved?.status === 'out_of_usage';
    if ((!saved || resume) && !(entry.started && locks.holder(at.lock))) {
      Object.assign(entry, { state: 'running', step: 'start', waits_for: null,
        watching: this.watches(entry), started: resume ? entry.started : new Date().toISOString() });
      this.save();
      if (entry.play && !resume) await this.removeMerged(entry, at);
      this.log(`starting a runner for #${entry.ticket}`);
      await this.runner('start', entry.ticket, ...(entry.work_branch ? ['--branch', entry.work_branch] : []),
        ...(base ? ['--base', base] : []), ...(entry.command ? ['--command', entry.command] : []),
        ...(resume ? ['--resume-run'] : []), ...(entry.rerun ? ['--rerun'] : []),
        ...(entry.play && !resume ? ['--play-fix', entry.play.attempts] : []), ...(entry.watching ? ['--watch'] : []));
    }
    delete entry.resume_runner;
    await this.untilFree(at, () => {
      const s = state();
      if (s) Object.assign(entry, { title: s.title, step: s.step, work_branch: s.work_branch, commit: s.commit, worktree: s.worktree });
      if (s && s.status === 'running') progressLabels(this, entry);
      this.save();
    });
    const s = state();
    if (!s || s.status === 'running') throw new Blocked(`its runner ended before it was finished; see ${slashes(at.log)}`);
    entry.report = slashes(at.report);
    if (s.status !== 'done') return this.endUnfinished(entry, at, s);
    Object.assign(entry, { state: 'merging', step: 'merge' });
    this.save();
  }

  // A play-test fix can come before the worktree of the merged run could be removed.
  async removeMerged(entry, at) {
    const mergedOne = fs.existsSync(path.join(at.worktree, '.git')) && git(at.worktree, 'rev-parse', 'HEAD').out === entry.play.commit;
    if (!entry.removing && !mergedOne) return;
    try {
      await removeWorktree(at, { commit: entry.play.commit, begun: entry.removing, state: entry, log: this.log,
        onBegin: () => { entry.removing = true; this.save(); } });
      entry.removing = false;
    } catch (e) {
      throw Object.assign(new Blocked(`the worktree of its merged run can't be removed: ${e.message}`), { howToClear: [
        `Remove ${slashes(at.worktree)} (git worktree remove), then queue the ticket again`] });
    }
  }

  // Its runner ended, but not as done.
  endUnfinished(entry, at, s) {
    this.end(entry, s.status, { reason: s.reason, problems: s.problems, worktree: fs.existsSync(at.worktree) ? entry.worktree : null });
  }

  // Runs ticket-runner.js, which answers once its runner has the ticket or refused it.
  async runner(...args) {
    const out = await new Promise((resolve, reject) => {
      const child = spawn(process.execPath, [path.join(__dirname, 'ticket-runner.js'), ...args.map(String)], { windowsHide: true, stdio: ['ignore', 'pipe', 'ignore'] });
      let text = '';
      child.stdout.on('data', (d) => { text += d; });
      child.on('error', reject);
      child.on('close', () => resolve(text));
    });
    let answer;
    try { answer = JSON.parse(out); } catch { throw new Error('the runner gave no answer'); }
    if (answer.ok) return;
    if (answer.pid) { // slow to start: it has the ticket once its lock is there
      const { lock } = places(this.main, args[1]);
      while (idInUse(answer.pid) && !fs.existsSync(lock)) await pause(500);
      if (fs.existsSync(lock)) return;
    }
    throw Object.assign(new Blocked(answer.problem), { howToClear: answer.how_to_clear });
  }
  // Waits until no runner has the ticket. look: called now and then meanwhile, and once at the end.
  async untilFree(at, look) {
    for (let checked = Date.now(); fs.existsSync(at.lock); await pause(500)) {
      look();
      // Whether the process is really still the runner takes longer to find out.
      const { pid } = readJson(at.lock) || {};
      if (pid && Date.now() - checked < (idInUse(pid) ? 60000 : 2000)) continue;
      const holder = locks.holder(at.lock);
      if (holder === 'unreadable') {
        throw Object.assign(new Blocked(`${slashes(at.lock)} isn't readable as a lock, so a runner may be live`), { howToClear: [
          `See whether a process with "ticket-runner.js" and "_run" "${at.ticket}" runs`, 'Only if none does, delete that file, then queue the ticket again'] });
      }
      if (!holder) break;
      checked = Date.now();
    }
    look();
  }

  async merge(entry) {
    const at = places(this.main, entry.ticket);
    let state = readJson(at.state);
    if (!state) throw new Blocked(`${slashes(at.state)} can't be read`);
    entry.waits_for = null;
    // Waits for the runner. False if the ticket is no longer done, and has ended.
    const stillDone = async () => {
      await this.untilFree(at, () => {
        const s = readJson(at.state);
        if (!s || s.status !== 'running') return;
        Object.assign(entry, { step: s.step, commit: s.commit });
        progressLabels(this, entry);
        this.save();
      });
      state = readJson(at.state) || state;
      if (state.status === 'running') throw new Blocked(`its runner ended before it was finished; see ${slashes(at.log)}`);
      if (state.status !== 'done') this.endUnfinished(entry, at, state);
      return state.status === 'done';
    };
    // An earlier scheduler may have left a merge-fix, or a runner with new directions, at work.
    if (!await stillDone()) return;
    const problems = []; // the merge's own
    const command = loadSettings(this.main).test_command;
    const report = (changes) => {
      const now = readJson(at.state) || state; // judging a suite may have added to it
      try {
        locks.writeWhole(at.report, withoutSecrets(reportText(at, { ...now, ...changes, problems: [...(changes.problems || []), ...problems, ...now.problems] })));
      } catch (e) { this.log(`the report of #${entry.ticket} can't be written: ${e.message}`); } // what happened stays true
    };
    let merged;
    try {
      while (!merged) {
        try { merged = await this.mergeBranch(entry, at, state, problems, command); } catch (e) {
          if (!e.newDirections) throw e;
          // Other tickets can merge meanwhile.
          this.log(`#${entry.ticket} has new directions, so its runner applies them before it is merged`);
          await this.baseline(at, state, problems, command);
          await this.runner('start', entry.ticket, '--branch', entry.work_branch, ...(entry.command ? ['--command', entry.command] : []),
            '--new-directions', ...(entry.watching ? ['--watch'] : []));
          if (!await stillDone()) return;
        }
      }
    } catch (e) {
      if (!e.inTheWay) report({ status: e.outOfUsage ? 'out_of_usage' : 'blocked', reason: e.message, problems: e.problems });
      throw e;
    }
    report({ status: 'merged', commit: merged.commit, merged_suite: merged.suite, suite_old_failures: merged.old_failures,
      ...(merged.suite && merged.suite !== 'none' ? { suite: 'pass' } : {}) });
    this.end(entry, 'merged', { commit: merged.commit, problems });
  }

  // Merges are serialized here, including Docs, so the work branch moves one ticket at a time.
  async mergeBranch(entry, at, state, problems, command) {
    let release;
    const previous = this.mergeTail;
    this.mergeTail = new Promise((resolve) => { release = resolve; });
    try {
      await previous;
      return await this.mergeBranchNow(entry, at, state, problems, command);
    } finally { release(); }
  }

  async mergeBranchNow(entry, at, state, problems, command) {
    // A previous scheduler may have exited while the runner was still working.
    const merge = state.merge;
    if (merge && merge.status === 'blocked' && !entry.fresh_tries) {
      throw new Blocked(merge.reason, merge.problems || []);
    }
    const fixMerge = (kind, step, work) => this.mergeFix(entry, at, kind, step, work, entry.fresh_tries);
    const gate = directions.gate(at);
    if (needsMergeReview(at, merge)) {
      // They may say how to solve it, so they come first, unless git is still in the middle of that merge.
      if (!gate.settled() && !git(at.worktree, 'rev-parse', '--verify', '--quiet', 'MERGE_HEAD').ok) throw new NewDirections();
      await fixMerge(merge.kind, merge.step, merge.work || merge.commit);
    }
    return mergeTicket({ at, workBranch: entry.work_branch, state: { problems }, log: this.log,
      progress: (step) => { entry.step = step; this.save(); },
      runSuite: command ? () => this.suite(at, command) : null,
      // Nothing to compare with is needed for a result the runner has judged already.
      comparable: (work, commit) => {
        const now = readJson(at.state) || state;
        return (commit === now.suite_commit && now.suite === 'pass') || fs.existsSync(path.join(at.runs, 'suite', `${work}.txt`));
      },
      judge: (step, work) => fixMerge('failures', step, work),
      fixConflict: (files, work) => fixMerge('conflict', null, work),
      gate });
  }

  // Once a merge brought the work branch in, the runner needs the suite's result there to tell which failures
  // are new. A failed try leaves it with the one of the ticket's starting commit.
  async baseline(at, state, problems, command) {
    const shared = command && git(at.worktree, 'merge-base', `refs/heads/${state.work_branch}`, 'HEAD').out;
    if (!shared || git(at.worktree, 'merge-base', '--is-ancestor', shared, state.base).ok ||
      fs.existsSync(path.join(at.runs, 'suite', `${shared}.txt`))) return;
    await suiteAt(at, shared, () => this.suite(at, command), { problems }, this.log);
  }

  async suite(at, command) {
    findBash();
    let n = 1;
    while (fs.existsSync(path.join(at.folder, `merge-${n}.runner.txt`))) n++;
    const minutes = Math.max(15, (loadSettings(this.main).timeout_minutes || {}).test || 0); // as long as before a test step
    const step = `merge-${n}`, output = path.join(at.folder, `${step}.runner.txt`);
    const saved = readJson(at.state);
    const port = (saved && saved.port) || claimPort(this.main, at.ticket, at.worktree);
    this.log(`#${at.ticket}: the suite, as ${step}`);
    const to = fs.openSync(output, 'w');
    let ended;
    try {
      const child = spawnBash([path.join(__dirname, 'run-step.sh'), '--ticket', String(at.ticket), '--step', step, '--role', 'suite',
        '--runs-dir', at.runs].map(slashes).concat('--suite-timeout', `${minutes}m`, '--suite', command), { cwd: at.worktree, env: portEnv(port), stdio: ['ignore', to, to] });
      ended = new Promise((resolve, reject) => { child.on('exit', resolve); child.on('error', reject); });
      ended.catch(() => {}); // it is awaited below
      if (child.pid) this.lock.addStep(step, child.pid);
    } finally { fs.closeSync(to); }
    try { await ended; } finally { this.lock.removeStep(step); }
    const summary = readJson(path.join(at.folder, `${step}.summary.json`));
    if (!summary || summary.automated_exit_code === null) throw new Blocked(`the test suite did not run: ${lastLines(readText(output), 3)}`);
    return { step, code: summary.automated_exit_code, commit: summary.commit };
  }
  // Starts the ticket's runner again to judge and fix a merge problem: a conflict (step null), or new suite
  // failures in that step. Resolves to the runner's `merge` record, whose status is clean or fixed, or throws
  // when the ticket is blocked or the engine ran out of usage.
  async mergeFix(entry, at, kind, step, work, fresh = false) {
    await this.runner('merge-fix', at.ticket, kind, ...(step ? [step] : []), work,
      ...(fresh ? ['--fresh'] : []), ...(entry.command ? ['--command', entry.command] : []),
      ...(entry.watching ? ['--watch'] : []));
    if (fresh) { delete entry.fresh_tries; this.save(); }
    await this.untilFree(at, () => {
      const s = readJson(at.state);
      if (s && s.step && s.step !== entry.step) { entry.step = s.step; this.save(); }
      if (typeof entry.ticket === 'number') progressLabels(this, entry);
    });
    const { merge } = readJson(at.state) || {};
    if (!merge || merge.kind !== kind || merge.status === 'checking') throw new Blocked(`its runner ended before it had fixed the merge; see ${slashes(at.log)}`);
    if (merge.status === 'out_of_usage') throw Object.assign(new Error(merge.reason), { outOfUsage: merge.out_of_usage });
    if (merge.status === 'blocked') throw new Blocked(merge.reason, merge.problems || []);
    if (!['clean', 'fixed'].includes(merge.status)) throw new Blocked('the runner returned no merge decision');
    return merge;
  }

  // Removes the worktrees of merged tickets. False if one is left for later.
  async cleanUp() {
    let all = true;
    for (const entry of this.board.tickets.filter((t) => t.state === 'merged' && t.worktree)) {
      const at = places(this.main, entry.ticket);
      try {
        await removeWorktree(at, { commit: entry.commit, begun: entry.removing, state: entry, log: this.log,
          onBegin: () => { entry.removing = true; this.save(); } });
        Object.assign(entry, { worktree: null, removing: false });
      } catch (e) {
        all = false;
        this.log(`the worktree of #${entry.ticket} can't be removed yet: ${e.message}`);
      }
      this.save();
    }
    return all;
  }
}

function requestsIn(folder) {
  try { return fs.readdirSync(folder).filter((n) => n.endsWith('.json')).sort(); } catch { return []; }
}

async function schedule(main, answer, warning) {
  const at = files(main);
  const log = (line) => fs.appendFileSync(at.log, withoutSecrets(`${new Date().toISOString()} ${line}\n`));
  process.on('uncaughtException', (e) => { log(`crashed: ${e.stack}`); process.exit(1); });
  const yes = (pid) => { if (!answer.done) answer({ ok: true, pid, warning }); };
  do {
    let got;
    while (!(got = locks.acquire(at.lock)).lock) {
      if (got.by === 'owner') return yes(got.holder.pid);
      if (got.by === 'unreadable') {
        return answer.done || answer({ ok: false, refused: 'lock', problem: `${slashes(at.lock)} is there but isn't readable as a lock, so a scheduler may be live.`,
          how_to_clear: [`See whether a process with "scheduler.js" and "_run" runs: ${WINDOWS ? 'Get-CimInstance Win32_Process -Filter "Name=\'node.exe\'" | Select-Object ProcessId, CommandLine' : 'ps -A -o pid,args | grep scheduler'}`,
            'Only if none does, delete that file and ask again.'] });
      }
      yes(process.pid); // the last scheduler's suite run still goes on; it ends by itself
      await pause(1000);
    }
    let timer;
    try {
      const scheduler = new Scheduler(main, got.lock, log, warning);
      log(`started as process ${process.pid}`);
      scheduler.save();
      yes(process.pid);
      timer = setInterval(() => { if (!scheduler.finishing) scheduler.takeRequests(); }, 500);
      await scheduler.run();
      log('nothing is left that can go on');
    } finally { clearInterval(timer); got.lock.release(); }
  } while (requestsIn(at.requests).length); // written after the last look, when the lock still said someone would
}

// ---------------------------------------------------------------------------------------------
const [command, ...given] = process.argv.slice(2);
const parents = [], waits = [], numbers = [], ready = [], explicit = [];
const options = {};
let bad = false, currentBranch = false, still = false, saved = false;
for (let i = 0; i < given.length && !bad;) {
  const arg = given[i];
  if (command === 'resume' && arg === '--current-branch') {
    currentBranch = true;
    i++;
  } else if (command === 'fix' && ['--still', '--saved'].includes(arg)) {
    if (arg === '--still') still = true;
    else saved = true;
    i++;
  } else if (['queue', 'resume', 'fix'].includes(command) && ['--watch', '--no-watch', '--shutdown'].includes(arg)) {
    if (arg === '--shutdown') options.shutdown = true;
    else options.watch = arg === '--watch';
    i++;
  } else if (['queue', 'resume', 'fix'].includes(command) && ['--mode', '--engine', '--fallback', '--usage-since'].includes(arg)) {
    const value = given[i + 1];
    if (!value) { bad = true; break; }
    if (arg === '--mode') options.mode = value;
    if (arg === '--fallback') options.fallback_engine = value;
    if (arg === '--usage-since') options.usage_since = Number(value);
    if (arg === '--engine') {
      const parts = value.split('=');
      if (parts.length !== 2 || !ROLES.includes(parts[0])) { bad = true; break; }
      (options.roles ||= {})[parts[0]] = parts[1];
    }
    i += 2;
  } else if (command === 'queue' && ['--ready-only', '--explicit'].includes(arg)) {
    const n = Number(given[i + 1]);
    if (!Number.isSafeInteger(n) || n < 1) { bad = true; break; }
    (arg === '--ready-only' ? ready : explicit).push(n);
    numbers.push(n);
    i += 2;
  } else if (command === 'queue' && arg === '--parent') {
    const value = given[i + 1];
    if (!value || !/^#?[1-9]\d*$/.test(value)) { bad = true; break; }
    parents.push(Number(value.replace('#', '')));
    i += 2;
  } else if (command === 'queue' && arg === '--wait') {
    const wait = parseWait(given[i + 1]);
    if (!wait) { bad = true; break; }
    waits.push(wait);
    i += 2;
  } else if ((command === 'queue' || (command === 'fix' && !numbers.length)) && /^#?[1-9]\d*$/.test(arg)) {
    numbers.push(Number(arg.replace('#', '')));
    i++;
  } else { bad = true; break; }
}
if (command === 'queue' && !bad && numbers.length && validOptions(options)) {
  printAnswer(ask('queue', { tickets: [...new Set(numbers)], parents, waits, options, ready, explicit }), 'Not queued');
} else if (command === 'fix' && !bad && numbers.length && validOptions(options)) {
  const words = saved ? null : fs.readFileSync(0, 'utf8');
  if (saved || words.trim()) printAnswer(ask('fix', { tickets: numbers, options, still, words }), 'Not started');
  else printUsage(__filename);
} else if (command === 'resume' && !bad && validOptions(options)) {
  printAnswer(ask('resume', { options, currentBranch }), 'Not resumed');
} else if (command === '_run' && given.length === 1) {
  delete process.env.FACTORY_WATCH;
  const answer = answerer(given[0]), main = process.cwd();
  schedule(main, answer, outliveWarning(`${given[0]}.job`, 'scheduler')).catch((e) => {
    fs.appendFileSync(files(main).log, withoutSecrets(`${new Date().toISOString()} ${e.stack}\n`));
    if (!answer.done) answer({ ok: false, refused: 'setup', problem: e.message, how_to_clear: [] });
    process.exitCode = 1;
  });
} else printUsage(__filename);
