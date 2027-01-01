#!/usr/bin/env node
// ticket-runner.js: take one ticket from its issue to a short report, in the background.
//
// Usage (from the project's main folder):
//   node ticket-runner.js start <ticket>
//
// It starts the runner, a process of its own that goes on when the session that started it closes, and
// prints one JSON line once the runner has the ticket:
//   {"ok":true,"ticket":12,"pid":...,"branch":...,"worktree":...,"state":...,"report":...,"warning":null}
//   {"ok":false,"refused":"lock|branch|worktree|setup","problem":"...","how_to_clear":["..."]}
// A refusal changes nothing, and is also explained as plain text on stderr. Exit codes: 0 started,
// 1 refused or not started, 2 bad usage.
//
// The runner works on branch factory/<ticket>, in the git worktree .factory/worktrees/<ticket>, made from
// the branch the main folder is on. It runs implement, then review and test (settings: mode,
// review_and_test), each with run-step.sh, which also ends a step's processes. What a script can't decide
// it asks the `runner` engine (see judgments.js). It never asks the user anything:
//   - What the checks find goes into a fix step, and then into a check of what was fixed (max_fix_rounds).
//   - A step that fails is run once more. A simple ticket can move to the complex engines, once.
//   - A rate limit is waited out. An engine out of usage gives way to its `fallback`.
//   - Files a step leaves uncommitted are stashed, and named in the report.
// It ends as done, as blocked, or as out_of_usage when no fallback is left, which can go on later. It only
// reads from GitHub, and never merges or removes its worktree or branch.
//
// Writes, under .factory/runs/<ticket>/, beside each step's own files (see run-step.sh):
//   state.json         where the ticket is; replaced whole after every step
//   report.md          the result, under one screen
//   runner.lock        the live runner and its steps (see process-lock.js); removed at the end
//   runner.log         what the runner did
//   <step>.runner.txt  what run-step.sh printed
//
// Environment: as run-step.sh, plus FACTORY_GH_BIN, which replaces the gh command (a .js file is run with
// node; the tests use it). The runner and its steps get the environment `start` was called with. Keys in
// it are never written to a file, the log or a command line. Steps never open a window (FACTORY_WATCH
// is ignored).

'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn, spawnSync } = require('child_process');
const locks = require('./process-lock.js');
const judgments = require('./judgments.js');

const WINDOWS = process.platform === 'win32';
const slashes = (p) => p.replace(/\\/g, '/');
const plugin = path.resolve(__dirname, '..');

function run(command, args, options = {}) {
  const r = spawnSync(command, args, { encoding: 'utf8', windowsHide: true, maxBuffer: 1 << 26, ...options });
  return { ok: r.status === 0, out: (r.stdout || '').trim(), err: (r.error ? r.error.message : r.stderr || '').trim() };
}
const git = (folder, ...args) => run('git', ['-C', folder, ...args]);
function gitOrFail(folder, ...args) {
  const r = git(folder, ...args);
  if (!r.ok) throw new Error(`git ${args.slice(0, 2).join(' ')} failed: ${lastLines(r.err, 3)}`);
  return r.out;
}
function lastLines(text, n) { return text.split(/\r?\n/).filter((l) => l.trim()).slice(-n).join(' / '); }
function readText(file) { try { return fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, ''); } catch { return ''; } }
function readJson(file) { try { return JSON.parse(readText(file)); } catch { return null; } }

function places(main, ticket) {
  const runs = path.join(main, '.factory', 'runs'), folder = path.join(runs, String(ticket));
  return { main, ticket, runs, folder, branch: `factory/${ticket}`,
    worktree: path.join(main, '.factory', 'worktrees', String(ticket)),
    state: path.join(folder, 'state.json'), report: path.join(folder, 'report.md'),
    lock: path.join(folder, 'runner.lock'), log: path.join(folder, 'runner.log') };
}

// A folder git never shows, in a project whose .factory/.gitignore doesn't name it too.
function ignoredFolder(folder) {
  fs.mkdirSync(folder, { recursive: true });
  const ignore = path.join(folder, '.gitignore');
  if (!fs.existsSync(ignore)) fs.writeFileSync(ignore, '*\n');
}

// ---------------------------------------------------------------------------------------------
// start: launch the runner and pass on its answer.
// ---------------------------------------------------------------------------------------------
// Returns the process id. On Windows, note gets whether it could leave the session's job.
function startDetached(args, note) {
  if (!WINDOWS) {
    const child = spawn(process.execPath, args, { detached: true, stdio: 'ignore' });
    child.on('error', () => {}); // then it has no id
    child.unref();
    if (!child.pid) throw new Error('node could not be started');
    return child.pid;
  }
  const options = ['-CommandLine', [process.execPath, ...args].map((a) => `"${a}"`).join(' '), '-Note', note];
  if (process.env.PSModulePath) options.push('-ModulePath', process.env.PSModulePath);
  if (process.env.PSExecutionPolicyPreference) options.push('-Policy', process.env.PSExecutionPolicyPreference);
  const r = run('powershell.exe', ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
    '-File', path.join(__dirname, 'start-detached.ps1'), ...options], { timeout: 60000 });
  const started = /^started (\d+)$/m.exec(r.out);
  if (!started) throw new Error(lastLines(r.out || r.err, 3) || 'PowerShell did not answer');
  return Number(started[1]);
}

function start(ticket) {
  const notStarted = (problem) => ({ ok: false, refused: 'setup', problem, how_to_clear: [] });
  const root = run('git', ['rev-parse', '--show-toplevel']);
  if (!root.ok) return notStarted('not inside a git repository');
  const main = path.resolve(root.out);
  if (/\/\.factory\/worktrees\/[^/]+$/.test(slashes(main))) {
    return notStarted("this is a ticket's worktree; start tickets from the main folder");
  }
  for (const name of ['config.json', 'project.md']) {
    if (!fs.existsSync(path.join(main, '.factory', name))) return notStarted(`.factory/${name} is missing; run /factory:setup first`);
  }
  const at = places(main, ticket);
  process.chdir(main);
  ignoredFolder(at.runs);
  fs.mkdirSync(at.folder, { recursive: true });
  const answerFile = path.join(at.folder, `start-${process.pid}-${Date.now()}.json`);
  let pid;
  try { pid = startDetached([path.resolve(__filename), '_run', String(ticket), answerFile], `${answerFile}.job`); } catch (e) {
    locks.remove(`${answerFile}.job`);
    return notStarted(`the runner could not be started: ${e.message}`);
  }
  const running = () => { try { process.kill(pid, 0); return true; } catch (e) { return e.code !== 'ESRCH'; } };
  for (const deadline = Date.now() + 90000; Date.now() < deadline; locks.sleep(100)) {
    const ended = !running();
    const answer = readJson(answerFile);
    if (answer) { locks.remove(answerFile); return answer; }
    if (ended) return notStarted(`the runner (process ${pid}) ended before it answered; see ${slashes(at.log)}`);
  }
  return notStarted(`the runner (process ${pid}) has not answered yet; see ${slashes(at.log)} before starting it again`);
}

