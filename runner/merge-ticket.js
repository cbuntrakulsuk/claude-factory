// merge-ticket.js: merge one finished ticket into its work branch, and remove its worktree after that. The
// scheduler uses this, for one ticket at a time.
//
// The work branch is brought into the ticket's branch, in the ticket's worktree, and the suite runs there.
// A conflict is left in progress for the ticket's runner to resolve; a failing suite goes to it to judge and
// fix. Then the work branch moves forward to exactly the commit that was tested. So it only ever gets work
// that passed, and a merge that fails has nothing to revert. Nothing is pushed.
'use strict';
const fs = require('fs');
const path = require('path');
const { spawn } = require('child_process');
const locks = require('./process-lock.js');
const { Blocked, slashes, git, gitOrFail, lastLines, readText, worktrees, samePath, leftovers, stashLeftovers } = require('./common.js');

// Something only the user can clear. The ticket isn't blocked: the merge can be tried again after that.
class InTheWay extends Error {
  constructor(why, files = []) { super(why); this.inTheWay = { files, why }; }
}

// git for what can take long: the scheduler goes on meanwhile.
function gitAsync(folder, ...args) {
  return new Promise((resolve) => {
    const child = spawn('git', ['-C', folder, ...args], { windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] });
    let out = '', err = '';
    child.stdout.on('data', (d) => { out += d; });
    child.stderr.on('data', (d) => { err += d; });
    child.on('error', (e) => resolve({ ok: false, out, err: e.message }));
    child.on('close', (code) => resolve({ ok: code === 0, out: out.trim(), err: err.trim() }));
  });
}
// The user gave directions that aren't in the work yet. The ticket's runner applies them, and then the merge
// starts over.
class NewDirections extends Error {
  constructor() { super('there are new directions to apply first'); this.newDirections = true; }
}

const pause = (ms) => new Promise((resolve) => { setTimeout(resolve, ms); });
const branchOf = (folder) => git(folder, 'symbolic-ref', '--short', '-q', 'HEAD').out;
const dirty = (folder) => git(folder, 'status', '--porcelain', '--untracked-files=all', '-z').out.split('\0').map((l) => l.replace(/^.{1,2} /, ''));
const tip = (main, branch) => git(main, 'rev-parse', '--verify', '--quiet', `refs/heads/${branch}^{commit}`).out;

// mergeTicket: resolves to { commit, suite, old_failures } once the work branch has the ticket, with suite
// passed, old failures, none (no test command) or null (it was merged before, by a scheduler that ended just
// then). Throws Blocked, InTheWay, or what runSuite, judge and fixConflict throw.
//   runSuite    null without a test command; else runs it in the worktree: { step, code, commit }
//   comparable  (work commit, commit) => whether the judge needs no suite result of the work commit, or has it
//   judge       (step, work commit) => the runner's answer to a failing suite: { status, suite_old_failures };
//               status fixed means the runner fixed it and the merge starts over, otherwise clean (nothing new)
//   fixConflict (files, work commit) => brings the work branch in past a conflict the runner fixed
//   gate        see directions.js. Throws NewDirections while there are some to apply, up to the last moment
//   progress    (text), the step it is at
//   state       its problems get what the user should read
async function mergeTicket({ at, workBranch, runSuite, comparable, judge, fixConflict, gate, progress, state, log }) {
  const head = () => gitOrFail(at.worktree, 'rev-parse', 'HEAD');
  for (;;) {
    progress('merge');
    const work = tip(at.main, workBranch);
    if (!work) throw new Blocked(`the work branch ${workBranch} is gone`);
    tidy(at, work, state, log);
    if (git(at.main, 'merge-base', '--is-ancestor', head(), work).ok) {
      gate.merged();
      return { commit: head(), suite: null, old_failures: [] };
    }
    if (!gate.settled()) throw new NewDirections();
    const conflict = await bringIn(at, workBranch, work);
    if (conflict) {
      if (!fixConflict) throw new Blocked(`merging ${workBranch} into ${at.branch} conflicts in ${conflict.files.join(', ')}`);
      log(`merging ${workBranch} into ${at.branch} conflicts in ${conflict.files.join(', ')}; the runner goes back to fix it`);
      try { await fixConflict(conflict.files, work); } catch (e) {
        // Leave the worktree without a half-done merge; the ticket's commits stay.
        if (git(at.worktree, 'rev-parse', '--verify', '--quiet', 'MERGE_HEAD').ok) git(at.worktree, 'merge', '--abort');
        throw e;
      }
      continue;
    }
    const commit = head();
    let suite = 'none', old = [];
    if (runSuite) {
      progress('suite');
      const ran = await runSuite();
      if (ran.commit !== commit) throw new Blocked(`the suite ran at ${ran.commit} instead of ${commit}`);
      suite = 'passed';
      if (ran.code === 124) throw new Blocked(`the test suite ran out of time after merging ${workBranch} into ${at.branch}`);
      if (ran.code !== 0) {
        if (!comparable(work, commit)) { // so that what already fails on the work branch isn't taken for new
          log(`the suite has no result at ${work} yet, so it runs there too`);
          const baseline = await suiteAt(at, work, runSuite, state, log);
          if (baseline.commit !== work) throw new Blocked(`the suite ran at ${baseline.commit} instead of ${work}`);
          if (!fs.existsSync(path.join(at.runs, 'suite', `${work}.txt`))) {
            throw new Blocked(`the test suite ${baseline.code === 124 ? 'ran out of time' : `ended with exit code ${baseline.code}`} at ${work}, ` +
              "so a failure there can't be told from a new one");
          }
        }
        progress('failures');
        const found = await judge(ran.step, work);
        if (found.status === 'fixed') { log('the runner fixed the merge failure, so the merge starts over'); continue; }
        [suite, old] = ['old failures', found.suite_old_failures || []];
      }
    }
    progress('merge');
    if (!gate.close()) continue;
    let moved = false;
    try { moved = await moveForward(at, workBranch, work, commit); } finally { if (moved) gate.merged(); else gate.open(); }
    if (moved) return { commit, suite, old_failures: old };
    log(`${workBranch} moved while #${at.ticket} was merged, so its merge starts over`);
  }
}

