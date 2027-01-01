// worktree-prep.js: what a new worktree needs before any step runs in it: its FACTORY_PORT, the git-ignored
// files listed in worktree_copy, and the worktree_setup command. Used by ticket-runner.js and the scheduler.
'use strict';
const fs = require('fs');
const path = require('path');
const locks = require('./process-lock.js');
const { Blocked, slashes, git, samePath, readText, readJson, lastLines, spawnBash, findBash } = require('./common.js');

const PORT_BASE = 4100;

// The port a worktree uses: the first free one from PORT_BASE, held for as long as the worktree exists.
// The assignment is kept in .factory/runs/ports.json, replaced whole under a short lock, so two runners
// starting at once never share a port. An owner that already has a live worktree keeps its port.
function claimPort(main, owner, worktree) {
  const folder = path.join(main, '.factory', 'runs');
  fs.mkdirSync(folder, { recursive: true });
  const file = path.join(folder, 'ports.json');
  const key = String(owner);
  for (;;) {
    const got = locks.acquire(path.join(folder, 'ports.lock'));
    if (!got.lock) {
      if (got.by === 'unreadable') {
        throw new Blocked(`.factory/runs/ports.lock is there but isn't readable as a lock, so a worktree's port can't be chosen. Check that no factory runner or scheduler is running, then delete it.`);
      }
      locks.sleep(200);
      continue;
    }
    try {
      const map = readJson(file) || {};
      const live = {};
      for (const [name, entry] of Object.entries(map)) {
        if (entry && Number.isInteger(entry.port) && typeof entry.worktree === 'string' && fs.existsSync(entry.worktree)) {
          live[name] = entry;
        }
      }
      if (live[key] && samePath(live[key].worktree, worktree)) {
        if (Object.keys(live).length !== Object.keys(map).length) locks.writeWhole(file, JSON.stringify(live, null, 2) + '\n');
        return live[key].port;
      }
      delete live[key];
      const used = new Set(Object.values(live).map((entry) => entry.port));
      let port = PORT_BASE;
      while (used.has(port)) port++;
      live[key] = { port, worktree: slashes(worktree) };
      locks.writeWhole(file, JSON.stringify(live, null, 2) + '\n');
      return port;
    } finally { got.lock.release(); }
  }
}
const portEnv = (port) => ({ ...process.env, FACTORY_PORT: String(port) });

const SETUP_MINUTES = 15;
function setupSeconds(settings) {
  const minutes = (settings.timeout_minutes || {}).setup;
  return Math.max(1, Math.round((typeof minutes === 'number' && minutes > 0 ? minutes : SETUP_MINUTES) * 60));
}

// Copies the git-ignored files named in settings.worktree_copy from the main folder into worktree, at the
// same relative paths. Files that are missing (or not git-ignored) are named in problems and skipped; a
// copied file is checked to be ignored in the worktree too, so it can never end up in a commit.
function copyIgnored({ main, worktree, entries, problems, log }) {
  if (entries == null) return [];
  if (!Array.isArray(entries) || !entries.every((e) => typeof e === 'string' && e.trim())) {
    throw new Blocked('worktree_copy must be a list of file paths');
  }
  const copied = [];
  for (const entry of entries) {
    const clean = entry.trim();
    if (path.isAbsolute(clean) || clean.split(/[\\/]/).includes('..')) {
      problems.push(`worktree_copy: ${clean} must be a relative path inside the project, so it was not copied`);
      continue;
    }
    const found = git(main, 'ls-files', '-z', '--others', '--ignored', '--exclude-standard', '--', clean);
    const files = found.ok ? found.out.split('\0').filter(Boolean) : [];
    if (!files.length) {
      const glob = /[*?[]/.test(clean);
      const exists = fs.existsSync(path.join(main, clean));
      const why = exists && !glob ? 'is not git-ignored, so it was not copied'
        : `is missing from the main folder${glob ? ' (or matches no git-ignored files)' : ''}`;
      problems.push(`worktree_copy: ${clean} ${why}`);
      log(`worktree copy: ${clean} ${why}`);
      continue;
    }
    for (const rel of files) {
      if (copied.includes(rel)) continue;
      if (!git(worktree, 'check-ignore', '-q', '--', rel).ok) {
        problems.push(`worktree_copy: ${rel} is not git-ignored in the worktree, so it was not copied`);
        continue;
      }
      const to = path.join(worktree, rel);
      fs.mkdirSync(path.dirname(to), { recursive: true });
      fs.copyFileSync(path.join(main, rel), to);
      copied.push(rel);
      log(`worktree copy ${rel}`);
    }
  }
  return copied;
}

// Runs settings.worktree_setup once in worktree, with the environment env. A failure or a timeout is a
// Blocked error that carries the command's output.
async function runWorktreeSetup({ ticket, worktree, runsDir, settings, log, env }) {
  const command = settings.worktree_setup;
  if (command == null || (typeof command === 'string' && !command.trim())) return null;
  if (typeof command !== 'string') throw new Blocked(`worktree_setup must be a command, not ${JSON.stringify(command)}`);
  findBash();
  const step = 'worktree-setup';
  const folder = path.join(runsDir, String(ticket));
  fs.mkdirSync(folder, { recursive: true });
  const args = [slashes(path.join(__dirname, 'run-step.sh')), '--ticket', String(ticket), '--step', step, '--role', 'setup',
    '--suite', command, '--timeout', `${setupSeconds(settings)}s`, '--runs-dir', slashes(runsDir)];
  const runnerFile = path.join(folder, `${step}.runner.txt`);
  const outputFile = path.join(folder, `${step}.automated.txt`);
  locks.remove(path.join(folder, `${step}.summary.json`));
  const fd = fs.openSync(runnerFile, 'w');
  let code;
  try {
    const child = spawnBash(args, { cwd: worktree, env, stdio: ['ignore', fd, fd] });
    code = await new Promise((resolve, reject) => { child.on('error', reject); child.on('exit', resolve); });
  } finally { fs.closeSync(fd); }
  const summary = readJson(path.join(folder, `${step}.summary.json`));
  if (!summary) throw new Blocked(`worktree setup did not run (exit code ${code}): ${lastLines(readText(runnerFile), 3)}`);
  if (summary.ok) {
    log(`worktree setup ran: ${command}`);
    return { outputFile };
  }
  const lines = readText(outputFile).split(/\r?\n/);
  const output = lines[0] && /^exit code: /.test(lines[0]) ? lines.slice(1) : lines;
  const problems = [
    ...output.filter((l) => l.trim()).slice(-8).map((l) => `worktree setup: ${l.trim()}`),
    `Full worktree setup output: ${slashes(outputFile)}`,
  ];
  const minutes = (settings.timeout_minutes || {}).setup;
  const shown = typeof minutes === 'number' && minutes > 0 ? minutes : SETUP_MINUTES;
  const reason = summary.timed_out
    ? `worktree setup timed out after ${shown} minute${shown === 1 ? '' : 's'}`
    : `worktree setup failed (exit code ${summary.automated_exit_code})`;
  throw new Blocked(reason, problems);
}

module.exports = { PORT_BASE, claimPort, portEnv, copyIgnored, runWorktreeSetup };