// ---------------------------------------------------------------------------------------------
// Refusals: why, and how to clear it without losing work.
// ---------------------------------------------------------------------------------------------
function lockRefusal(at, { holder, by }) {
  const lock = slashes(at.lock), refused = 'lock';
  if (by === 'unreadable') {
    return { refused, problem: `${lock} is there but isn't readable as a lock, so a runner may be live.`, how_to_clear: [
      `See whether one is: ${WINDOWS
        ? `Get-CimInstance Win32_Process -Filter "Name='node.exe'" | Select-Object ProcessId, CommandLine`
        : 'ps -A -o pid,args | grep ticket-runner'}`,
      `Only if no line there has "ticket-runner.js" and "_run" "${at.ticket}", delete that file and start again.`] };
  }
  const steps = holder.steps.map((s) => s.name).join(' and ');
  const pids = [...(by === 'owner' ? [holder.pid] : []), ...holder.steps.map((s) => s.pid)];
  const stop = WINDOWS
    ? `taskkill /F /PID ${by === 'owner' ? holder.pid : by.pid}   (everything it started ends with it)`
    : `kill ${pids.join(' ')}   (each step ends what it started)`;
  return { refused,
    problem: by === 'owner'
      ? `ticket #${at.ticket} already has a live runner: process ${holder.pid}${steps ? `, on ${steps}` : ''}.`
      : `ticket #${at.ticket}'s last runner is gone, but its step ${by.name} still runs (process ${by.pid}) and works in the same worktree.`,
    how_to_clear: [
      by === 'owner' ? `Wait for it. It ends by itself and leaves its result in ${slashes(at.report)}`
        : 'Wait for that step. It ends by itself, at the latest when its time is up.',
      `Or stop it: ${stop}`,
      `Don't delete ${lock}: it no longer counts once those processes are gone.`] };
}

function leftoverRefusal(at) {
  const trees = gitOrFail(at.main, 'worktree', 'list', '--porcelain').split(/\n\n+/).map((block) => ({
    path: (/^worktree (.*)$/m.exec(block) || [])[1], branch: (/^branch refs\/heads\/(.*)$/m.exec(block) || [])[1] }));
  const real = (p) => { try { p = fs.realpathSync.native(p); } catch { /* gone */ } return WINDOWS ? slashes(p).toLowerCase() : p; };
  const tree = trees.find((t) => t.path && (t.branch === at.branch || real(t.path) === real(at.worktree)));
  const hasBranch = git(at.main, 'show-ref', '--verify', '--quiet', `refs/heads/${at.branch}`).ok;
  const hasFolder = fs.existsSync(at.worktree);
  if (!tree && !hasBranch && !hasFolder) return null;

  const problems = [], steps = [];
  if (tree && !fs.existsSync(tree.path)) {
    problems.push(`git still lists a worktree at ${tree.path}, but that folder is gone`);
    steps.push('Make git forget worktrees whose folder is gone: git worktree prune');
  } else if (tree) {
    const files = git(tree.path, 'status', '--porcelain').out.split('\n').filter(Boolean).length;
    problems.push(`the worktree ${tree.path} already exists${files ? `, with ${files} uncommitted file${files > 1 ? 's' : ''}` : ''}`);
    if (files) steps.push(`Look at the uncommitted files, and copy out or commit what you want to keep: git -C "${tree.path}" status`);
    steps.push(`Remove the worktree (git refuses while it has uncommitted files): git worktree remove "${tree.path}"`);
  }
  if (hasFolder && !(tree && real(tree.path) === real(at.worktree))) {
    problems.push(`the folder ${slashes(at.worktree)} already exists, and git doesn't know it as a worktree`);
    steps.push(`Look inside ${slashes(at.worktree)}, then move it somewhere else, or delete it if nothing there matters`);
  }
  if (hasBranch) {
    const sha = git(at.main, 'rev-parse', '--short', at.branch).out;
    const extra = Number(git(at.main, 'rev-list', '--count', `HEAD..${at.branch}`).out);
    if (extra) {
      problems.push(`the branch ${at.branch} already exists, with ${extra} commit${extra > 1 ? 's' : ''} your current branch doesn't have`);
      steps.push(`Keep its commits under another name: git branch -m ${at.branch} kept/${at.ticket}-${sha}`,
        `(Only if you are sure you don't want those commits, delete it instead: git branch -D ${at.branch})`);
    } else {
      problems.push(`the branch ${at.branch} already exists; your current branch has all its commits`);
      steps.push(`Delete the branch (git refuses if that would lose commits): git branch -d ${at.branch}`);
    }
  }
  const last = readJson(at.state);
  if (last && ['done', 'blocked', 'out_of_usage'].includes(last.status) && fs.existsSync(at.report)) {
    steps.unshift(`Read how its last run ended (${last.status.replace(/_/g, ' ')}): ${slashes(at.report)}`);
  }
  steps.push(`Start again: node "${slashes(path.resolve(__filename))}" start ${at.ticket}`);
  return { refused: tree || hasFolder ? 'worktree' : 'branch',
    problem: `ticket #${at.ticket} was started before: ${problems.join('; ')}.`, how_to_clear: steps };
}

