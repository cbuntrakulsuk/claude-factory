// common.js: what the ticket runner and the scheduler both need: running programs and git, a ticket's
// files, settings, and starting a process that outlives its session.
'use strict';
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawn, spawnSync, execFile } = require('child_process');
const { promisify } = require('util');
const locks = require('./process-lock.js');
const execFileP = promisify(execFile);

const WINDOWS = process.platform === 'win32';
const slashes = (p) => p.replace(/\\/g, '/');
const plugin = path.resolve(__dirname, '..');

function run(command, args, { raw = false, ...options } = {}) {
  const r = spawnSync(command, args, { encoding: 'utf8', windowsHide: true, maxBuffer: 1 << 26, ...options });
  const out = r.stdout || '';
  return { ok: r.status === 0, out: raw ? out : out.trim(), err: (r.error ? r.error.message : r.stderr || '').trim() };
}
const git = (folder, ...args) => run('git', ['-C', folder, ...args]);
// gh without blocking the event loop: the scheduler asks while runners work.
async function ghAsync(main, ...args) {
  const bin = process.env.FACTORY_GH_BIN || 'gh';
  const options = { cwd: main, timeout: 15000, windowsHide: true, maxBuffer: 1 << 26 };
  try {
    const r = await (bin.endsWith('.js') ? execFileP(process.execPath, [bin, ...args], options) : execFileP(bin, args, options));
    return r.stdout.trim();
  } catch (e) {
    throw new Error(lastLines(e.stderr || e.stdout || e.code?.toString() || 'gh timed out', 2));
  }
}
function gitOrFail(folder, ...args) {
  const r = git(folder, ...args);
  if (!r.ok) throw new Error(`git ${args.slice(0, 2).join(' ')} failed: ${lastLines(r.err, 3)}`);
  return r.out;
}
function lastLines(text, n) { return text.split(/\r?\n/).filter((l) => l.trim()).slice(-n).join(' / '); }
// git's worktrees, the main folder first: { path, branch, bare }, with branch undefined when detached.
function worktrees(main) {
  return gitOrFail(main, 'worktree', 'list', '--porcelain').split(/\n\n+/).map((block) => ({
    path: (/^worktree (.*)$/m.exec(block) || [])[1], branch: (/^branch refs\/heads\/(.*)$/m.exec(block) || [])[1],
    bare: /^bare$/m.test(block) }));
}
const real = (p) => { try { p = fs.realpathSync.native(p); } catch { /* gone */ } return WINDOWS ? slashes(p).toLowerCase() : p; };
const samePath = (a, b) => real(a) === real(b);
function readText(file) { try { return locks.patiently(() => fs.readFileSync(file, 'utf8')).replace(/^\uFEFF/, ''); } catch { return ''; } }
function readJson(file) { try { return JSON.parse(readText(file)); } catch { return null; } }

function places(main, ticket) {
  const runs = path.join(main, '.factory', 'runs'), folder = path.join(runs, String(ticket));
  return { main, ticket, runs, folder, branch: `factory/${ticket}`,
    worktree: path.join(main, '.factory', 'worktrees', String(ticket)),
    directions: path.join(folder, 'directions.md'), state: path.join(folder, 'state.json'), report: path.join(folder, 'report.md'),
    gate: path.join(folder, 'merge-gate'), lock: path.join(folder, 'runner.lock'), log: path.join(folder, 'runner.log') };
}

// A folder git never shows, in a project whose .factory/.gitignore doesn't name it too.
function ignoredFolder(folder) {
  fs.mkdirSync(folder, { recursive: true });
  const ignore = path.join(folder, '.gitignore');
  if (!fs.existsSync(ignore)) fs.writeFileSync(ignore, '*\n');
}

// How often a play-test fix is tried for the same problem (see ticket-runner.js).
const MAX_PLAY_FIXES = 2;

class Blocked extends Error {
  constructor(reason, problems = []) { super(reason); this.problems = problems; }
}

// Whatever a tool printed may end up in a reason, so values of the environment's keys are taken out.
const secrets = Object.entries(process.env)
  .filter(([name, value]) => /KEY|TOKEN|SECRET|PASSWORD|CREDENTIAL/i.test(name) && value.length >= 8).map(([, value]) => value);
const withoutSecrets = (text) => secrets.reduce((t, s) => t.split(s).join('***'), text);

// ---------------------------------------------------------------------------------------------
// Processes that go on when the session that started them closes.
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

// The project's main folder, which the caller is in: { main } or { problem }.
function mainFolder(what) {
  const root = run('git', ['rev-parse', '--show-toplevel']);
  if (!root.ok) return { problem: 'not inside a git repository' };
  const main = path.resolve(root.out);
  if (/\/\.factory\/worktrees\/[^/]+$/.test(slashes(main))) {
    return { problem: `this is a ticket's worktree; ${what} from the main folder` };
  }
  for (const name of ['config.json', 'project.md']) {
    if (!fs.existsSync(path.join(main, '.factory', name))) return { problem: `.factory/${name} is missing; run /factory:setup first` };
  }
  return { main };
}

// Whether some process has this id: quick to find out, but it may be another one by now.
function idInUse(pid) { try { process.kill(pid, 0); return true; } catch (e) { return e.code !== 'ESRCH'; } }