// Runs the suite at a commit of the work branch that is in the ticket's branch, which keeps its result.
async function suiteAt(at, work, runSuite, state, log) {
  stashLeftovers(at, state, 'merge', log);
  gitOrFail(at.worktree, 'checkout', '--quiet', '--detach', work);
  const ran = await runSuite();
  tidy(at, work, state, log);
  return ran;
}

// Ready to merge: on its own branch, without a merge that was cut off or files an earlier suite run left.
// It may still be at a commit of the work branch, where the suite ran.
function tidy(at, work, state, log) {
  if (!fs.existsSync(path.join(at.worktree, '.git'))) throw new Blocked(`${slashes(at.worktree)} is not a git worktree`);
  if (git(at.worktree, 'rev-parse', '--verify', '--quiet', 'MERGE_HEAD').ok) gitOrFail(at.worktree, 'merge', '--abort');
  stashLeftovers(at, state, 'merge', log);
  const on = branchOf(at.worktree);
  if (!on && git(at.worktree, 'merge-base', '--is-ancestor', 'HEAD', work).ok) gitOrFail(at.worktree, 'checkout', '--quiet', at.branch);
  else if (on !== at.branch) throw new Blocked(`the worktree is on ${on || 'no branch'} instead of ${at.branch}`);
}

// Brings the work branch into the ticket's branch. Resolves to null when that worked, or to the files a
// conflict is in. A conflict is left in progress for the ticket's runner to resolve and finish; any other
// failure aborts the merge and blocks.
async function bringIn(at, workBranch, work) {
  // --no-ff only overrides a merge.ff setting: with nothing to bring in there is no merge commit either way.
  const r = await gitAsync(at.worktree, 'merge', '--no-ff', '--no-edit', '-m', `Merge ${workBranch} into ${at.branch}`, work);
  if (r.ok) return null;
  const files = git(at.worktree, 'diff', '--name-only', '--diff-filter=U').out.split('\n').filter(Boolean);
  const merging = git(at.worktree, 'rev-parse', '--verify', '--quiet', 'MERGE_HEAD').ok;
  if (files.length && merging) return { files };
  if (merging) gitOrFail(at.worktree, 'merge', '--abort');
  throw new Blocked(files.length ? `merging ${workBranch} into ${at.branch} conflicts in ${files.join(', ')}`
    : `git could not merge ${workBranch} into ${at.branch}: ${lastLines(r.err || r.out, 3)}`);
}