// ---------------------------------------------------------------------------------------------
// Settings: the plugin's, then the user's, then the project's. Objects merge key by key.
// ---------------------------------------------------------------------------------------------
function loadSettings(main) {
  const user = process.env.FACTORY_USER_DIR || path.join(os.homedir(), '.claude', 'factory');
  const settings = {};
  for (const file of [path.join(plugin, 'defaults.json'), path.join(user, 'config.json'), path.join(main, '.factory', 'config.json')]) {
    if (!fs.existsSync(file)) continue;
    let layer;
    try { layer = JSON.parse(readText(file)); } catch (e) { throw new Error(`${slashes(file)} is not valid JSON: ${e.message}`); }
    for (const [key, value] of Object.entries(layer)) {
      const both = [settings[key], value].every((v) => v && typeof v === 'object' && !Array.isArray(v));
      settings[key] = both ? { ...settings[key], ...value } : value;
    }
  }
  if (!['full', 'light', 'auto'].includes(settings.mode)) throw new Error(`the setting mode must be full, light or auto, not ${settings.mode}`);
  return settings;
}

// ---------------------------------------------------------------------------------------------
// Reading a worker's final message: "NAME: text" headings (see roles/), each with the lines below it.
// ---------------------------------------------------------------------------------------------
const HEADINGS = ['SUMMARY', 'WHAT TO TEST', 'NOTES', 'COMMIT', 'VERDICT', 'PROBLEMS', 'CRITERIA', 'SUGGESTIONS',
  'AUTOMATED', 'PASSED', 'FAILED', 'NEEDS HUMAN'];
