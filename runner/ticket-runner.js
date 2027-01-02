#!/usr/bin/env node
// ticket-runner.js: take one ticket from its issue to a short report, in the background.
//
// Usage (from the project's main folder):
//   node ticket-runner.js start <ticket> [--branch <work branch>] [--base <commit>]
//   node ticket-runner.js merge-fix <ticket> failures <step> <work commit>     (for the scheduler, see below)
//   node ticket-runner.js merge-fix <ticket> conflict <work commit>            (for the scheduler, see below)
//
// It starts the runner, a process of its own that goes on when the session that started it closes, and
// prints one JSON line once the runner has the ticket:
//   {"ok":true,"ticket":12,"pid":...,"branch":...,"worktree":...,"state":...,"report":...,"warning":null}
//   {"ok":false,"refused":"lock|branch|worktree|setup","problem":"...","how_to_clear":["..."]}
// A refusal changes nothing, and is also explained as plain text on stderr. Exit codes: 0 started,
// 1 refused or not started, 2 bad usage.
//
// The runner works on branch factory/<ticket>, in the git worktree .factory/worktrees/<ticket>, made from
// the work branch: --branch, or else the one the main folder is on. --base starts it from that commit of
// the work branch instead of its current tip (so two runners started together see the same base).
// Before the implement step it copies
// the files in worktree_copy, runs worktree_setup (blocking with its output if that fails or times out)
// and gives the worktree its own FACTORY_PORT, kept in state.json and passed to every step and suite. It
// runs implement, then review and test
// (settings: mode, review_and_test), each with run-step.sh, which also ends a step's processes. What a script can't decide
// it asks the `runner` engine (see judgments.js). It never asks the user anything:
//   - What the checks find goes into a fix step, and then into a check of what was fixed (max_fix_rounds).
//   - A step that fails is run once more. A simple ticket can move to the complex engines, once.
//   - A rate limit is waited out. An engine out of usage gives way to its `fallback`, and is recorded for
//     the project's other runners (see engine-usage.js), which switch on their next step.
//   - Files a step leaves uncommitted are stashed, and named in the report.
// What the user said about the ticket (directions.md, see directions.js) goes to every step, and to
// the judgments of the ticket's level and whether to test it. One that comes during or after the implement
// step gets a fix step of its own (fix-directions-<n>), which isn't a fix round, or joins the next round.
// It ends as done, as blocked, or as out_of_usage when no fallback is left, which can go on later. It only
// reads from GitHub, and never merges or removes its worktree or branch.
//
// start --new-directions: the scheduler found directions that came after a done ticket's checks passed. The
// runner goes on in the ticket's worktree with a fix step for them and the usual checks, and is done again.
//
// start --play-fix <attempts>: the ticket was merged, and the user said that it isn't right or wants it changed.
// What they said (the directions that aren't in the merged work) is the problem to fix, in a new worktree made
// from the work branch. Instead of implementing, the runner runs a fix step (fix-play-<n>) and a review of only
// the fix's own commits; the user tries the result. The first attempt goes on in the implementer's session if
// that can still be found from the worktree, which has the same path, else it starts fresh. When an attempt
// doesn't pass, the next one uses the fixer, when one is set. <attempts> is how many were made at the same
// problem before; after MAX_PLAY_FIXES the ticket is blocked, and its report says what was tried. They don't
// count as fix rounds. The files of the earlier run are kept in run-<n>/, and an old ticket branch that has
// commits the work branch doesn't is renamed to kept/<ticket>-<commit>.
//
// merge-fix: the scheduler hit a problem merging the work branch into a done ticket's branch, in the
// ticket's worktree. failures: the suite failed there after the merge; <step> is that run of it
// (run-step.sh --role suite). conflict: the merge stopped on conflicts, which are left in progress.
// The runner says which failures are new, fixes a conflict or new failures with a fix step, has the fix
// reviewed, and records the result in state.json's `merge`: { kind, step, commit, status, files,
// suite_failures, suite_old_failures, suite_reason, problems, reason, out_of_usage, conflict_base,
// merge_commit }, with status checking, then clean (nothing new), fixed (ready to merge again), blocked or
// out_of_usage. Tries are counted in state.merge_tries, not max_fix_rounds; after two failed tries the
// ticket is blocked. The fix review covers only the fix's own commits and, for a conflict, how the
// conflict was resolved. It starts and answers like `start`; the result is there once runner.lock is gone.
//
// Writes, under .factory/runs/<ticket>/, beside each step's own files (see run-step.sh):
//   state.json         where the ticket is; replaced whole after every step
//   report.md          the result, under one screen
//   runner.lock        the live runner and its steps (see process-lock.js); removed at the end
//   runner.log         what the runner did
//   <step>.runner.txt  what run-step.sh printed
//   run-<n>/           all of this from before a play-test fix, oldest first
//
// Environment: as run-step.sh, plus FACTORY_GH_BIN, which replaces the gh command (a .js file is run with
// node; the tests use it). The runner and its steps get the environment `start` was called with. Keys in
// it are never written to a file, the log or a command line. Steps never open a window (FACTORY_WATCH
// is ignored).

'use strict';
const fs = require('fs');
const path = require('path');
const locks = require('./process-lock.js');
const judgments = require('./judgments.js');
const engineUsage = require('./engine-usage.js');
const { reportText } = require('./report.js');
const directions = require('./directions.js');
const { claimPort, portEnv, copyIgnored, runWorktreeSetup } = require('./worktree-prep.js');
const { WINDOWS, MAX_PLAY_FIXES, Blocked, slashes, run, git, gitOrFail, lastLines, worktrees, samePath, readText, readJson, places, ignoredFolder, withoutSecrets,
  mainFolder, launch, answerer, outliveWarning, printAnswer, printUsage, commandSettings, leftovers, stashLeftovers,
  needsMergeReview, findBash, spawnBash } = require('./common.js');