// Moves the work branch from one commit to another; false when it is no longer at the first. Where the
// branch is checked out the files move along, and git first checks that this touches no file the user hasn't
// committed. It can still fail halfway, such as on a file another program holds on Windows; what it wrote until
// then looks uncommitted to the next try.
async function moveForward(at, branch, from, to) {
  let before = null, failure = '';
  for (let tries = 1; ; tries++) {
    if (tip(at.main, branch) !== from) return false;
    const where = checkedOut(at.main, branch);
    if (where && where.rebasing) throw new InTheWay(`${branch} is being rebased in ${where.path}`);
    if (where && !before) before = dirty(where.path);
    const r = where
      ? await gitAsync(where.path, 'merge', '--ff-only', '--no-autostash', '--no-overwrite-ignore', to)
      : git(at.main, 'update-ref', '-m', `factory: merge #${at.ticket}`, `refs/heads/${branch}`, to, from);
    const now = tip(at.main, branch);
    if (now === to) return true;
    if (now !== from) return false;
    if (r.ok) { // the user switched branches just then, and git moved the one that is there now
      throw new Blocked(`${where.path} was switched to ${branchOf(where.path) || 'no branch'} during the merge, and that was moved to ${to} ` +
        `instead of ${branch}. To put it back, see: git -C "${where.path}" reflog`);
    }
    const files = r.err.split(/\r?\n/).filter((l) => l.startsWith('\t')).map((l) => l.trim()); // as git lists them
    const written = files.filter((f) => !before.includes(f));
    if (tries > 1 && written.length) {
      throw new InTheWay(`git could only partly update ${where.path} (${failure}). Close what holds the file, undo these ` +
        `(git restore, and delete the new ones), then resume`, written);
    }
    if (files.length) throw new InTheWay(`uncommitted files in ${where.path} are in the way: commit or move them`, files);
    failure = lastLines(r.err || r.out, 2);
    // Such as another git command running there just now, or a merge the user is in the middle of.
    if (tries >= 5) throw new InTheWay(`git could not move ${branch} forward${where ? ` in ${where.path}` : ''}: ${lastLines(r.err || r.out, 3)}`);
    await pause(1000);
  }
}

// Where a branch is checked out: { path, rebasing }, or null. During a rebase HEAD names no branch, but
// the rebase will move that branch at its end.
function checkedOut(main, branch) {
  const there = worktrees(main).filter((t) => t.path && !t.bare && fs.existsSync(t.path));
  const tree = there.find((t) => t.branch === branch);
  if (tree) return { path: tree.path, rebasing: false };
  for (const t of there.filter((one) => !one.branch)) {
    const folder = git(t.path, 'rev-parse', '--absolute-git-dir').out;
    const names = ['rebase-merge', 'rebase-apply'].map((f) => readText(path.join(folder, f, 'head-name')).trim());
    if (folder && names.includes(`refs/heads/${branch}`)) return { path: t.path, rebasing: true };
  }
  return null;
}

// removeWorktree: remove a merged ticket's worktree; its branch stays. Throws when it can't now, and can be
// called again. begun: an earlier call already started deleting, so what is left has nothing worth keeping.
async function removeWorktree(at, { commit, begun, onBegin, state, log }) {
  const known = () => worktrees(at.main).some((t) => t.path && samePath(t.path, at.worktree));
  if (fs.existsSync(at.worktree)) {
    if (locks.holder(at.lock)) throw new Error('a runner is using it');
    if (known() && fs.existsSync(path.join(at.worktree, '.git'))) {
      if (gitOrFail(at.worktree, 'rev-parse', 'HEAD') !== commit) throw new Error('it has other commits than the merged one');
      stashLeftovers(at, state, 'merge', log);
      if (leftovers(at).length) throw new Error('it has files that git could not stash');
      // git refuses a worktree with submodules unless forced, as commits can be in there and nowhere else.
      const only = await gitAsync(at.worktree, 'submodule', '--quiet', 'foreach', '--recursive', 'git log --oneline HEAD --branches --not --remotes');
      if (!only.ok || only.out) throw new Error(`a submodule may have commits that are nowhere else: ${lastLines(only.out || only.err, 2)}`);
      onBegin();
      const r = await gitAsync(at.main, 'worktree', 'remove', '--force', at.worktree);
      if (!r.ok && known()) throw new Error(lastLines(r.err, 2));
    } else if (!begun) throw new Error("git doesn't know it as a worktree");
    await fs.promises.rm(at.worktree, { recursive: true, force: true, maxRetries: 3, retryDelay: 200 });
  }
  if (known()) gitOrFail(at.main, 'worktree', 'remove', '--force', at.worktree); // only its record is left
}

module.exports = { mergeTicket, suiteAt, NewDirections, removeWorktree, pause };
