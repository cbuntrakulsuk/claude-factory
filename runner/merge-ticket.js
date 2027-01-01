// merge-ticket.js: merge one finished ticket into its work branch, and remove its worktree after that. The
// scheduler uses this, for one ticket at a time.
//
// The work branch is brought into the ticket's branch, in the ticket's worktree, and the suite runs there.
// Then the work branch moves forward to exactly the commit that was tested. So it only ever gets work that
// passed, and a merge that fails has nothing to revert. Nothing is pushed.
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
const pause = (ms) => new Promise((resolve) => { setTimeout(resolve, ms); });
const tip = (main, branch) => git(main, 'rev-parse', '--verify', '--quiet', `refs/heads/${branch}^{commit}`).out;

// mergeTicket: resolves to { commit, suite, old_failures } once the work branch has the ticket, with suite
// passed, old failures, none (no test command) or null (it was merged before, by a scheduler that ended just
// then). Throws Blocked, InTheWay, or what runSuite and judge throw.
//   runSuite   null without a test command; else runs it in the worktree: { step, code, commit }
//   judge      (step, work commit) => { failures, old_failures }, when the suite fails
//   progress   (text), the step it is at
//   state      its problems get what the user should read
async function mergeTicket({ at, workBranch, runSuite, judge, progress, state, log }) {
  const head = () => gitOrFail(at.worktree, 'rev-parse', 'HEAD');
  for (;;) {
    progress('merge');
    const work = tip(at.main, workBranch);
    if (!work) throw new Blocked(`the work branch ${workBranch} is gone`);
    tidy(at, state, log);
    if (git(at.main, 'merge-base', '--is-ancestor', head(), work).ok) return { commit: head(), suite: null, old_failures: [] };
    await bringIn(at, workBranch, work);
    const commit = head();
    let suite = 'none', old = [];
    if (runSuite) {
      progress('suite');
      const ran = await runSuite();
      if (ran.commit !== commit) throw new Blocked(`the suite ran at ${ran.commit} instead of ${commit}`);
      suite = 'passed';
      if (ran.code === 124) throw new Blocked(`the test suite ran out of time after merging ${workBranch} into ${at.branch}`);
      if (ran.code !== 0) {
        progress('failures');
        const found = await judge(ran.step, work);
        if (found.failures.length) throw new Blocked(`the test suite fails after merging ${workBranch} into ${at.branch}`, found.failures);
        [suite, old] = ['old failures', found.old_failures];
      }
    }
    progress('merge');
    if (await moveForward(at, workBranch, work, commit)) return { commit, suite, old_failures: old };
    log(`${workBranch} moved while #${at.ticket} was merged, so its merge starts over`);
  }
}

// Ready to merge: on its own branch, without a merge that was cut off or files an earlier suite run left.
function tidy(at, state, log) {
  if (!fs.existsSync(path.join(at.worktree, '.git'))) throw new Blocked(`${slashes(at.worktree)} is not a git worktree`);
  if (git(at.worktree, 'rev-parse', '--verify', '--quiet', 'MERGE_HEAD').ok) gitOrFail(at.worktree, 'merge', '--abort');
  const on = git(at.worktree, 'symbolic-ref', '--short', '-q', 'HEAD').out;
  if (on !== at.branch) throw new Blocked(`the worktree is on ${on || 'no branch'} instead of ${at.branch}`);
  stashLeftovers(at, state, 'merge', log);
}

async function bringIn(at, workBranch, work) {
  // --no-ff only overrides a merge.ff setting: with nothing to bring in there is no merge commit either way.
  const r = await gitAsync(at.worktree, 'merge', '--no-ff', '--no-edit', '-m', `Merge ${workBranch} into ${at.branch}`, work);
  if (r.ok) return;
  const files = git(at.worktree, 'diff', '--name-only', '--diff-filter=U').out.split('\n').filter(Boolean);
  if (git(at.worktree, 'rev-parse', '--verify', '--quiet', 'MERGE_HEAD').ok) gitOrFail(at.worktree, 'merge', '--abort');
  throw new Blocked(files.length ? `merging ${workBranch} into ${at.branch} conflicts in ${files.join(', ')}`
    : `git could not merge ${workBranch} into ${at.branch}: ${lastLines(r.err || r.out, 3)}`);
}

// Moves the work branch from one commit to another; false when it is no longer at the first. Where the
// branch is checked out the files move along, and git does nothing at all if that would touch a file the
// user hasn't committed.
async function moveForward(at, branch, from, to) {
  for (let tries = 1; ; tries++) {
    if (tip(at.main, branch) !== from) return false;
    const where = checkedOut(at.main, branch);
    if (where && where.rebasing) throw new InTheWay(`${branch} is being rebased in ${where.path}`);
    const r = where
      ? await gitAsync(where.path, 'merge', '--ff-only', '--no-autostash', '--no-overwrite-ignore', to)
      : git(at.main, 'update-ref', '-m', `factory: merge #${at.ticket}`, `refs/heads/${branch}`, to, from);
    const now = tip(at.main, branch);
    if (now === to) return true;
    if (now !== from) return false;
    const files = r.err.split(/\r?\n/).filter((l) => l.startsWith('\t')).map((l) => l.trim()); // as git lists them
    if (files.length) throw new InTheWay(`uncommitted files in ${where.path} are in the way: commit or move them`, files);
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
      onBegin();
      const r = await gitAsync(at.main, 'worktree', 'remove', at.worktree);
      if (!r.ok && known()) throw new Error(lastLines(r.err, 2));
    } else if (!begun) throw new Error("git doesn't know it as a worktree");
    await fs.promises.rm(at.worktree, { recursive: true, force: true, maxRetries: 3, retryDelay: 200 });
  }
  if (known()) gitOrFail(at.main, 'worktree', 'remove', '--force', at.worktree); // only its record is left
}

module.exports = { mergeTicket, removeWorktree, pause };