// ---------------------------------------------------------------------------------------------
// start: launch the runner and pass on its answer.
// ---------------------------------------------------------------------------------------------
function start(ticket, ...job) {
  const { main, problem } = mainFolder('start tickets');
  if (problem) return { ok: false, refused: 'setup', problem, how_to_clear: [] };
  const at = places(main, ticket);
  process.chdir(main);
  ignoredFolder(at.runs);
  fs.mkdirSync(at.folder, { recursive: true });
  return launch(__filename, ['_run', String(ticket), ...job], { folder: at.folder, what: 'runner', log: at.log });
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
  const tree = worktrees(at.main).find((t) => t.path && (t.branch === at.branch || samePath(t.path, at.worktree)));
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
  if (hasFolder && !(tree && samePath(tree.path, at.worktree))) {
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

function logTo(file) {
  const log = (line) => fs.appendFileSync(file, withoutSecrets(`${new Date().toISOString()} ${line}\n`));
  process.on('uncaughtException', (e) => { log(`crashed: ${e.stack}`); process.exit(1); });
  return log;
}
// save: change the state and replace its file.
const saver = (at, state) => (changes) => {
  Object.assign(state, changes, { updated: new Date().toISOString() });
  locks.writeWhole(at.state, withoutSecrets(JSON.stringify(state, null, 2)) + '\n');
};

// A play-test fix needs the folder of its worktree. An old ticket branch isn't in its way.
function playFixRefusal(at) {
  const inUse = fs.existsSync(at.worktree) || worktrees(at.main).some((t) => t.path && samePath(t.path, at.worktree));
  return inUse ? leftoverRefusal(at) : null;
}

// Moves the files of the ticket's last run to run-<n>/. Its state goes last, so that one that was cut off goes
// on in the same folder. The merge gate stays until the new run removes it: it says whether that run was merged.
function keepRun(at) {
  const stays = (name) => /^(run-\d+$|start-|runner\.lock|runner\.log$|\.gitignore$)/.test(name) || [at.directions, at.gate].some((file) => name === path.basename(file));
  const names = fs.readdirSync(at.folder).filter((name) => !stays(name));
  if (!names.length) return;
  const last = path.basename(at.state), folder = (n) => path.join(at.folder, `run-${n}`);
  let n = 1;
  while (fs.existsSync(folder(n)) && (!names.includes(last) || fs.existsSync(path.join(folder(n), last)))) n++;
  fs.mkdirSync(folder(n), { recursive: true });
  for (const name of names.sort((a, b) => (a === last) - (b === last))) {
    locks.patiently(() => fs.renameSync(path.join(at.folder, name), path.join(folder(n), name)));
  }
}

// What a play-test fix starts with, from the state of the ticket's last run. attempts: those at this problem so far.
function playState(at, attempts) {
  const last = readJson(at.state) || {}, before = directions.merged(at, readJson(at.state));
  const merged = !last.play || readText(at.gate).trim() === 'merged';
  const said = directions.readDirections(at).map((d) => d.id);
  const again = attempts ? last.play?.reports || [] : [];
  return { level: last.level || null, level_reason: last.level_reason || null, implement_session: last.implement_session || null,
    implemented_step: last.implemented_step || 'implement', directions_applied: before, tested: false,
    test_reason: 'the user tries a play-test fix',
    tried: attempts ? [...(last.tried || []), ...(merged ? ['That fix was merged, and you said it is still wrong.'] : [])] : [],
    play: { attempts, first: attempts, before, reports: said.filter((id) => again.includes(id) || !before.includes(id)),
      last_try: attempts && last.base && last.commit ? `${last.base}..${last.commit}` : null } };
}

async function work(at, { branch, base: baseOverride, command, resume, redirect, watch, rerun, playFix }, answer, warning) {
  const log = logTo(at.log);
  const refuse = (refusal) => {
    log(`refused: ${refusal.problem}`);
    answer({ ok: false, ticket: at.ticket, ...refusal });
  };

  const got = locks.acquire(at.lock);
  if (!got.lock) return refuse(lockRefusal(at, got));
  const lock = got.lock;
  try {
    const previous = resume ? readJson(at.state) : null;
    let settings, workBranch, base, play = null;
    try {
      if (resume) {
        // A done ticket that is queued again for its merge belongs to another command then.
        if (previous?.status !== (redirect ? 'done' : 'out_of_usage') || previous.ticket !== at.ticket ||
            (!redirect && previous.command && previous.command !== command) ||
            git(at.worktree, 'symbolic-ref', '--short', '-q', 'HEAD').out !== at.branch ||
            !git(at.worktree, 'merge-base', '--is-ancestor', previous.base, 'HEAD').ok) {
          const left = leftoverRefusal(at);
          return refuse({ refused: 'setup', problem: 'the saved runner state and worktree could not be verified for resume',
            how_to_clear: left ? left.how_to_clear : ['Queue the ticket again to start it from the beginning'] });
        }
      }
      settings = commandSettings(at.main, command);
      workBranch = branch || git(at.main, 'symbolic-ref', '--short', '-q', 'HEAD').out;
      if (!workBranch) throw new Error('the main folder is not on a branch; switch to the work branch first');
      if (baseOverride) {
        base = git(at.main, 'rev-parse', '--verify', '--quiet', `${baseOverride}^{commit}`).out;
        if (!base) throw new Error(`there is no commit ${baseOverride} to start from`);
      } else {
        base = git(at.main, 'rev-parse', '--verify', '--quiet', `refs/heads/${workBranch}^{commit}`).out;
        if (!base) throw new Error(`there is no branch ${workBranch} with a commit`);
      }
      if (!resume) {
        const leftover = playFix == null ? leftoverRefusal(at) : playFixRefusal(at);
        const branchOnly = leftover?.refused === 'branch' && rerun &&
          git(at.main, 'merge-base', '--is-ancestor', `refs/heads/${at.branch}`, base).ok;
        if (leftover && !branchOnly) return refuse(leftover);
        if (playFix != null) {
          play = playState(at, playFix);
          if (!play.play.reports.length) throw new Error('there is nothing to fix: the user said nothing new about this ticket');
          keepRun(at);
        }
      }
    } catch (e) { return refuse({ refused: 'setup', problem: e.message, how_to_clear: [] }); }

    // What was still open when the last run stopped is checked again, so only its lasting problems are kept.
    if (previous?.lasting_problems) {
      previous.problems = previous.lasting_problems;
      delete previous.lasting_problems;
    }
    const state = previous || { version: 1, ticket: at.ticket, title: '', status: 'running', step: 'prepare', warning,
      work_branch: workBranch, base, branch: at.branch, worktree: slashes(at.worktree), port: null, commit: null,
      mode: settings.mode, level: null, level_reason: null, escalated: false, tested: null, test_reason: null,
      suite: null, suite_failures: [], suite_old_failures: [], suite_reason: null, steps: [], summary: [], what_to_test: [], needs_human: [],
      implement_session: null, fix_rounds: 0, fix_base: null, fix_problems: null, directions_applied: [], directions_given: {}, direction_fixes: 0, to_test: [], passed: [], review_problems: [], test_failures: [],
      tried: [], engines_out: [], out_of_usage: null, merge: null, merge_tries: 0, notes: [], suggestions: [], problems: [], reason: null, pid: process.pid, started: new Date().toISOString(), ...play };
    if (!state.directions_applied) { // a state from before directions could be given during a run
      Object.assign(state, { direction_fixes: 0, directions_applied: state.implemented_step ? directions.readDirections(at).map((d) => d.id) : [] });
    }
    const save = saver(at, state);
    locks.remove(at.report);
    if (!resume) locks.remove(at.gate); // an earlier run's
    // Its merge starts over after this, with tries of its own, and so do its fix rounds. A repair of the merge
    // that no review has passed yet is still to be reviewed then.
    if (redirect) {
      if (state.play) state.play.attempts_before = state.play.attempts;
      Object.assign(state, { fix_rounds_before: state.fix_rounds, step: 'directions' },
        needsMergeReview(at, state.merge) ? {} : { merge: null, merge_tries: 0 });
    }
    save({ ...(state.mode !== settings.mode && !state.play ? { tested: null } : {}),
      command, watching: watch, mode: settings.mode, status: 'running', pid: process.pid,
      reason: null, finished: null, out_of_usage: null });
    log(`started as process ${process.pid}, from ${workBranch} at ${base}`);
    if (state.warning) log(`warning: ${state.warning}`);
    answer({ ok: true, ticket: at.ticket, pid: process.pid, branch: at.branch, worktree: state.worktree,
      state: slashes(at.state), report: slashes(at.report), warning: state.warning });

    let end = { status: 'done' };
    try { await takeThrough(at, settings, state, save, lock, log, { resume, rerun }); } catch (e) {
      if (e.outOfUsage) {
        end = { status: 'out_of_usage', reason: e.message, out_of_usage: e.outOfUsage };
        const open = whatFailed(state);
        try {
          const files = leftovers(at);
          if (files.length) open.push(`Uncommitted files of the step that was cut off are still in the worktree: ${files.join(', ')}`);
        } catch { /* there is no worktree */ }
        end.lasting_problems = state.problems;
        end.problems = [...open, ...state.problems];
      } else {
        if (!(e instanceof Blocked)) log(e.stack);
        try { stashLeftovers(at, state, 'blocked', log); } catch { /* there is no worktree */ }
        let late = 0;
        try { late = state.implemented_step ? directions.pending(at, state).filter((d) => !state.play?.reports.includes(d.id)).length : 0; } catch { /* that is the reason */ }
        end = { status: 'blocked', reason: e.message, problems: [...(e.problems || []),
          ...(late ? [`${late} of your directions came too late to be applied. Saved in ${slashes(at.directions)}.`] : []), ...state.problems] };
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

const MAX_MERGE_TRIES = 2;

// What is wrong with the result of an implement or fix step that began at the commit `from`: null, or why
// it isn't finished and what to ask its worker.
// mayBeNone: changing nothing is an answer too, such as to a direction that is followed already, when the
// worker says so by naming the last commit.
function uncommittedIn(at, save, mayBeNone = false) {
  const head = () => gitOrFail(at.worktree, 'rev-parse', 'HEAD');
  return (from) => (result) => {
    const now = head(), on = git(at.worktree, 'symbolic-ref', '--short', '-q', 'HEAD').out;
    const said = (/\b[0-9a-f]{7,40}\b/.exec(result.section('COMMIT')[0] || '') || [])[0];
    if (on !== at.branch) throw new Blocked(`${result.name} left the worktree on ${on || 'no branch'} instead of ${at.branch}`);
    const named = !!said && now.startsWith(said);
    if (now === from && mayBeNone && named && !leftovers(at).length) return null;
    if (now === from && mayBeNone) return { why: 'ended without a commit', ask: 'You ended without committing. Finish the work and commit it, then end with the\n' +
      `final message. If nothing has to change, end with the whole final message again, with COMMIT: ${now}\n` };
    if (now === from) return { why: 'ended without a commit', ask: 'You ended without committing. Finish and commit the ticket, then end with the final message.\n' };
    save({ commit: now });
    return named ? null : { why: `reported ${said ? `commit ${said}` : 'no commit'}, but the branch is at ${now}`, usable: true,
      ask: `Your final message's COMMIT line doesn't name this branch's last commit, ${now}. Commit anything of yours that isn't yet, then ` +
        'end with the whole final message again (SUMMARY / WHAT TO TEST / NOTES / COMMIT).\n' };
  };
}
// For a fix step that finishes a merge: also check that the merge is concluded, not left in progress.
function finishMerge(at, uncommitted, from) {
  return (result) => {
    const wrong = uncommitted(from)(result);
    if (wrong) return wrong;
    if (git(at.worktree, 'rev-parse', '--verify', '--quiet', 'MERGE_HEAD').ok) {
      return { why: 'left the merge unfinished', ask: 'The merge is not finished. Resolve the remaining conflicts, ' +
        'stage them with git add, then finish the merge with git commit --no-edit and end with the whole final message again.\n' };
    }
    return null;
  };
}
const unmergedFiles = (at) => gitOrFail(at.worktree, 'diff', '--name-only', '-z', '--diff-filter=U').split('\0').filter(Boolean);

function resolutionCommit(at, base, work) {
  const first = gitOrFail(at.worktree, 'rev-list', '--first-parent', '--reverse', base + '..HEAD').split('\n')[0];
  if (!first || gitOrFail(at.worktree, 'show', '-s', '--format=%P', first) !== base + ' ' + work) {
    throw new Blocked('could not verify the conflict resolution against the ticket and work branch parents');
  }
  return first;
}

// Check additions in the committed tree, leaving existing marker examples alone.
function markerProblems(at, base, files = []) {
  const diff = gitOrFail(at.worktree, '--literal-pathspecs', 'diff', '--no-color', '--no-ext-diff', '--no-textconv',
    '-U0', base, 'HEAD', '--', ...files);
  const problems = new Set();
  let file;
  for (const line of diff.split('\n')) {
    if (line.startsWith('+++ ')) file = line.slice(4);
    if (/^\+(?:<{7,}|={7,}|>{7,}|\|{7,})(?:\s|$)/.test(line)) problems.add(file + ': remove the leftover conflict marker');
  }
  return [...problems];
}

const reviewPaths = (files) => files.map((f) => "'" + f.replaceAll("'", "'\\''") + "'").join(' ');

const conflictTask = (ticketText, workBranch, branch, files, previous) => `${ticketText}
The work branch ${workBranch} was merged into ${branch}, and git stopped on conflicts in:
${files.map((f) => `- ${f}`).join('\n')}

The merge is in progress in this worktree. Resolve the conflicts in those files, keeping what the ticket needs
and what the work branch needs, and leave no conflict markers. Stage each resolved file with \`git add <file>\`,
then finish the merge with \`git commit --no-edit\` (do not abort the merge; git merge is not allowed here).
${previous}
End with the final message (SUMMARY / WHAT TO TEST / NOTES / COMMIT); COMMIT names the merge commit you finish.
`;
const conflictFollowUpTask = (ticketText, workBranch, branch, files, mergeCommit, problems) => `${ticketText}
The work branch ${workBranch} was already merged into ${branch} in merge commit ${mergeCommit}, resolving the
conflict in ${files.join(', ')}. Its fix review found problems that must now be fixed with a new commit (do not
rewrite the merge commit):

${bullets(problems)}

Fix them in this worktree, commit, and end with the final message (SUMMARY / WHAT TO TEST / NOTES / COMMIT).
`;
const failuresTask = (ticketText, workBranch, branch, outputFile, failures, previous) => `${ticketText}
The work branch ${workBranch} was merged into ${branch}, and the test suite failed after the merge with these
new failures (ones the work branch did not have):

${bullets(failures)}

The full suite output is in ${outputFile}.

Fix these failures in this worktree without undoing the merge, commit, and end with the final message
(SUMMARY / WHAT TO TEST / NOTES / COMMIT).
${previous}`;
const conflictReviewTask = (ticketText, workBranch, conflictBase, mergeCommit, files, problems) => `${ticketText}
BASE: ${conflictBase}
MERGE: ${mergeCommit}

This is a conflict fix review. The work branch ${workBranch} was merged into this branch in merge commit
${mergeCommit}, and the conflicts in ${files.join(', ')} were resolved.

Compare both parents with the final resolution in the named files:
\`git diff MERGE^1 HEAD -- ${reviewPaths(files)}\`
\`git diff MERGE^2 HEAD -- ${reviewPaths(files)}\`
An empty diff against one parent can mean the other side was dropped. Verify both sides' intended behavior,
and the fix's own commits after the merge commit: \`git log --oneline MERGE..HEAD\` and \`git diff MERGE..HEAD\`.
Leave out other changes the merge brought in from the work branch: they are other tickets' work.
${problems.length ? `\nThe last fix was reviewed and failed. Check that these problems are fixed:\n${bullets(problems)}\n` : ''}`;
const fixReviewTask = (ticketText, from, problems) => `${ticketText}
BASE: ${from}

This is a fix review. After the work branch was merged into this ticket's branch, the test suite failed with
new failures, and the commits BASE..HEAD were meant to fix them.

Review only the commits BASE..HEAD: \`git log --oneline BASE..HEAD\` and \`git diff BASE..HEAD\`. The merge before
BASE brought in other tickets' work from the work branch: leave it out.

Check that each problem below is fixed and that the fix does not break something else:
${bullets(problems)}
`;

// merge-fix: judge a merge problem and, when there is one, fix it and have the fix reviewed. See the top of
// this file. kind is 'failures' (given: step, work commit) or 'conflict' (given: work commit).
async function mergeFix(at, { kind, given, command, watch }, answer) {
  const fresh = given[given.length - 1] === '--fresh';
  if (fresh) given = given.slice(0, -1);
  const log = logTo(at.log);
  const refuse = (refusal) => answer({ ok: false, ticket: at.ticket, ...refusal });
  const got = locks.acquire(at.lock);
  if (!got.lock) return refuse(lockRefusal(at, got));
  const lock = got.lock;
  try {
    const no = (problem) => refuse({ refused: 'setup', problem, how_to_clear: [] });
    const state = readJson(at.state);
    if (!state || state.status !== 'done') return no(`ticket #${at.ticket} is not done`);
    const stepName = kind === 'failures' ? given[0] : null;
    const work = kind === 'failures' ? given[1] : given[0];
    const summary = kind === 'failures' ? readJson(path.join(at.folder, `${stepName}.summary.json`)) : null;
    if (kind === 'failures' && (!summary || !summary.automated_file)) return no(`there is no suite output of ${stepName}`);
    let settings;
    try { settings = commandSettings(at.main, command || state.command); findBash(); } catch (e) { return no(e.message); }

    const save = saver(at, state);
    if (command) save({ watching: watch });
    if (!state.port && fs.existsSync(at.worktree)) {
      state.port = claimPort(at.main, at.ticket, at.worktree);
      save({ port: state.port });
    }
    const uncommitted = uncommittedIn(at, save);
    const { tried, step, judge } = stepsOf({ at, settings, state, save, lock, log });
    if (fresh) state.merge_tries = 0; // asked for again after the last tries
    const prior = state.merge;
    const last = prior && prior.kind === kind ? prior : {};
    const newProblem = prior && ['fixed', 'clean'].includes(prior.status) && (prior.kind !== kind || prior.work !== work);
    if (!needsMergeReview(at, last) && newProblem && (state.merge_tries || 0) > 0) {
      state.merge_tries = 0; // a new merge problem gets its own two tries
    }
    const head = () => gitOrFail(at.worktree, 'rev-parse', 'HEAD');
    const resumed = needsMergeReview(at, last);
    // A blocked retry may have made no commit of its own while an earlier
    // rejected resolution is still on the branch. Review the whole repair.
    const fixMoved = last.fix_pending && last.status !== 'blocked'
      ? !!last.attempt_from && head() !== last.attempt_from
      : !!last.fix_base && head() !== last.fix_base;
    const resumeReview = resumed && !!(last.review_pending || fixMoved);
    const resumeFix = resumed && !resumeReview && !!last.fix_pending && last.attempt > 0 &&
      !!last.attempt_from && head() === last.attempt_from && ['checking', 'out_of_usage'].includes(last.status);
    const resume = resumeReview || resumeFix;
    if (resumeFix) state.merge_tries = Math.max(0, last.attempt - 1);
    const info = { kind, step: stepName, work, commit: kind === 'failures' ? summary.commit : work, status: 'checking',
      files: resume ? last.files || [] : [],
      suite_failures: resume ? last.suite_failures || [] : [], suite_old_failures: resume ? last.suite_old_failures || [] : [],
      suite_reason: resume ? last.suite_reason || null : null, problems: resume ? last.problems || [] : [], reason: null, out_of_usage: null,
      conflict_base: resume ? last.conflict_base : null, merge_commit: resume ? last.merge_commit : null,
      fix_base: resume ? last.fix_base : null, review_pending: resumeReview,
      fix_pending: resume ? !!last.fix_pending : false, attempt_from: resume ? last.attempt_from ?? null : null,
      attempt: resumeReview ? (fresh ? 0 : last.attempt ?? (state.merge_tries || 1)) : resumeFix ? last.attempt : null };
    const record = (changes) => { Object.assign(info, changes); save({ merge: { ...info } }); };
    const finish = (status, changes = {}) => {
      const clear = ['fixed', 'clean'].includes(status) ? { review_pending: false, fix_pending: false } : {};
      record({ status, ...clear, ...changes });
      save({ step: null });
      log(`merge fix (${kind}): ${status}${changes.reason ? `: ${changes.reason}` : ''}`);
    };

    state.engines_out = state.engines_out.filter((o) => o.next); // one without a fallback may have usage again
    save({ step: kind === 'failures' ? 'failures' : 'conflict' });
    record({});
    answer({ ok: true, ticket: at.ticket, pid: process.pid, state: slashes(at.state) });

    try {
      let ticketText = `Ticket #${at.ticket}: ${state.title}\n`;
      if (typeof at.ticket === 'string') ticketText = readText(path.join(at.folder, 'docs.task.md'));
      else try {
        const ticket = issue(at, at.ticket, 'number,title,body');
        ticketText = `Ticket #${at.ticket}: ${ticket.title}\n\n${ticket.body}\n`;
      } catch (e) { log(`the ticket could not be read, so the fix goes without it: ${e.message}`); }

      let problem;
      if (resume) {
        problem = kind === 'conflict' ? { files: info.files } : { failures: info.suite_failures };
      } else if (kind === 'conflict') {
        const files = unmergedFiles(at);
        const merging = git(at.worktree, 'rev-parse', '--verify', '--quiet', 'MERGE_HEAD').ok;
        if (!files.length && !merging) return finish('clean'); // the conflict is gone already
        problem = { files };
        record({ files });
      } else {
        // Nothing was merged in, so this is the run that the ticket's own suite judged already.
        if (summary.commit === state.suite_commit && state.suite === 'pass') {
          return finish('clean', { suite_old_failures: state.suite_old_failures, suite_reason: state.suite_reason });
        }
        const kept = (sha) => readText(path.join(at.runs, 'suite', `${sha}.txt`)) || null;
        let found;
        try {
          const baseline = kept(work);
          if (!baseline) throw new Blocked(`no test suite result for the work branch at ${work}`);
          found = await judgments.failures(judge, { output: readText(summary.automated_file), outputFile: summary.automated_file, baseline });
        } catch (e) {
          if (!e.outOfUsage) throw e;
          return finish('out_of_usage', { out_of_usage: e.outOfUsage, reason: e.message });
        }
        record({ suite_failures: found.suite_failures, suite_old_failures: found.suite_old_failures, suite_reason: found.suite_reason });
        if (found.suite !== 'fail') return finish('clean');
        problem = { failures: found.suite_failures };
      }

      let problems = resume ? [...(last.problems || [])] : [], lastFailure = '';
      let reviewNext = resumeReview;
      while (reviewNext || (state.merge_tries || 0) < MAX_MERGE_TRIES) {
        const conflict = kind === 'conflict';
        let attempt;
        if (reviewNext) {
          attempt = info.attempt;
          save({ merge_tries: attempt });
          reviewNext = false;
        } else {
          attempt = (state.merge_tries || 0) + 1;
          const fixName = `fix-merge-${attempt}`;
          const from = gitOrFail(at.worktree, 'rev-parse', 'HEAD');
          save({ step: fixName });
          // Keep the whole repair in scope, including any commits from a failed step.
          record({ attempt, fix_base: info.fix_base || from, problems, review_pending: false, fix_pending: true, attempt_from: from });
          const merging = conflict && git(at.worktree, 'rev-parse', '--verify', '--quiet', 'MERGE_HEAD').ok;
          const previous = problems.length ? `\nThe last try did not get past the review. Fix these problems as well:\n${bullets(problems)}\n` : '';
          const task = !conflict ? failuresTask(ticketText, state.work_branch, at.branch, summary.automated_file, problem.failures, previous)
            : merging ? conflictTask(ticketText, state.work_branch, at.branch, problem.files, '')
              : conflictFollowUpTask(ticketText, state.work_branch, at.branch, problem.files, info.merge_commit, problems);
          let fixed;
          try {
            const fixer = attempt > 1 && (settings.roles || {}).fixer;
            fixed = await step(fixName, 'fix', fixer ? 'fixer' : 'implementer', task, [], {
              from, unfinished: conflict ? finishMerge(at, uncommitted, from) : uncommitted(from) });
          } catch (e) {
            if (!(e instanceof StepFailed)) throw e; // out of usage doesn't use up a try
            save({ merge_tries: attempt });
            lastFailure = e.message;
            tried(`${fixName} failed: ${e.message}`);
            problems = e.problems && e.problems.length ? e.problems : [e.message];
            continue;
          }
          save({ merge_tries: attempt });
          stashLeftovers(at, state, fixName, log);
          tried(`${fixName} on ${fixed.engine}, ${conflict ? 'resolved the conflict' : `for ${problem.failures.length} failure${problem.failures.length === 1 ? '' : 's'}`}`);
          save({ notes: [...state.notes, ...fixed.section('NOTES')], what_to_test: [...state.what_to_test, ...fixed.section('WHAT TO TEST').map(item)] });
        }
        const base = info.fix_base;
        if (conflict) record({ merge_commit: resolutionCommit(at, base, work), conflict_base: base });
        // Exclude unrelated files brought in by the merge. Follow-up commits may touch other files.
        const markers = conflict
          ? [...new Set([...markerProblems(at, base, problem.files), ...markerProblems(at, info.merge_commit)])]
          : markerProblems(at, base);
        if (markers.length) {
          lastFailure = 'the fix left conflict markers';
          problems = markers;
          tried(lastFailure);
          continue;
        }
        const reviewName = `review-merge-${attempt}`;
        const checks = [...new Set([...(problem.failures || []), ...problems])];
        const reviewTask = conflict
          ? conflictReviewTask(ticketText, state.work_branch, base, info.merge_commit, problem.files, problems)
          : fixReviewTask(ticketText, base, checks);
        record({ review_pending: true, fix_pending: false, problems: checks });
        save({ step: reviewName });
        let verdict;
        try {
          const result = await step(reviewName, 'review', 'reviewer', reviewTask, [], { unfinished: noVerdict });
          verdict = await readVerdict(state, save, null, result);
        } catch (e) {
          if (!(e instanceof StepFailed)) throw e;
          lastFailure = e.message;
          tried(`${reviewName} failed: ${e.message}`);
          problems = e.problems && e.problems.length ? e.problems : [e.message];
          continue;
        }
        if (verdict.ticketWrong) {
          return finish('blocked', { reason: `the ticket is wrong: ${verdict.ticketWrong}`,
            problems: [...new Set([...(problem.failures || []), ...problems, ...verdict.found.review_problems].filter(Boolean))] });
        }
        if (!verdict.failed) return finish('fixed');
        problems = verdict.found.review_problems;
        lastFailure = 'the fix review failed';
        tried(`${reviewName} failed${problems[0] ? `: ${problems[0]}` : ''}`);
      }
      const label = kind === 'conflict'
        ? `merging ${state.work_branch} into ${at.branch} still conflicts in ${problem.files.join(', ')}`
        : `the test suite still fails after merging ${state.work_branch} into ${at.branch} with new failures`;
      finish('blocked', { reason: `${label} after ${MAX_MERGE_TRIES} tries${lastFailure ? ` (${lastFailure})` : ''}`,
        problems: [...new Set([...(problem.failures || []), ...problems].filter(Boolean))] });
    } catch (e) {
      if (e.outOfUsage) finish('out_of_usage', { out_of_usage: e.outOfUsage, reason: e.message });
      else if (e instanceof Blocked) finish('blocked', { reason: e.message, problems: e.problems || [] });
      else { log(e.stack); finish('blocked', { reason: `the merge fix stopped: ${e.message}`, problems: [] }); }
    }
  } finally { lock.release(); }
}

// How a runner runs its steps, notes what it tried, and asks for a judgment (see judgments.js).
function stepsOf({ at, settings, state, save, lock, log }) {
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
  return { tried, step, judge };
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

async function takeThrough(at, settings, state, save, lock, log, { resume, rerun }) {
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

  if (!resume) {
    ignoredFolder(path.dirname(at.worktree));
    if (state.play && clearBranch(at, state.base, log)) rerun = true;
    if (rerun && git(at.main, 'show-ref', '--verify', '--quiet', `refs/heads/${at.branch}`).ok) {
      gitOrFail(at.main, 'worktree', 'add', at.worktree, at.branch);
      gitOrFail(at.worktree, 'merge', '--ff-only', state.base);
      if (gitOrFail(at.worktree, 'rev-parse', 'HEAD') !== state.base) throw new Blocked('the ticket branch moved during setup');
    } else {
      gitOrFail(at.main, 'worktree', 'add', '-b', at.branch, at.worktree, state.base);
    }
    log(`worktree ${state.worktree}`);
    const port = claimPort(at.main, at.ticket, at.worktree);
    save({ port });
    log(`port ${port}`);
    copyIgnored({ main: at.main, worktree: at.worktree, entries: settings.worktree_copy, problems: state.problems, log });
    save({});
    await runWorktreeSetup({ ticket: at.ticket, worktree: at.worktree, runsDir: at.runs, settings, log, lock, env: portEnv(port) });
  }

  const suite = settings.test_command;
  const { tried, step, judge } = stepsOf({ at, settings, state, save, lock, log });
  // The suite's result at the ticket's starting commit, when one was kept, tells which failures are new.
  // It is copied to the ticket's folder, as a worker may not read outside that and its worktree.
  // Once a merge brought the work branch in, what fails there isn't new either.
  const kept = (sha) => readText(path.join(at.runs, 'suite', `${sha}.txt`)) || null;
  const shared = git(at.worktree, 'merge-base', `refs/heads/${state.work_branch}`, 'HEAD').out;
  const broughtIn = shared && !git(at.worktree, 'merge-base', '--is-ancestor', shared, state.base).ok;
  const baseline = (broughtIn && kept(shared)) || kept(state.base);
  const baselineFile = path.join(at.folder, 'baseline.automated.txt');
  locks.remove(baselineFile);
  if (baseline !== null) fs.writeFileSync(baselineFile, baseline);

  // Settles state.suite from a step's run of it. suite_commit is the commit it ran at: a merge that adds
  // nothing keeps it, so the runner knows the result was judged already.
  // from: the commit that step began at. Without a new one the suite didn't run, and its last result stands.
  const settleSuite = async (summary, from = null) => {
    if (from && gitOrFail(at.worktree, 'rev-parse', 'HEAD') === from) return undefined;
    const suite = suiteResult(summary), atCommit = () => gitOrFail(at.worktree, 'rev-parse', 'HEAD');
    if (suite !== 'fail') return save({ suite, suite_commit: atCommit(), suite_failures: [], suite_old_failures: [], suite_reason: suite === 'pass' ? 'every test passed' : null });
    save({ ...(await judgments.failures(judge, { baseline, output: readText(summary.automated_file), outputFile: summary.automated_file })), suite_commit: atCommit() });
    return log(`suite: ${state.suite} (${state.suite_reason})`);
  };

  const withDirections = () => ({ ...ticket, body: ticket.body + directions.directionsText(directions.readDirections(at)) });
  if (!state.level_reason) {
    save({ step: 'level' });
    save(await judgments.level(judge, settings, withDirections()));
    log(`level: ${state.level || 'none'} (${state.level_reason})`);
  }

  const suiteFrom = (sha) => (suite ? ['--suite', suite, '--suite-from', sha] : []);
  const head = () => gitOrFail(at.worktree, 'rev-parse', 'HEAD');
  const uncommitted = uncommittedIn(at, save);
  const appliedBy = (done) => ({ directions_applied: [...new Set([...state.directions_applied, ...done.directions])] });
  const pending = () => directions.pending(at, state);

  const implement = (name) => step(name, 'implement', 'implementer', ticketText, suiteFrom(state.base),
    { from: state.base, unfinished: uncommitted(state.base) });
  // A simple ticket that turns out to be too much for the simple engines: for the rest of it, the complex ones.
  const escalate = (why) => {
    save({ level: 'complex', escalated: true, escalation_reason: why });
    tried(`Moved to the complex engines: ${why}`);
  };
  if (!state.play && !state.implemented_step) {
    const name = state.escalated ? 'implement-2' : 'implement';
    save({ step: name });
    let done;
    try { done = await implement(name); } catch (e) {
      if (!(e instanceof StepFailed) || state.level !== 'simple') throw e;
      escalate(e.message);
      startOver(at, state, save, log);
      save({ step: 'implement-2' });
      done = await implement('implement-2');
    }
    const testMaterial = done.section('WHAT TO TEST');
    const whatToTest = testMaterial.map(item);
    save({ ...appliedBy(done), implemented_step: done.name, implement_session: done.summary.session_id, summary: done.section('SUMMARY'),
      notes: done.section('NOTES'), test_material: testMaterial, what_to_test: whatToTest, to_test: whatToTest });
    stashLeftovers(at, state, 'implement', log);
  }
  if (!state.suite) {
    if (suite && !state.play) { // a play-test fix has its first one after its fix step
      save({ step: 'failures' });
      const summary = readJson(path.join(at.folder, state.implemented_step + '.summary.json'));
      if (!summary) throw new Blocked('the completed implement step has no saved summary');
      await settleSuite(summary);
    } else if (!suite) save({ suite: 'not run (no test command)' });
  }

  const decideTesting = async () => {
    save({ step: 'testing' });
    save(await judgments.testing(judge, settings, withDirections(), { whatToTest: state.test_material || state.what_to_test,
      changed: gitOrFail(at.worktree, 'diff', '--name-only', `${state.base}..HEAD`) }));
    log(`tested: ${state.tested} (${state.test_reason})`);
  };
  if (state.tested == null) await decideTesting();

  // One fix step. A fix round, or an attempt at a play-test fix, which also has what the user said about the
  // merged ticket: everything the checks found, and any new directions. With directed, a step
  // for new directions, which isn't a round; it gets what the checks found only if that is still open.
  // resumed: the one that was cut off.
  const fix = async ({ directed = false, resumed = false } = {}) => {
    if (resumed) directed = !!state.fix_directed;
    const { play } = state, attempt = !!play && !directed; // at a play-test fix
    const round = (attempt ? play.attempts : state.fix_rounds) + (directed || resumed ? 0 : 1);
    const number = state.direction_fixes + (directed && !resumed ? 1 : 0);
    const name = directed ? `fix-directions-${number}` : attempt ? `fix-play-${round}` : `fix-${round}`;
    const from = resumed ? state.fix_from || state.fix_base : head();
    const broken = !!state.check?.failed, open = attempt ? broken : !directed || broken;
    // Read once: one that comes while this step waits or runs again gets a step that names it.
    const list = directions.readDirections(at), unapplied = list.filter((d) => !state.directions_applied.includes(d.id));
    const reported = attempt ? list.filter((d) => play.reports.includes(d.id)) : [];
    const news = unapplied.filter((d) => !reported.includes(d));
    const found = [...(reported.length ? [reportedText(reported)] : []), ...(open ? [foundText(state)] : []), ...(news.length ? [newDirections(news)] : [])].join('\n');
    const problems = (attempt ? playTask(round > 1 && (head() !== state.base ? `${state.base}..HEAD` : play.last_try)) : open ? 'The checks found problems. Fix all of them, commit, and end with the final message\n' +
      '(SUMMARY / WHAT TO TEST / NOTES / COMMIT), WHAT TO TEST covering what you changed.\n\n'
      : 'The user gave new directions for this ticket. Apply them, commit, and end with the final message\n' +
      '(SUMMARY / WHAT TO TEST / NOTES / COMMIT), WHAT TO TEST covering what you changed. The branch can have commits\n' +
      'you didn\'t make.\n\n') + (news.length && !attempt ? 'If nothing has to change for this, change nothing: say so in SUMMARY, and name the branch\'s last commit\n' +
      'under COMMIT.\n\n' : '') + found;
    const fresh = `${ticketText}\nBASE: ${state.base}\n\n${problems}`;
    // The next review covers every fix since the last one.
    const earlier = resumed ? state.fix_earlier || '' : state.fix_unreviewed ? `${state.fix_problems}\n` : '';
    // A play-test fix is reviewed whole, until a merge brought in others' work.
    const base = resumed || state.fix_unreviewed ? state.fix_base : play && !broughtIn ? state.base : from;
    // The first fix goes on in the implementer's session. Later ones go to the fixer, when one is set.
    const fixer = !directed && round > 1 && (settings.roles || {}).fixer;
    const session = fixer ? null : state.implement_session;
    const takeOver = attempt ? 'Another worker tried to fix this, and it is still wrong. You are taking over.\n\n' : 'Another worker implemented this ticket and tried to fix it, but the checks still fail. You are taking over.\n' +
      `Read the ticket, the diff (\`git diff ${state.base}..HEAD\`) and the code it touches, then fix the problems below.\n\n`;
    const count = open ? whatFailed(state).length : 0, asked = news.length;
    save({ step: name, ...(attempt ? { play: { ...play, attempts: round } } : { fix_rounds: round }), direction_fixes: number, fix_directed: directed, fix_step: name, fix_from: from, fix_base: base, fix_earlier: earlier,
      fix_problems: earlier + found, fix_pending: 'work' });
    let fixed;
    try {
      fixed = await step(name, 'fix', fixer ? 'fixer' : 'implementer', session ? problems : (fixer ? takeOver : '') + fresh,
        suiteFrom(from), { resume: session, fresh, from, given: list, unfinished: uncommittedIn(at, save, !attempt && !!news.length)(from) });
    } catch (e) {
      if (e instanceof Blocked) e.problems = whatFailed(state);
      if (attempt && e instanceof StepFailed && head() === from) { // the next attempt can still work
        stashLeftovers(at, state, name, log);
        tried(`${e.message}${e.said ? `. It said: ${e.said}` : ''}`);
        save({ fix_pending: null });
        return false;
      }
      if (!open || !(e instanceof StepFailed) || head() !== from || !e.unfinished) throw e;
      tried(e.message);
      save({ fix_pending: null });
      return false; // nothing changed, so there is nothing to check again
    }
    const many = (n, what) => `${n} ${what}${n === 1 ? '' : 's'}`;
    tried(`${name} on ${fixed.engine}, for ${[...(attempt ? ['what you said'] : []), ...(open ? [many(count, 'problem')] : []), ...(asked ? [many(asked, 'new direction')] : [])].join(' and ')}`);
    const steps = fixed.section('WHAT TO TEST').map(item);
    const { failed, ...check } = state.check || {}; // what failed is fixed, as far as is known
    // What they changed may need a test after all.
    const again = asked && !state.tested && !play ? { tested: null } : {};
    const said = play ? fixed.section('SUMMARY') : [];
    if (said.length) save({ summary: attempt ? said : [...state.summary, ...said] });
    if (attempt && !fixer) save({ implement_session: fixed.summary.session_id || session });
    save({ ...appliedBy(fixed), ...again, fix_pending: 'suite', fix_unreviewed: true, ...(failed ? { check } : {}), notes: [...state.notes, ...fixed.section('NOTES')], what_to_test: [...state.what_to_test, ...steps],
      to_test: [...state.to_test, ...steps] });
    stashLeftovers(at, state, name, log);
    if (suite) await settleSuite(fixed.summary, from);
    save({ fix_pending: null });
    return true;
  };

  // Fixes until one changes something, or blocks the ticket when no fix round is left.
  const fixAgain = async (failed, reviewName) => {
    let directed = false;
    do {
      const { play } = state;
      const rounds = play ? play.attempts - (play.attempts_before || 0) : state.fix_rounds - (state.fix_rounds_before || 0);
      if (rounds >= (play ? MAX_PLAY_FIXES : settings.max_fix_rounds)) {
        // What the user just said may be about these very problems, so it is tried before giving up.
        // What a play-test fix is for isn't new.
        if (!directed && pending().some((d) => !play?.reports.includes(d.id))) {
          directed = true;
          if (await fix({ directed })) return;
        }
        throw new Blocked(`${failed.join('; ')}${rounds ? `, after ${rounds} ${play ? 'attempt' : 'fix round'}${rounds > 1 ? 's' : ''}` : ''}`, whatFailed(state));
      }
      if (state.level === 'simple' && rounds && play) escalate('the last attempt at the fix did not work');
      else if (state.level === 'simple' && rounds && state.review_problems.length) escalate(`${reviewName} failed after a fix round`);
    } while (!await fix());
  };

  // A review covers the whole ticket the first time, then only the last fix. A test covers the whole list
  // the first time it runs, then what failed and what fixes changed.
  if (state.fix_pending === 'suite') {
    const name = state.fix_step || (state.fix_directed ? `fix-directions-${state.direction_fixes}` : `fix-${state.fix_rounds}`);
    const summary = readJson(path.join(at.folder, `${name}.summary.json`));
    if (suite) {
      if (!summary) throw new Blocked('the completed fix step has no saved summary');
      await settleSuite(summary, state.fix_from);
    }
    save({ fix_pending: null });
  } else if (state.fix_pending === 'work' && !await fix({ resumed: true })) {
    // A review of no changes could pass, and the problems would be merged with the ticket.
    log('The resumed fix made no changes');
    await fixAgain(state.check?.failed || ['the checks failed'], `review-${state.fix_rounds}`);
  }

  if (state.play && state.play.attempts === state.play.first) { // its first attempt in this run
    if (state.play.first && state.level === 'simple') escalate('the last attempt at the fix did not work');
    if (!await fix()) await fixAgain(['the fix step gave no result'], 'the fix');
  }

  let tests = state.check?.tests || 0;
  const review = (round) => step(`review-${round}`, 'review', 'reviewer', round === 1 && !state.play
    ? `${ticketText}${parentText}\nBASE: ${state.base}\nReview the commits BASE..HEAD.\n`
    : `${ticketText}\nBASE: ${state.fix_base}\nThis is a fix review. The commits BASE..HEAD were meant to fix these problems:\n\n${
      state.fix_problems}${head() === state.fix_base ? NOTHING_CHANGED : ''}`, [], { unfinished: noVerdict });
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

  for (let round = state.check?.round || state.fix_rounds + 1; ; round++) {
    while (pending().length) await fix({ directed: true });
    if (state.tested == null) await decideTesting();
    const { tested } = state;
    save({ check: { tests, round } });
    const reviewName = `review-${round}`;
    const errors = [], failed = []; // steps that gave no result, and checks that failed
    const found = {}; // what a check didn't get to stays as it was
    let ticketWrong = null; // a review says the ticket itself is wrong, so no fix can meet it
    const check = async (one) => {
      try {
        const verdict = await readVerdict(state, save, settleSuite, await one());
        Object.assign(found, verdict.found);
        if (verdict.failed) failed.push(verdict.failed);
        if (verdict.ticketWrong) ticketWrong = verdict.ticketWrong;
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
    // A direction that came meanwhile wins over the ticket, so it may settle that.
    if (ticketWrong && !pending().length) throw new Blocked(`the ticket is wrong: ${ticketWrong}`, whatFailed(state));
    const out = errors.find((e) => e.outOfUsage);
    if (out) throw out;
    if (errors.length) throw new Blocked(errors.map((e) => e.message).join('; '), whatFailed(state));
    save({ fix_unreviewed: false, check: { tests, round: round + 1, ...(failed.length ? { failed } : {}) } });
    if (!failed.length) {
      if (pending().length) continue; // they came during the checks
      return;
    }
    tried(`${failed.join(', ')}: ${whatFailed(state)[0]}`);
    await fixAgain(failed, reviewName);
  }
}

// Makes room for a play-test fix's branch. True when the old one can move forward to the base: it has nothing of
// its own. Otherwise it is renamed, so that its commits stay.
function clearBranch(at, base, log) {
  const exists = (name) => git(at.main, 'show-ref', '--verify', '--quiet', `refs/heads/${name}`).ok;
  if (!exists(at.branch)) return false;
  const elsewhere = worktrees(at.main).some((t) => t.branch === at.branch);
  if (!elsewhere && git(at.main, 'merge-base', '--is-ancestor', `refs/heads/${at.branch}`, base).ok) return true;
  const name = `kept/${at.ticket}-${gitOrFail(at.main, 'rev-parse', '--short', `refs/heads/${at.branch}`)}`;
  let free = name;
  for (let n = 2; exists(free); n++) free = `${name}-${n}`;
  gitOrFail(at.main, 'branch', '-m', at.branch, free);
  log(`the old branch ${at.branch} is now ${free}`);
  return false;
}

const NOTHING_CHANGED = '\nThere are no commits: the worker says the work does this already. Check in the code that it does, and report\n' +
  'what it doesn\'t do as a **spec** problem.\n';
// How a fix step and its review are told which directions are new. Their words are in the task's own section.
function newDirections(list) {
  if (!list.length) return '';
  return `New directions from the user, which are under **Directions from the user** in this task:\n${
    named(list)}\n`;
}
const named = (list) => bullets(list.map((d) => (d.dated ? `the one of ${d.dated}` : 'what stands above the first dated one')));
// A play-test fix: what the user said about the merged ticket, for its fix step and its review.
const reportedText = (list) => `What the user said about the ticket after it was merged, which is under **Directions from the user** in this task:\n${named(list)}\n`;
const playTask = (lastTry) => 'This ticket was merged earlier. The user has tried it since, and it isn\'t right yet, or they want it changed.\n' +
  'What they said is the problem to fix. Fix it, commit, and end with the final message\n' +
  '(SUMMARY / WHAT TO TEST / NOTES / COMMIT), WHAT TO TEST covering what you changed.\n\n' +
  'This worktree is a new one, made from the work branch as it is now. It has the ticket\'s merged work, and can have\n' +
  'other tickets\' work too. Keep all of that, except where this problem needs it changed.\n\n' +
  (lastTry ? `The last try at this didn't work. See what it changed: \`git log -p --first-parent --no-merges ${lastTry}\`\n\n` : '');
const bullets = (lines) => lines.map((l) => `- ${l}`).join('\n') || 'none';
const whatFailed = (state) => [...state.review_problems, ...state.test_failures, ...state.suite_failures];
// What the last checks found, as a fix step and its review get it.
function foundText(state) {
  return `Review problems:\n${bullets(state.review_problems)}\n\nTest failures:\n${bullets([...state.test_failures,
    ...(state.suite_failures.length ? [`AUTOMATED: new failures: ${state.suite_failures.join('; ')}`] : [])])}\n`;
}

// Availability belongs to the current generation. The report keeps the history across resets.
const localOut = new WeakMap();
function usageFor(at, state) {
  const generation = engineUsage.generation(at.main);
  let local = localOut.get(state);
  if (local?.generation !== generation) {
    local = { generation, records: Object.create(null) };
    localOut.set(state, local);
  }
  return { local, availableOut: Object.assign(engineUsage.sharedOut(at.main, generation), local.records) };
}

// The engine for a step: the role's, or when that is out of usage its fallback. Only the `fallback` setting
// names one, so a step never moves to opus, or any other engine, that the user didn't choose for it.
function engineLeft(settings, state, role, step, availableOut, save, log) {
  const engines = [engineFor(settings, role, state.level)];
  for (;;) {
    const engine = engines[engines.length - 1], out = availableOut[engine];
    if (!out) {
      for (const o of state.engines_out) if (engines.includes(o.engine)) o.next = o.next || engine; // for the report
      return engine;
    }
    if (!state.engines_out.some(o => o.engine === engine)) {
      save({ engines_out: [...state.engines_out, { engine, step, why: out.why || null, next: null }] });
      log(`${engine} ran out of usage in another runner${out.why ? `: ${out.why}` : ''}`);
    }
    const next = settings.fallback_engine || (settings.fallback || {})[engine];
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

// A [ticket] problem says the ticket itself is wrong, so that no commit could meet it; its text is why.
const TICKET_PROBLEM = /^(?:\*\*)?\[ticket\](?:\*\*)?(?:\s+|:\s*)(.+)$/i;
function reviewProblems(lines) {
  // Keep list boundaries until after joining wrapped text. A continuation can quote [ticket].
  const items = [];
  for (const line of lines) {
    const bullet = /^(?:[-*•]|\d+[.)])(?:\s+|(?=\[))/.exec(line);
    if (bullet || !items.length) items.push(line.slice(bullet ? bullet[0].length : 0));
    else items[items.length - 1] += ' ' + line;
  }
  for (const problem of items) {
    const ticket = TICKET_PROBLEM.exec(problem);
    if (ticket) return { items, ticketWrong: ticket[1] };
  }
  // Preserve the existing input to the fixer for ordinary reviews.
  return { items: lines.map(item), ticketWrong: null };
}

// Reads a review's or test's result into the state. Gives what it found, and its name if it failed.
async function readVerdict(state, save, settleSuite, { name, summary, section }) {
  const passed = verdictOf(section) === 'PASS';
  const problems = (lines) => (passed ? [] : lines.length ? lines : [`${name} failed, but didn't say on what`]);
  const failed = passed ? null : `${name} failed`;
  if (name.startsWith('review')) {
    const { items, ticketWrong } = reviewProblems(section('PROBLEMS'));
    save({ suggestions: [...state.suggestions, ...section('SUGGESTIONS').map(item)] });
    return { failed, ticketWrong: passed ? null : ticketWrong, found: { review_problems: problems(items) } };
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

// ---------------------------------------------------------------------------------------------
// One step, with run-step.sh.
// ---------------------------------------------------------------------------------------------
// takeStep: run a step until it has a usable result. One that fails is run once more, and then it is
// StepFailed. A rate limit is waited out, and an engine out of usage gives way to its fallback; neither
// counts as a failure.
//   resume      the session it goes on in; fresh: its task when that session is gone
//   given       the user's directions for it; without, they are read for each try
//   from        implement and fix steps: the commit they began at
//   unfinished  what is wrong with a result that ended well: null, or { why, ask, usable }, with what to
//               ask the same session. Without ask the step is run again. usable: the result will do if
//               it is no better the second time
//   tries       2, or 1 to leave running it again to the caller
async function takeStep({ roleSetting, task, resume = null, fresh, from, given: fixed = null, unfinished = () => null, tries = 2, tried, ...rest }) {
  const { at, settings, state, save, name, log } = rest;
  let earlier = null, waits = 0, waitedFor = null, given = fixed;
  for (let used = 1; ;) {
    const { local, availableOut } = usageFor(at, state);
    const engine = engineLeft(settings, state, roleSetting, name, availableOut, save, log);
    if (engine !== waitedFor) [waits, waitedFor] = [0, engine];
    // Work steps get every direction there is. The others get those that are in the work, so that a review
    // doesn't fail over one that is still to come. A worker asked to finish gets what it had.
    if (!fixed && !(earlier && resume)) given = directionsFor(at, state, rest.role, rest.name);
    const result = await runStep({ ...rest, engine, resume, given, task: task + (from && !resume ? cutOff(at, from) : '') });
    result.directions = given.map((d) => d.id);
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
      local.records[engine] = { why: result.why };
      try {
        engineUsage.markOut(at.main, local.generation, engine, { why: result.why, step: name, ticket: at.ticket });
      } catch (e) { log(`could not record ${engine} as out of usage for the other runners: ${e.message}`); }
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
    if (used++ >= tries) {
      throw Object.assign(new StepFailed(`${name} ${why}`, result.status === 'ok'), { said: result.section('SUMMARY').join(' ') });
    }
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

// A judgment has them in its question already, when it needs them.
function directionsFor(at, state, role, name) {
  if (role === 'judge') return [];
  const work = ['implement', 'fix'].includes(role) && !name.startsWith('fix-merge-');
  return work ? directions.readDirections(at) : directions.applied(at, state);
}

async function runStep({ at, settings, state, save, lock, log, name, role, engine, task, extra, resume, given }) {
  const file = (ending) => path.join(at.folder, `${name}.${ending}`);
  fs.writeFileSync(file('task.md'), task + directions.directionsText(given));
  if (given.length) save({ directions_given: { ...state.directions_given, [name]: given.map((d) => d.id) } });
  locks.remove(file('summary.json'));
  const args = [path.join(__dirname, 'run-step.sh'), '--ticket', String(at.ticket), '--step', name, '--role', role,
    '--engine', engine, '--task', file('task.md'), '--runs-dir', at.runs].map(slashes);
  const turns = (settings.max_turns || {})[role], minutes = (settings.timeout_minutes || {})[role];
  if (turns) args.push('--max-turns', String(turns));
  if (minutes) args.push('--timeout', `${minutes}m`);
  if (settings.max_budget_usd) args.push('--max-budget', String(settings.max_budget_usd));
  for (const rule of (settings.allow || {})[role === 'fix' ? 'implement' : role] || []) args.push('--allow', rule);
  if (resume) args.push('--resume', resume);
  if (state.watching && role !== 'judge') args.push('--watch');
  args.push(...extra);

  log(`${name} on ${engine}`);
  const output = fs.openSync(file('runner.txt'), 'w');
  let ended;
  try {
    const child = spawnBash(args, { cwd: at.worktree, env: state.port ? portEnv(state.port) : process.env, stdio: ['ignore', output, output] });
    ended = new Promise((resolve, reject) => { child.on('exit', resolve); child.on('error', reject); });
    ended.catch(() => {}); // it is awaited below
    if (child.pid) lock.addStep(name, child.pid);
  } finally { fs.closeSync(output); }
  const code = await ended;
  lock.removeStep(name);

  const summary = readJson(file('summary.json'));
  const entry = { step: name, role, level: state.level, engine, status: summary ? summary.status : 'not started' };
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
// The launched process gets the same command as its caller, then the answer file.
const [command, number, ...rest] = process.argv.slice(2);
const docsFix = (command === 'merge-fix' || (command === '_run' && rest[0] === 'merge-fix')) &&
  /^docs-[a-zA-Z0-9_-]+$/.test(number || '');
const ticket = docsFix ? number : /^[1-9]\d*$/.test(number || '') ? Number(number) : 0;
const isSha = (text) => /^[0-9a-f]{40,64}$/.test(text);
const isCommand = (text) => typeof text === 'string' && /^[a-zA-Z0-9_-]+$/.test(text);
function mergeArgs(args) {
  const watch = args.at(-1) === '--watch';
  if (watch) args = args.slice(0, -1);
  let command = null;
  if (args.at(-2) === '--command') {
    command = args.at(-1);
    if (!isCommand(command)) return null;
    args = args.slice(0, -2);
  }
  const given = args;
  if (args[args.length - 1] === '--fresh') args = args.slice(0, -1);
  const valid = (args[0] === 'failures' && args.length === 3 && /^merge-\d+$/.test(args[1]) && isSha(args[2])) ||
    (args[0] === 'conflict' && args.length === 2 && isSha(args[1]));
  return valid ? { command, watch, kind: given[0], given: given.slice(1) } : null;
}
function startArgs(args) {
  const opts = { branch: null, base: null, command: null, resume: false, redirect: false, watch: false };
  for (let i = 0; i < args.length;) {
    const flag = args[i++];
    if (flag === '--resume-run') { opts.resume = true; continue; }
    if (flag === '--new-directions') { opts.resume = opts.redirect = true; continue; }
    if (flag === '--rerun') { opts.rerun = true; continue; }
    if (flag === '--watch') { opts.watch = true; continue; }
    const value = args[i++];
    if (value === undefined) return null;
    if (flag === '--branch' && value) opts.branch = value;
    else if (flag === '--play-fix' && /^\d$/.test(value)) opts.playFix = Number(value);
    else if (flag === '--base' && isSha(value)) opts.base = value;
    else if (flag === '--command' && isCommand(value)) opts.command = value;
    else return null;
  }
  return opts;
}
if (command === 'start' && ticket && startArgs(rest)) {
  printAnswer(start(ticket, 'start', ...rest), 'Not started');
} else if (command === 'merge-fix' && ticket && mergeArgs(rest)) {
  printAnswer(start(ticket, 'merge-fix', ...rest), 'Not fixed');
} else if (command === '_run' && ticket && rest.length > 1) {
  const answerFile = rest.pop(), [job, ...given] = rest;
  delete process.env.FACTORY_WATCH;
  const at = places(process.cwd(), ticket);
  const answer = answerer(answerFile);
  const warning = outliveWarning(`${answerFile}.job`, 'runner');
  let run;
  try {
    const opts = job === 'merge-fix' ? mergeArgs(given) : startArgs(given);
    if (!opts) throw new Error('bad runner options');
    run = job === 'merge-fix' ? mergeFix(at, opts, answer) : work(at, opts, answer, warning);
  } catch (e) { run = Promise.reject(e); }
  run.catch((e) => {
    fs.appendFileSync(at.log, withoutSecrets(`${new Date().toISOString()} ${e.stack}\n`));
    if (!answer.done) answer({ ok: false, ticket, refused: 'setup', problem: e.message, how_to_clear: [] });
    process.exitCode = 1;
  });
} else printUsage(__filename);