// Starts a script detached and passes on its answer. It is called with args and then the file to answer
// in, which it must write once (see answerer). One that hasn't answered in time has its pid in the answer. folder: where that file goes; what: its name in a problem.
function launch(script, args, { folder, what, log }) {
  const notStarted = (problem, stillStarting = null) => ({ ok: false, refused: 'setup', problem, how_to_clear: [],
    ...(stillStarting ? { pid: stillStarting } : {}) });
  const answerFile = path.join(folder, `start-${process.pid}-${Date.now()}.json`);
  let pid;
  try { pid = startDetached([path.resolve(script), ...args, answerFile], `${answerFile}.job`); } catch (e) {
    locks.remove(`${answerFile}.job`);
    return notStarted(`the ${what} could not be started: ${e.message}`);
  }
  for (const deadline = Date.now() + 90000; Date.now() < deadline; locks.sleep(100)) {
    const ended = !idInUse(pid);
    const answer = readJson(answerFile);
    if (answer) { locks.remove(answerFile); return answer; }
    if (ended) return notStarted(`the ${what} (process ${pid}) ended before it answered; see ${slashes(log)}`);
  }
  return notStarted(`the ${what} (process ${pid}) has not answered yet; see ${slashes(log)} before starting it again`, pid);
}

// In the launched process: the function that answers, with whether it did in .done.
function answerer(answerFile) {
  const answer = (a) => { answer.done = true; locks.writeWhole(answerFile, withoutSecrets(JSON.stringify(a)) + '\n'); };
  answer.done = false;
  return answer;
}

// Windows may refuse to start a process outside the job its caller is in (see start-detached.ps1).
function outliveWarning(note, what) {
  if (!WINDOWS) return null;
  const where = readText(note).trim();
  locks.remove(note);
  return where === 'outside' ? null
    : `Windows did not let this ${what} start outside the job its session runs in. Closing that session or its window may end the ${what}.`;
}

// Prints a launcher's answer: JSON on stdout, and what the user should read on stderr.
function printAnswer(answer, failed) {
  process.stdout.write(JSON.stringify(answer) + '\n');
  if (answer.warning) process.stderr.write(`Warning: ${answer.warning}\n`);
  if (!answer.ok) {
    process.stderr.write([`${failed}: ${answer.problem}`, ...(answer.how_to_clear.length ? ['To clear it:'] : []),
      ...answer.how_to_clear.map((s, i) => `  ${i + 1}. ${s}`), ''].join('\n'));
  }
  process.exitCode = answer.ok ? 0 : 1;
}
// Prints the comment at the top of a script as its help.
function printUsage(script) {
  const lines = fs.readFileSync(script, 'utf8').split('\n').slice(1);
  process.stderr.write(lines.slice(0, lines.findIndex((l) => !l.startsWith('//'))).map((l) => l.replace(/^\/\/ ?/, '')).join('\n') + '\n');
  process.exitCode = 2;
}

// ---------------------------------------------------------------------------------------------
// Settings: the plugin's, then the user's, then the project's. Objects merge key by key.
// ---------------------------------------------------------------------------------------------
function loadSettings(main, overrides = {}) {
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
  if (overrides.mode) settings.mode = overrides.mode;
  if (overrides.roles) settings.roles = { ...settings.roles, ...overrides.roles };
  if (overrides.fallback_engine) settings.fallback_engine = overrides.fallback_engine;
  if (typeof overrides.watch === 'boolean') settings.watch = overrides.watch;
  if (!['full', 'light', 'auto'].includes(settings.mode)) throw new Error(`the setting mode must be full, light or auto, not ${settings.mode}`);
  return settings;
}

function commandSettings(main, id) {
  const board = id && readJson(path.join(main, '.factory', 'runs', 'status', 'board.json'));
  return loadSettings(main, board?.commands?.find(c => c.id === id)?.options);
}

// ---------------------------------------------------------------------------------------------
// What a step or a suite leaves uncommitted in a ticket's worktree.
// ---------------------------------------------------------------------------------------------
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

// The worker can commit before it returns a result. Only a completed review releases that commit.
function needsMergeReview(at, merge) {
  if (!merge || !['checking', 'blocked', 'out_of_usage'].includes(merge.status)) return false;
  if (merge.review_pending) return true;
  if (merge.fix_pending) {
    // An interrupted initial resolution may have been aborted by mergeTicket.
    // Let it bring the work branch back in before asking for a resolution.
    if (merge.kind === 'conflict' && merge.fix_base === gitOrFail(at.worktree, 'rev-parse', 'HEAD')) {
      return git(at.worktree, 'rev-parse', '--verify', '--quiet', 'MERGE_HEAD').ok;
    }
    return true;
  }
  const base = merge.attempt_from || merge.fix_base;
  return !!(base && gitOrFail(at.worktree, 'rev-parse', 'HEAD') !== base);
}

// ---------------------------------------------------------------------------------------------
// Bash, for run-step.sh.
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

module.exports = { WINDOWS, MAX_PLAY_FIXES, Blocked, slashes, run, git, ghAsync, gitOrFail, lastLines, worktrees, samePath, readText, readJson, places,
  ignoredFolder, withoutSecrets, mainFolder, idInUse, startDetached, launch, answerer, outliveWarning, printAnswer, printUsage, loadSettings, commandSettings, leftovers, stashLeftovers,
  needsMergeReview, findBash, spawnBash };
