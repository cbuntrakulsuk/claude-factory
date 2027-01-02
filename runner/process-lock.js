// process-lock.js: a lock file that belongs to a running process. Used by ticket-runner.js and
// scheduler.js.
//
// The file holds the owner's process id and start time, plus the steps it has running. An id alone isn't
// enough: after a crash or a restart another program can have it. A lock whose owner and steps are all
// gone doesn't count, and the next process takes it over, so nobody has to delete one by hand.

'use strict';
const fs = require('fs');
const crypto = require('crypto');
const { spawnSync } = require('child_process');

function sleep(ms) { Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, ms); }

// On Windows a file can't be replaced or removed in the instant another program has it open.
function patiently(action) {
  for (let tries = 0; ; tries++) {
    try { return action(); } catch (e) {
      if (!['EPERM', 'EACCES', 'EBUSY'].includes(e.code) || tries >= 100) throw e;
      sleep(20);
    }
  }
}

// writeWhole: replace a file in one go, so a reader never sees half of it.
function writeWhole(file, text) {
  const temp = `${file}.${process.pid}.tmp`;
  fs.writeFileSync(temp, text);
  patiently(() => fs.renameSync(temp, file));
}
function remove(file) { patiently(() => fs.rmSync(file, { force: true })); }

// startOf <pid>: when that process started, as text that only compares equal for the same process;
// null if it isn't running, undefined if that can't be told.
function startOf(pid) {
  try { process.kill(pid, 0); } catch (e) { if (e.code === 'ESRCH') return null; }
  if (process.platform === 'linux') {
    try {
      const stat = fs.readFileSync(`/proc/${pid}/stat`, 'utf8');
      const fields = stat.slice(stat.lastIndexOf(')') + 2).split(' '); // from field 3, the state
      if (fields[0] === 'Z') return null;
      // Counted from when the computer started, so it needs to say which start that was.
      return `${fs.readFileSync('/proc/sys/kernel/random/boot_id', 'utf8').trim()} ${fields[19]}`;
    } catch (e) { return ['ENOENT', 'ESRCH'].includes(e.code) ? null : undefined; }
  }
  const [command, args] = process.platform === 'win32'
    ? ['powershell.exe', ['-NoProfile', '-NonInteractive', '-Command',
      `$ErrorActionPreference = 'Stop'; $p = Get-CimInstance Win32_Process -Filter 'ProcessId=${Number(pid)}'; ` +
      "if ($p) { $p.CreationDate.ToUniversalTime().ToString('o') } else { 'none' }"]]
    : ['ps', ['-o', 'stat=', '-o', 'lstart=', '-p', String(Number(pid))]];
  const r = spawnSync(command, args, { encoding: 'utf8', windowsHide: true, timeout: 30000,
    env: process.platform === 'win32' ? process.env : { ...process.env, LC_ALL: 'C', TZ: 'UTC' } });
  const text = (r.stdout || '').trim();
  if (process.platform === 'win32') return r.status !== 0 || !text ? undefined : text === 'none' ? null : text;
  if (r.error || (r.status !== 0 && text)) return undefined;
  const [state, ...start] = text.split(/\s+/);
  return !text || state.startsWith('Z') ? null : start.join(' ');
}

// Whether the process described by { pid, started } still runs. When in doubt, it does.
function isLive({ pid, started }) {
  const now = startOf(pid);
  return now === undefined || (now !== null && (!started || now === started));
}

// The lock's contents, null if there is none, or { unreadable: true }.
function read(file) {
  let text;
  try { text = patiently(() => fs.readFileSync(file, 'utf8')); } catch (e) {
    if (e.code === 'ENOENT') return null;
    return { unreadable: true };
  }
  try {
    const lock = JSON.parse(text);
    if (Number.isInteger(lock.pid) && lock.pid > 0) return { ...lock, steps: lock.steps || [] };
  } catch { /* not a lock */ }
  return { unreadable: true };
}

// What keeps a lock: 'unreadable', 'owner', the step that still runs, or null when nothing does.
function heldBy(lock) {
  if (lock.unreadable) return 'unreadable';
  if (isLive(lock)) return 'owner';
  return lock.steps.find(isLive) || null;
}

// holder <file>: what keeps that lock now, as in heldBy, or null.
function holder(file) { const lock = read(file); return lock && heldBy(lock); }

// acquire <file> for this process: { lock } or { holder, by }, with by as in heldBy.
function acquire(file, started = startOf(process.pid)) {
  if (!started) throw new Error("this process's own start time can't be read, so it can't hold a lock");
  const mine = { pid: process.pid, started, steps: [] };
  const write = () => writeWhole(file, JSON.stringify(mine, null, 2) + '\n');
  const temp = `${file}.${process.pid}.new`;
  fs.writeFileSync(temp, JSON.stringify(mine, null, 2) + '\n');
  try {
    for (;;) {
      // A link, unlike a rename, fails when the file is there, and the file is whole from the start.
      try { fs.linkSync(temp, file); break; } catch (e) { if (e.code !== 'EEXIST') throw e; }
      const holder = read(file);
      if (!holder) continue; // released just now
      const by = heldBy(holder);
      if (by) return { holder, by };
      // Nobody has it any more. Several may find that at once: the lock on replacing this very holder
      // picks one, and whoever gets that lock late sees that the holder has already changed.
      const id = crypto.createHash('sha1').update(`${holder.pid} ${holder.started}`).digest('hex').slice(0, 12);
      const claim = acquire(`${file}.after-${id}`, started);
      if (!claim.lock) return claim;
      try {
        const now = read(file);
        if (!now || now.pid !== holder.pid || now.started !== holder.started) continue;
        write();
        break;
      } finally { claim.lock.release(); }
    }
  } finally { remove(temp); }
  return { lock: {
    // A step counts from the moment its id is known; its start time takes a little longer to look up.
    addStep(name, pid) {
      const step = { name, pid, started: null };
      mine.steps.push(step);
      write();
      step.started = startOf(pid) || null;
      write();
    },
    removeStep(name) { mine.steps = mine.steps.filter((s) => s.name !== name); write(); },
    release() { remove(file); },
  } };
}

module.exports = { acquire, holder, patiently, writeWhole, remove, startOf, sleep };