function sections(text) {
  const found = {};
  let current = null;
  for (const line of text.split(/\r?\n/)) {
    const m = /^[*#\s]*([A-Z][A-Z ]+?)[*\s]*:[*\s]*(.*)$/.exec(line);
    if (m && HEADINGS.includes(m[1])) { current = found[m[1]] = []; if (m[2].trim()) current.push(m[2].trim()); }
    else if (current && line.trim() && !/^```/.test(line.trim())) current.push(line.trim());
  }
  return (name) => (found[name] || []).filter((l) => !/^(-\s*)?none\.?$/i.test(l));
}
const item = (line) => line.replace(/^(-|\d+[.)])\s+/, '');

// ---------------------------------------------------------------------------------------------
// The runner.
// ---------------------------------------------------------------------------------------------
class Blocked extends Error {
  constructor(reason, problems = []) { super(reason); this.problems = problems; }
}
// A step that gave no usable result, twice. It blocks the ticket unless something else can be tried.
class StepFailed extends Blocked {
  constructor(reason, unfinished) { super(reason); this.unfinished = unfinished; }
}
// An engine is out of usage and no fallback is left. The ticket isn't blocked: it can go on later.
class OutOfUsage extends Error {
  constructor(engines, step, why) {
    const last = engines[engines.length - 1];
    super(`${engines.join(' and ')} ${engines.length > 1 ? 'have' : 'has'} none left for ${step}, and no ${
      engines.length > 1 ? 'other ' : ''}fallback is set for ${engines.length > 1 ? last : 'it'}${why ? ` (${why})` : ''}`);
    this.outOfUsage = { engine: last, step };
  }
}

// Whatever a tool printed may end up in a reason, so values of the environment's keys are taken out.
const secrets = Object.entries(process.env)
  .filter(([name, value]) => /KEY|TOKEN|SECRET|PASSWORD|CREDENTIAL/i.test(name) && value.length >= 8).map(([, value]) => value);
const withoutSecrets = (text) => secrets.reduce((t, s) => t.split(s).join('***'), text);

async function work(at, answer, warning) {
  const log = (line) => fs.appendFileSync(at.log, withoutSecrets(`${new Date().toISOString()} ${line}\n`));
  process.on('uncaughtException', (e) => { log(`crashed: ${e.stack}`); process.exit(1); });
  const refuse = (refusal) => {
    log(`refused: ${refusal.problem}`);
    answer({ ok: false, ticket: at.ticket, ...refusal });
  };

  const got = locks.acquire(at.lock);
  if (!got.lock) return refuse(lockRefusal(at, got));
  const lock = got.lock;
  try {
    let settings, workBranch, base;
    try {
      const leftover = leftoverRefusal(at);
      if (leftover) return refuse(leftover);
      settings = loadSettings(at.main);
      workBranch = git(at.main, 'symbolic-ref', '--short', '-q', 'HEAD').out;
      if (!workBranch) throw new Error('the main folder is not on a branch; switch to the work branch first');
      base = gitOrFail(at.main, 'rev-parse', '--verify', 'HEAD');
    } catch (e) { return refuse({ refused: 'setup', problem: e.message, how_to_clear: [] }); }

    const state = { version: 1, ticket: at.ticket, title: '', status: 'running', step: 'prepare', warning,
      work_branch: workBranch, base, branch: at.branch, worktree: slashes(at.worktree), commit: null,
      mode: settings.mode, level: null, level_reason: null, escalated: false, tested: null, test_reason: null,
      suite: null, suite_failures: [], suite_old_failures: [], suite_reason: null, steps: [], summary: [], what_to_test: [], needs_human: [],
      implement_session: null, fix_rounds: 0, fix_base: null, fix_problems: null, to_test: [], passed: [], review_problems: [], test_failures: [],
      tried: [], engines_out: [], out_of_usage: null, notes: [], suggestions: [], problems: [], reason: null, pid: process.pid, started: new Date().toISOString() };
    const save = (changes) => {
      Object.assign(state, changes, { updated: new Date().toISOString() });
      locks.writeWhole(at.state, withoutSecrets(JSON.stringify(state, null, 2)) + '\n');
    };
    locks.remove(at.report);
    save({});
    log(`started as process ${process.pid}, from ${workBranch} at ${base}`);
    if (state.warning) log(`warning: ${state.warning}`);
    answer({ ok: true, ticket: at.ticket, pid: process.pid, branch: at.branch, worktree: state.worktree,
      state: slashes(at.state), report: slashes(at.report), warning: state.warning });

    let end = { status: 'done' };
    try { await takeThrough(at, settings, state, save, lock, log); } catch (e) {
      if (e.outOfUsage) {
        end = { status: 'out_of_usage', reason: e.message, out_of_usage: e.outOfUsage };
        try {
          const files = leftovers(at);
          if (files.length) state.problems.push(`Uncommitted files of the step that was cut off are still in the worktree: ${files.join(', ')}`);
        } catch { /* there is no worktree */ }
        end.problems = [...whatFailed(state), ...state.problems];
      } else {
        if (!(e instanceof Blocked)) log(e.stack);
        try { stashLeftovers(at, state, 'blocked', log); } catch { /* there is no worktree */ }
        end = { status: 'blocked', reason: e.message, problems: [...(e.problems || []), ...state.problems] };
      }
    }
    if (end.status !== 'done') { // a step that failed may have committed
      const last = git(at.main, 'rev-parse', '--verify', '--quiet', `refs/heads/${at.branch}`).out;
      state.commit = last && last !== state.base ? last : null;
    }
    const report = withoutSecrets(reportText(at, { ...state, ...end }));
    locks.writeWhole(at.report, report);
    save({ ...end, step: end.out_of_usage ? state.step : null, finished: new Date().toISOString() });
    log(`${end.status}${end.reason ? `: ${end.reason}` : ''}`);
  } finally { lock.release(); }
}

// Windows may refuse to start a process outside the job its caller is in (see start-detached.ps1).
function outliveWarning(note) {
  if (!WINDOWS) return null;
  const where = readText(note).trim();
  locks.remove(note);
  return where === 'outside' ? null
    : 'Windows did not let this runner start outside the job its session runs in. Closing that session or its window may end the runner.';
}

function gh(at, ...args) {
  const bin = process.env.FACTORY_GH_BIN || 'gh';
  const options = { cwd: at.main, timeout: 60000 };
  return bin.endsWith('.js') ? run(process.execPath, [bin, ...args], options) : run(bin, args, options);
}
function issue(at, n, fields) {
  const r = gh(at, 'issue', 'view', String(n), '--json', fields);
  try { if (r.ok) return JSON.parse(r.out); } catch { /* below */ }
  throw new Blocked(`could not read issue #${n}: ${lastLines(r.err, 3) || 'gh gave no usable answer'}`);
}

async function takeThrough(at, settings, state, save, lock, log) {
  findBash();
  const ticket = issue(at, at.ticket, 'number,title,body,labels');
  save({ title: ticket.title });
  const ticketText = `Ticket #${at.ticket}: ${ticket.title}\n\n${ticket.body}\n`;

  // The parent spec is context for the review. A ticket without one gives a 404.
  let parentText = '';
  const parent = gh(at, 'api', `repos/{owner}/{repo}/issues/${at.ticket}/parent`, '--jq', '.number');
  if (parent.ok && /^\d+$/.test(parent.out)) {
    const spec = issue(at, parent.out, 'number,title,body');
    parentText = `\nParent spec #${parent.out}: ${spec.title}\n${spec.body}\n`;
  } else if (!/404/.test(parent.err)) {
    state.problems.push('The review ran without the parent spec: GitHub did not say whether there is one.');
    log(`no parent: ${lastLines(parent.err, 2)}`);
  }

  ignoredFolder(path.dirname(at.worktree));
  gitOrFail(at.main, 'worktree', 'add', '-b', at.branch, at.worktree, state.base);
  log(`worktree ${state.worktree}`);

  const suite = settings.test_command;
  const tried = (text) => { save({ tried: [...state.tried, text] }); log(text); };
  // more: resume, fresh, from, unfinished and tries, as in takeStep
  const step = (name, role, roleSetting, task, extra = [], more = {}) =>
    takeStep({ at, settings, state, save, lock, log, tried, name, role, roleSetting, task, extra, ...more });
  const judge = {
    ask: async (question, asked, schema) => {
      const name = `${question}-${state.steps.filter((s) => s.step.startsWith(`${question}-`)).length + 1}`;
      const schemaFile = path.join(at.folder, `${name}.schema.json`);
      fs.writeFileSync(schemaFile, JSON.stringify(schema));
      return (await step(name, 'judge', 'runner', asked, ['--schema', slashes(schemaFile)], { tries: 1 })).answer; // it is asked again itself
    },
    note: (text) => { state.problems.push(text); log(text); },
  };
  // The suite's result at the ticket's starting commit, when one was kept, tells which failures are new.
  // It is copied to the ticket's folder, as a worker may not read outside that and its worktree.
  const baseline = readText(path.join(at.runs, 'suite', `${state.base}.txt`)) || null;
  const baselineFile = path.join(at.folder, 'baseline.automated.txt');
  locks.remove(baselineFile);
  if (baseline !== null) fs.writeFileSync(baselineFile, baseline);

  // Settles state.suite from a step's run of it.
  const settleSuite = async (summary) => {
    const suite = suiteResult(summary);
    if (suite !== 'fail') return save({ suite, suite_failures: [], suite_old_failures: [], suite_reason: suite === 'pass' ? 'every test passed' : null });
    save(await judgments.failures(judge, { baseline, output: readText(summary.automated_file), outputFile: summary.automated_file }));
    return log(`suite: ${state.suite} (${state.suite_reason})`);
  };

  save({ step: 'level' });
  save(await judgments.level(judge, settings, ticket));
  log(`level: ${state.level || 'none'} (${state.level_reason})`);

  const suiteFrom = (sha) => (suite ? ['--suite', suite, '--suite-from', sha] : []);
  const head = () => gitOrFail(at.worktree, 'rev-parse', 'HEAD');
  // What is wrong with the result of an implement or fix step that began at the commit `from`: null, or why
  // it isn't finished and what to ask its worker.
  const uncommitted = (from) => (result) => {
    const now = head(), on = git(at.worktree, 'symbolic-ref', '--short', '-q', 'HEAD').out;
    const said = (/\b[0-9a-f]{7,40}\b/.exec(result.section('COMMIT')[0] || '') || [])[0];
    if (on !== at.branch) throw new Blocked(`${result.name} left the worktree on ${on || 'no branch'} instead of ${at.branch}`);
    if (now === from) return { why: 'ended without a commit', ask: 'You ended without committing. Finish and commit the ticket, then end with the final message.\n' };
    save({ commit: now });
    return said && now.startsWith(said) ? null : { why: `reported ${said ? `commit ${said}` : 'no commit'}, but the branch is at ${now}`, usable: true,
      ask: `Your final message's COMMIT line doesn't name this branch's last commit, ${now}. Commit anything of yours that isn't yet, then ` +
        'end with the whole final message again (SUMMARY / WHAT TO TEST / NOTES / COMMIT).\n' };
  };

  save({ step: 'implement' });
  const implement = (name) => step(name, 'implement', 'implementer', ticketText, suiteFrom(state.base),
    { from: state.base, unfinished: uncommitted(state.base) });
  // A simple ticket that turns out to be too much for the simple engines: for the rest of it, the complex ones.
  const escalate = (why) => {
    save({ level: 'complex', escalated: true });
    tried(`Moved to the complex engines: ${why}`);
  };
  let done;
  try { done = await implement('implement'); } catch (e) {
    if (!(e instanceof StepFailed) || state.level !== 'simple') throw e;
    escalate(e.message);
    startOver(at, state, save, log);
    save({ step: 'implement-2' });
    done = await implement('implement-2');
  }
  const whatToTest = done.section('WHAT TO TEST');
  save({ implement_session: done.summary.session_id, summary: done.section('SUMMARY'), notes: done.section('NOTES'),
    what_to_test: whatToTest.map(item), to_test: whatToTest.map(item) });
  stashLeftovers(at, state, 'implement', log);
  if (suite) { save({ step: 'failures' }); await settleSuite(done.summary); } else save({ suite: 'not run (no test command)' });

  save({ step: 'testing' });
  save(await judgments.testing(judge, settings, ticket, { whatToTest,
    changed: gitOrFail(at.worktree, 'diff', '--name-only', `${state.base}..HEAD`) }));
  const { tested } = state;
  log(`tested: ${tested} (${state.test_reason})`);

  // One fix round: everything the checks found, in one step.
  const fix = async () => {
    const round = state.fix_rounds + 1, name = `fix-${round}`, from = head();
    save({ step: name, fix_rounds: round, fix_base: from });
    const found = foundText(state), problems = 'The checks found problems. Fix all of them, commit, and end with the final message\n' +
      '(SUMMARY / WHAT TO TEST / NOTES / COMMIT), WHAT TO TEST covering what you changed.\n\n' + found;
    const fresh = `${ticketText}\nBASE: ${state.base}\n\n${problems}`;
    // The first fix goes on in the implementer's session. Later ones go to the fixer, when one is set.
    const fixer = round > 1 && (settings.roles || {}).fixer;
    const session = fixer ? null : state.implement_session;
    const takeOver = 'Another worker implemented this ticket and tried to fix it, but the checks still fail. You are taking over.\n' +
      `Read the ticket, the diff (\`git diff ${state.base}..HEAD\`) and the code it touches, then fix the problems below.\n\n`;
    const count = state.review_problems.length + state.test_failures.length + state.suite_failures.length;
    save({ fix_problems: found });
    let fixed;
    try {
      fixed = await step(name, 'fix', fixer ? 'fixer' : 'implementer', session ? problems : (fixer ? takeOver : '') + fresh,
        suiteFrom(from), { resume: session, fresh, from, unfinished: uncommitted(from) });
    } catch (e) {
      if (e instanceof Blocked) e.problems = whatFailed(state);
      if (!(e instanceof StepFailed) || head() !== from || !e.unfinished) throw e;
      tried(e.message);
      return false; // nothing changed, so there is nothing to check again
    }
    tried(`${name} on ${fixed.engine}, for ${count} problem${count === 1 ? '' : 's'}`);
    const steps = fixed.section('WHAT TO TEST').map(item);
    save({ notes: [...state.notes, ...fixed.section('NOTES')], what_to_test: [...state.what_to_test, ...steps],
      to_test: [...state.to_test, ...steps] });
    stashLeftovers(at, state, name, log);
    if (suite) await settleSuite(fixed.summary);
    return true;
  };

  // A review covers the whole ticket the first time, then only the last fix. A test covers the whole list
  // the first time it runs, then what failed and what fixes changed.
  let tests = 0;
  const review = (round) => step(`review-${round}`, 'review', 'reviewer', round === 1
    ? `${ticketText}${parentText}\nBASE: ${state.base}\nReview the commits BASE..HEAD.\n`
    : `${ticketText}\nBASE: ${state.fix_base}\nThis is a fix review. The commits BASE..HEAD were meant to fix these problems:\n\n${
      state.fix_problems}`, [], { unfinished: noVerdict });
  const test = () => step(`test-${++tests}`, 'test', 'tester',
    `Ticket #${at.ticket}: ${ticket.title}. Commits BASE..HEAD, BASE = ${state.base}.\n\n` +
    `WHAT TO TEST:\n${state.to_test.map((s, i) => `${i + 1}. ${s}`).join('\n') || '(nothing besides the automated tests)'}\n` +
    (tests > 1 ? `\nPASSED EARLIER:\n${bullets(state.passed)}\n\nNEEDS HUMAN EARLIER:\n${bullets(state.needs_human)}\n` : '') +
    (state.suite_old_failures.length ? `\nThese failures of the automated tests were there before this ticket. Treat them as known failures:\n${
      bullets(state.suite_old_failures)}\n` : '') +
    // When the suite timed out after the last commit, the tester sees its failures before they are judged.
    (suite && state.suite !== 'pass' && baseline !== null ? `\nThe automated tests' output at BASE is in ${
      slashes(baselineFile)}. A failure that is also in there was there before this ticket: treat it as a known failure.\n` : ''), suite ? ['--pretest', suite] : [],
    { unfinished: noVerdict });

  for (let round = 1; ; round++) {
    const reviewName = `review-${round}`;
    const errors = [], failed = []; // steps that gave no result, and checks that failed
    const found = {}; // what a check didn't get to stays as it was
    const check = async (one) => {
      try {
        const verdict = await readVerdict(state, save, settleSuite, await one());
        Object.assign(found, verdict.found);
        if (verdict.failed) failed.push(verdict.failed);
      } catch (e) { errors.push(e); }
    };
    if (!tested || settings.review_and_test === 'sequential') {
      save({ step: reviewName });
      await check(() => review(round));
      if (tested && !failed.length && !errors.length) { save({ step: `test-${tests + 1}` }); await check(test); }
    } else {
      save({ step: `${reviewName} and test-${tests + 1}` });
      await Promise.all([check(() => review(round)), check(test)]);
    }
    stashLeftovers(at, state, 'checks', log);
    if (tested && !found.test_failures) {
      const since = ' (not tested again since)';
      found.test_failures = state.test_failures.map((f) => (f.endsWith(since) ? f : f + since));
    }
    save(found);
    if (state.suite === 'fail') failed.push('the test suite fails');
    const out = errors.find((e) => e.outOfUsage);
    if (out) throw out;
    if (errors.length) throw new Blocked(errors.map((e) => e.message).join('; '), whatFailed(state));
    if (!failed.length) return;
    tried(`${failed.join(', ')}: ${whatFailed(state)[0]}`);
    do {
      const rounds = state.fix_rounds;
      if (rounds >= settings.max_fix_rounds) {
        throw new Blocked(`${failed.join('; ')}${rounds ? `, after ${rounds} fix round${rounds > 1 ? 's' : ''}` : ''}`, whatFailed(state));
      }
      if (state.level === 'simple' && rounds && state.review_problems.length) escalate(`${reviewName} failed after a fix round`);
    } while (!await fix());
  }
}

const bullets = (lines) => lines.map((l) => `- ${l}`).join('\n') || 'none';
const whatFailed = (state) => [...state.review_problems, ...state.test_failures, ...state.suite_failures];
// What the last checks found, as a fix step and its review get it.
function foundText(state) {
  return `Review problems:\n${bullets(state.review_problems)}\n\nTest failures:\n${bullets([...state.test_failures,
    ...(state.suite_failures.length ? [`AUTOMATED: new failures: ${state.suite_failures.join('; ')}`] : [])])}\n`;
}

// The engine for a step: the role's, or when that is out of usage its fallback. Only the `fallback` setting
// names one, so a step never moves to opus, or any other engine, that the user didn't choose for it.
function engineLeft(settings, state, role, step) {
  const engines = [engineFor(settings, role, state.level)];
  for (;;) {
    const engine = engines[engines.length - 1], out = state.engines_out.find((o) => o.engine === engine);
    if (!out) {
      for (const o of state.engines_out) if (engines.includes(o.engine)) o.next = o.next || engine; // for the report
      return engine;
    }
    const next = (settings.fallback || {})[engine];
    if (!next || engines.includes(next)) throw new OutOfUsage(engines, step, out.why);
    engines.push(next);
  }
}

// A role can have one engine for each level of ticket. Without one for simple tickets, the complex one does.
function engineFor(settings, role, level) {
  const engine = (settings.roles || {})[role];
  const name = engine && typeof engine === 'object' ? engine[level] || engine.complex : engine;
  if (!name) throw new Blocked(`no engine is set for the ${role}`);
  return name;
}

function suiteResult(summary) {
  const code = summary.automated_exit_code;
  return code === 0 ? 'pass' : code === 124 ? 'not run (timed out)' : code === null ? 'not run' : 'fail';
}

// Reads a review's or test's result into the state. Gives what it found, and its name if it failed.
async function readVerdict(state, save, settleSuite, { name, summary, section }) {
  const passed = verdictOf(section) === 'PASS';
  const problems = (lines) => (passed ? [] : lines.length ? lines : [`${name} failed, but didn't say on what`]);
  const failed = passed ? null : `${name} failed`;
  if (name.startsWith('review')) {
    save({ suggestions: [...state.suggestions, ...section('SUGGESTIONS').map(item)] });
    return { failed, found: { review_problems: problems(section('PROBLEMS').map(item)) } };
  }
  const failures = section('FAILED').map(item), automated = section('AUTOMATED')[0];
  const earlier = (line) => item(line).replace(/ \(passed in an earlier round\)$/, '');
  save({ needs_human: [...new Set([...state.needs_human, ...section('NEEDS HUMAN').map(item)])],
    passed: [...new Set([...state.passed, ...section('PASSED').map(earlier)])],
    // A failed test that doesn't say on what leaves everything to test again.
    to_test: passed || failures.length ? failures : state.to_test });
  // The suite may have timed out after the last commit and finished this time. Otherwise it is settled
  // already: the checks commit nothing.
  if (summary.automated_exit_code !== null && !['pass', 'fail'].includes(state.suite)) await settleSuite(summary);
  return { failed, found: { test_failures: problems([...failures, ...(automated ? [`Automated tests: ${automated}`] : [])]) } };
}
const verdictOf = (section) => ((section('VERDICT')[0] || '').match(/^(PASS|FAIL)\b/) || [])[1];
const noVerdict = ({ section }) => (verdictOf(section) ? null : { why: 'ended without a verdict' });

// Undoes what failed tries committed, with one more commit, so that nothing they made is lost. The ticket
// then starts from there.
function startOver(at, state, save, log) {
  stashLeftovers(at, state, 'first try', log);
  if (leftovers(at).length) throw new Blocked("the failed tries left files that git can't put away");
  if (gitOrFail(at.worktree, 'rev-parse', 'HEAD') === state.base) return;
  const undo = gitOrFail(at.worktree, 'commit-tree', `${state.base}^{tree}`, '-p', 'HEAD', '-m', `Undo the first try at #${at.ticket}`);
  gitOrFail(at.worktree, 'reset', '--hard', undo);
  save({ base: undo, commit: null });
  log(`the failed tries' commits are undone by ${undo}`);
}

function leftovers(at) {
  // Without its .git, git would take the folder for a part of the main one, where the user's files are.
  if (!fs.existsSync(path.join(at.worktree, '.git'))) throw new Blocked(`${slashes(at.worktree)} is not a git worktree`);
  return gitOrFail(at.worktree, 'status', '--porcelain', '--untracked-files=all').split('\n')
    .filter(Boolean).map((l) => l.trim().replace(/^\S{1,2}\s+/, '').replace(/^"(.*)"$/, '$1'));
}

// Puts uncommitted files away under a name the report gives, so they never get into a later commit.
function stashLeftovers(at, state, who, log) {
  const files = leftovers(at);
  if (!files.length) return;
  const name = `factory #${at.ticket} ${who} leftovers`;
  let stash, left;
  for (let tries = 0; tries < 5; tries++) { // the stash is shared, so another ticket's runner may be using it
    if (tries) locks.sleep(300);
    stash = git(at.worktree, 'stash', 'push', '--include-untracked', '-m', name);
    left = leftovers(at);
    if (!left.length) break;
  }
  const put = files.filter((f) => !left.includes(f));
  if (put.length) state.problems.push(`Uncommitted files were stashed as "${name}": ${put.join(', ')}`);
  if (left.length) state.problems.push(`Uncommitted files are left in the worktree, as git could not stash them: ${left.join(', ')}`);
  log(`leftovers of ${who}: ${files.join(', ')}${left.length ? `; not stashed: ${lastLines(stash.err, 2)}` : ''}`);
}

// ---------------------------------------------------------------------------------------------
// One step, with run-step.sh.
// ---------------------------------------------------------------------------------------------
let bash = 'bash';
function findBash() {
  if (!WINDOWS) return;
  // Git's own bash, not the one in System32 (WSL). Not Git/bin/bash.exe either: that is a small program
  // that starts this one, so its process id isn't the step's. It does set PATH, which is done here.
  const exec = gitOrFail('.', '--exec-path').split('/'); // <Git>/<ucrt64, mingw64 or usr>/libexec/git-core
  const root = exec.slice(0, -3).join('/'), tools = [`${exec.slice(0, -2).join('/')}/bin`, `${root}/usr/bin`];
  bash = `${root}/usr/bin/bash.exe`;
  if (!fs.existsSync(bash)) throw new Blocked(`Git Bash not found at ${bash}`);
  process.env.PATH = [...new Set(tools)].map((t) => path.win32.normalize(t)).concat(process.env.PATH || []).join(';');
}
function spawnBash(args, options) {
  if (!WINDOWS) return spawn(bash, args, options);
  // Git Bash splits its command line by rules of its own, and expands * and ' in what Node leaves bare.
  const quote = (a) => `"${a.replace(/[\\"]/g, '\\$&')}"`;
  return spawn(bash, args.map(quote), { ...options, argv0: quote(bash), windowsVerbatimArguments: true, windowsHide: true });
}

// takeStep: run a step until it has a usable result. One that fails is run once more, and then it is
// StepFailed. A rate limit is waited out, and an engine out of usage gives way to its fallback; neither
// counts as a failure.
//   resume      the session it goes on in; fresh: its task when that session is gone
//   from        implement and fix steps: the commit they began at
//   unfinished  what is wrong with a result that ended well: null, or { why, ask, usable }, with what to
//               ask the same session. Without ask the step is run again. usable: the result will do if
//               it is no better the second time
//   tries       2, or 1 to leave running it again to the caller
async function takeStep({ roleSetting, task, resume = null, fresh, from, unfinished = () => null, tries = 2, tried, ...rest }) {
  const { at, settings, state, save, name, log } = rest;
  let earlier = null, waits = 0, waitedFor = null;
  for (let used = 1; ;) {
    const engine = engineLeft(settings, state, roleSetting, name);
    if (engine !== waitedFor) [waits, waitedFor] = [0, engine];
    const result = await runStep({ ...rest, engine, resume, task: task + (from && !resume ? cutOff(at, from) : '') });
    let why, ask = null;
    if (earlier) { // a worker asked to finish may leave out what it said before
      const now = result.section, before = earlier;
      result.section = (heading) => (now(heading).length ? now(heading) : before(heading));
    }
    if (result.status === 'rate_limited' && waits < settings.rate_limit_retries) {
      waits++;
      log(`${name}: ${engine} is rate limited; trying again in ${settings.rate_limit_wait_seconds}s`);
      await new Promise((resolve) => { setTimeout(resolve, settings.rate_limit_wait_seconds * 1000); });
      continue;
    }
    if (['rate_limited', 'out_of_usage'].includes(result.status)) {
      if (!state.engines_out.some((o) => o.engine === engine)) {
        save({ engines_out: [...state.engines_out, { engine, step: name, why: result.why, next: null }] });
        log(`${engine} is out of usage: ${result.why}`);
      }
      continue;
    }
    if (result.status === 'ok') {
      const wrong = unfinished(result);
      if (!wrong) return result;
      if (wrong.usable && used >= tries) {
        save({ problems: [...state.problems, `${name} ${wrong.why}, so the branch's last commit was taken.`] });
        return result;
      }
      ({ why, ask } = wrong);
    } else if (resume && result.lostSession) {
      log(`${name}: session ${resume} is gone, so it starts a fresh one`);
      [task, resume] = [fresh, null];
      continue;
    } else why = `ended as ${result.status}${result.why ? `: ${result.why}` : ''}`;
    if (used++ >= tries) throw new StepFailed(`${name} ${why}`, result.status === 'ok');
    const session = result.summary.session_id;
    if (ask && session) [fresh, task, resume, earlier] = [fresh || task, ask, session, result.section];
    tried(`${name} ${why}. ${ask && session ? 'Asked to finish.' : 'Run again.'}`);
  }
}
// For a fresh session that takes over a step: what an earlier try left in the worktree.
function cutOff(at, from) {
  if (gitOrFail(at.worktree, 'rev-parse', 'HEAD') === from && !leftovers(at).length) return '';
  return '\n\nAn earlier try at this step was cut off. What it did is still here, and is this step\'s own work: its commits\n' +
    `(\`git log ${from}..HEAD\`) and its uncommitted files (\`git status\`). Check them, keep what is right, and finish the rest.\n`;
}

async function runStep({ at, settings, state, save, lock, log, name, role, engine, task, extra, resume }) {
  const file = (ending) => path.join(at.folder, `${name}.${ending}`);
  fs.writeFileSync(file('task.md'), task);
  locks.remove(file('summary.json'));
  const args = [path.join(__dirname, 'run-step.sh'), '--ticket', String(at.ticket), '--step', name, '--role', role,
    '--engine', engine, '--task', file('task.md'), '--runs-dir', at.runs].map(slashes);
  const turns = (settings.max_turns || {})[role], minutes = (settings.timeout_minutes || {})[role];
  if (turns) args.push('--max-turns', String(turns));
  if (minutes) args.push('--timeout', `${minutes}m`);
  if (settings.max_budget_usd) args.push('--max-budget', String(settings.max_budget_usd));
  for (const rule of (settings.allow || {})[role === 'fix' ? 'implement' : role] || []) args.push('--allow', rule);
  if (resume) args.push('--resume', resume);
  args.push(...extra);

  log(`${name} on ${engine}`);
  const output = fs.openSync(file('runner.txt'), 'w');
  let ended;
  try {
    const child = spawnBash(args, { cwd: at.worktree, stdio: ['ignore', output, output] });
    ended = new Promise((resolve, reject) => { child.on('exit', resolve); child.on('error', reject); });
    ended.catch(() => {}); // it is awaited below
    if (child.pid) lock.addStep(name, child.pid);
  } finally { fs.closeSync(output); }
  const code = await ended;
  lock.removeStep(name);

  const summary = readJson(file('summary.json'));
  const entry = { step: name, engine, status: summary ? summary.status : 'not started' };
  if (summary) for (const key of ['session_id', 'cost_usd', 'elapsed_s']) entry[key] = summary[key];
  save({ steps: [...state.steps, entry] });
  log(`${name}: ${entry.status}`);
  if (!summary) throw new Blocked(`${name} did not run (exit code ${code}): ${lastLines(readText(file('runner.txt')), 3)}`);
  const last = (summary.result_file && readJson(file('result.json'))) || {};
  const errors = [readText(file('stderr.txt')), ...(Array.isArray(last.errors) ? last.errors : [])].join('\n');
  return { name, engine, summary, status: summary.ok ? 'ok' : summary.status, section: sections(String(last.result || '')),
    answer: last.structured_output, lostSession: /no conversation found/i.test(errors),
    why: summary.ok ? '' : lastLines(errors, 3) || lastLines(String(last.result || ''), 3) };
}

// ---------------------------------------------------------------------------------------------
// The report: under one screen, so long lists and lines are cut, with where to read the rest.
// ---------------------------------------------------------------------------------------------
function reportText(at, state) {
  const cut = (text, length = 220) => { const t = text.replace(/\s+/g, ' ').trim(); return t.length > length ? `${t.slice(0, length - 1)}…` : t; };
  const list = (lines, most) => [...lines.slice(0, most).map((l) => `- ${cut(l)}`),
    ...(lines.length > most ? [`- … and ${lines.length - most} more, in ${slashes(at.state)}`] : [])];
  const isDone = state.status === 'done', isOut = state.status === 'out_of_usage';
  const switched = state.engines_out.filter((o) => o.next).map((o) => `${o.engine} ran out of usage in ${o.step}; ${o.next} took over.`);
  const checks = state.tested ? state.needs_human : state.what_to_test;
  const problems = [...state.problems];
  if (isDone && !/^(pass|not run \(no test command\))$/.test(state.suite)) problems.push(`The test suite: ${state.suite}`);
  if (state.suite === 'pass' && state.suite_old_failures.length) {
    problems.push(`The test suite still fails, as before this ticket: ${state.suite_old_failures.join('; ')}`);
  }
  problems.push(...state.notes.map((n) => `From the implementer: ${n}`));
  return [
    cut(`# #${state.ticket} ${state.title}: ${isOut ? 'out of usage' : state.status}`, 120), '',
    ...(isDone ? [] : [`${isOut ? 'Out of usage' : 'Blocked'}: ${cut(state.reason, 600)}`, '']),
    ...(isOut ? ["The ticket isn't blocked. What it has so far is kept, and it can go on once there is usage again.", ''] : []),
    ...(state.warning ? [`Warning: ${state.warning}`, ''] : []),
    `Commit: ${state.commit || 'none'} on ${state.branch}, from ${state.work_branch}. Not merged or pushed.`, '',
    ...(switched.length ? [cut(switched.join(' ')), ''] : []),
    '## What now works', '',
    ...(isDone ? [cut(state.summary.join(' '), 600) || 'The implementer gave no summary.']
      : [`Nothing to rely on yet: the ticket is ${isOut ? 'not finished' : 'blocked'}.`]), '',
    '## Checks for you', '',
    ...(isDone && !state.tested ? ['Reviewed, but nobody has tried it out yet.'] : []),
    ...(!isDone ? ['None until it is finished.'] : checks.length ? list(checks, 7) : ['None.']), '',
    '## Problems left', '',
    ...(problems.length ? list(problems, 8) : ['None.']), '',
    ...(!isDone && state.tried.length ? ['## What was tried', '', ...list(state.tried, 6), ''] : []),
    `Worktree: ${state.worktree}`,
    `Details: ${slashes(at.folder)}/`, ''].join('\n');
}

// ---------------------------------------------------------------------------------------------
const [command, number, answerFile] = process.argv.slice(2);
const ticket = /^[1-9]\d*$/.test(number || '') ? Number(number) : 0;
if (command === 'start' && ticket && process.argv.length === 4) {
  const answer = start(ticket);
  process.stdout.write(JSON.stringify(answer) + '\n');
  if (answer.warning) process.stderr.write(`Warning: ${answer.warning}\n`);
  if (!answer.ok) {
    process.stderr.write([`Not started: ${answer.problem}`, ...(answer.how_to_clear.length ? ['To clear it:'] : []),
      ...answer.how_to_clear.map((s, i) => `  ${i + 1}. ${s}`), ''].join('\n'));
  }
  process.exitCode = answer.ok ? 0 : 1;
} else if (command === '_run' && ticket && answerFile) {
  delete process.env.FACTORY_WATCH;
  const at = places(process.cwd(), ticket);
  let answered = false;
  const answer = (a) => { answered = true; locks.writeWhole(answerFile, withoutSecrets(JSON.stringify(a)) + '\n'); };
  work(at, answer, outliveWarning(`${answerFile}.job`)).catch((e) => {
    fs.appendFileSync(at.log, withoutSecrets(`${new Date().toISOString()} ${e.stack}\n`));
    if (!answered) answer({ ok: false, ticket, refused: 'setup', problem: e.message, how_to_clear: [] });
    process.exitCode = 1;
  });
} else {
  const lines = fs.readFileSync(__filename, 'utf8').split('\n').slice(1);
  process.stderr.write(lines.slice(0, lines.findIndex((l) => !l.startsWith('//'))).map((l) => l.replace(/^\/\/ ?/, '')).join('\n') + '\n');
  process.exitCode = 2;
}
