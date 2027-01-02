#!/usr/bin/env node
// shutdown-guard.js: turn the computer off when a factory run ends, or when it stops making progress.
//
// Usage (from inside the project's git repository):
//   node shutdown-guard.js arm [--idle 90m] [--grace 120s]   start the guard, detached from the caller
//   node shutdown-guard.js now [--reason <text>]             shut down after the grace period
//   node shutdown-guard.js cancel                            stop the guard and any shutdown it scheduled
//   node shutdown-guard.js status                            print the guard's state
//
// The guard is its own process, so it still works when the Claude Code session that armed it stops,
// crashes or runs out of usage. It shuts down when:
//   - `now` is called (the orchestrator does this at the end of the run, finished or stopped), or
//   - nothing under .factory/runs/ has changed for --idle (default 90m). Every step writes its event
//     stream there as it works, and the orchestrator writes state.json after every step, so a quiet
//     folder means the run is stuck: a hung session, a permission prompt nobody answers, or an
//     orchestrator that ran out of usage itself.
// Before shutting down it waits --grace (default 120s). On Windows the wait is the system's own
// (shutdown /s /t), which warns on screen and can also be stopped with `shutdown /a`.
//
// Files, under .factory/runs/: shutdown.json (the guard's state), shutdown.log (what it did and why),
// shutdown.now and shutdown.cancel (signals to the guard).
//
// Every command prints one JSON line. Environment: FACTORY_SHUTDOWN_CMD replaces the shutdown
// command (run by the shell; the tests use it), FACTORY_SHUTDOWN_EXE replaces only shutdown.exe on
// Windows (a .js file is run with node; the tests use it), FACTORY_SHUTDOWN_POLL is the check interval
// in seconds (default 5).

'use strict';
const fs = require('fs');
const path = require('path');
const { spawnSync, execFileSync } = require('child_process');
const { startDetached } = require('./common.js');
const { writeWhole } = require('./process-lock.js');

const SELF = path.resolve(__filename);
const POLL_S = Number(process.env.FACTORY_SHUTDOWN_POLL) || 5;
const OWN_FILES = new Set(['shutdown.json', 'shutdown.log', 'shutdown.now', 'shutdown.cancel', '.gitignore', 'notices']);

function die(msg) { process.stderr.write(`shutdown-guard: ${msg}\n`); process.exit(2); }
function print(obj) { process.stdout.write(JSON.stringify(obj) + '\n'); }

function parseDuration(text, flag) { // 90, 90m, 120s, 2h -> seconds (a bare number is minutes)
  const m = /^(\d+(?:\.\d+)?)([smh]?)$/.exec(String(text).trim());
  if (!m) die(`${flag} needs a duration like 90m, 120s or 2h, not '${text}'`);
  const n = Number(m[1]);
  return Math.round(m[2] === 's' ? n : m[2] === 'h' ? n * 3600 : n * 60);
}

function parseArgs(argv) {
  const opts = { idle: 90 * 60, grace: 120, reason: '', runs: '' };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i], v = argv[i + 1];
    const need = () => { if (v === undefined) die(`${a} needs a value`); i++; return v; };
    if (a === '--idle') opts.idle = parseDuration(need(), a);
    else if (a === '--grace') opts.grace = parseDuration(need(), a);
    else if (a === '--reason') opts.reason = need();
    else if (a === '--runs') opts.runs = need();
    else if (a === '--armed-pid') opts.armedPid = Number(need());
    else die(`unknown option: ${a}`);
  }
  return opts;
}

function runsDir(given) {
  if (given) return path.resolve(given);
  let root;
  try { root = execFileSync('git', ['rev-parse', '--show-toplevel'], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim(); }
  catch { die('not inside a git repository'); }
  return path.join(root, '.factory', 'runs');
}

const now = () => Date.now();
const iso = (ms) => new Date(ms).toISOString();
function readJson(file) { try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch { return null; } }
function writeJson(file, obj) { writeWhole(file, JSON.stringify(obj, null, 2) + '\n'); }
function alive(pid) { if (!pid) return false; try { process.kill(pid, 0); return true; } catch (e) { return e.code === 'EPERM'; } }
function rm(file) { try { fs.unlinkSync(file); } catch { /* not there */ } }

// The newest modification time of any file under dir, the guard's own files left out.
function newestChange(dir) {
  let newest = 0;
  const walk = (d, top) => {
    let entries;
    try { entries = fs.readdirSync(d, { withFileTypes: true }); } catch { return; }
    for (const e of entries) {
      if (top && OWN_FILES.has(e.name)) continue;
      const p = path.join(d, e.name);
      if (e.isDirectory()) walk(p, false);
      else { try { newest = Math.max(newest, fs.statSync(p).mtimeMs); } catch { /* gone */ } }
    }
  };
  walk(dir, true);
  return newest;
}

function shutdownExe(...args) {
  const exe = process.env.FACTORY_SHUTDOWN_EXE || 'shutdown.exe', options = { stdio: 'ignore', windowsHide: true };
  return (exe.endsWith('.js') ? spawnSync(process.execPath, [exe, ...args], options) : spawnSync(exe, args, options)).status === 0;
}

function osShutdown(graceS, reason) {
  // Returns { scheduled: true } when the system itself counts down the grace period (Windows).
  if (process.env.FACTORY_SHUTDOWN_CMD) {
    const r = spawnSync(process.env.FACTORY_SHUTDOWN_CMD, { shell: true, stdio: 'ignore',
      env: { ...process.env, FACTORY_SHUTDOWN_REASON: reason } });
    return { ok: r.status === 0, how: 'FACTORY_SHUTDOWN_CMD' };
  }
  if (process.platform === 'win32') {
    const msg = `Factory: ${reason}. Shutting down. To stop it, run: shutdown /a`.slice(0, 500);
    return { ok: shutdownExe('/s', '/t', String(graceS), '/c', msg), how: 'shutdown /s', scheduled: true };
  }
  if (process.platform === 'darwin') {
    const r = spawnSync('osascript', ['-e', 'tell application "System Events" to shut down'], { stdio: 'ignore' });
    return { ok: r.status === 0, how: 'System Events' };
  }
  for (const [cmd, args] of [['systemctl', ['poweroff']], ['shutdown', ['-h', 'now']], ['loginctl', ['poweroff']]]) {
    const r = spawnSync(cmd, args, { stdio: 'ignore' });
    if (r.status === 0) return { ok: true, how: `${cmd} ${args.join(' ')}` };
  }
  return { ok: false, how: 'systemctl poweroff / shutdown -h now' };
}

// ---------------------------------------------------------------------------------------------
// The guard itself: a loop in a detached process.
// ---------------------------------------------------------------------------------------------
function watch(dir, opts) {
  const stateFile = path.join(dir, 'shutdown.json');
  const logFile = path.join(dir, 'shutdown.log');
  const nowFile = path.join(dir, 'shutdown.now');
  const cancelFile = path.join(dir, 'shutdown.cancel');
  const log = (line) => { try { fs.appendFileSync(logFile, `${iso(now())} ${line}\n`); } catch { /* best effort */ } };
  const armedAt = now();
  const setState = (extra) => writeJson(stateFile, { pid: process.pid, armed_at: iso(armedAt), idle_s: opts.idle, grace_s: opts.grace, ...extra });
  setState({ status: 'armed' });
  log(`armed: shut down when the run ends, or after ${opts.idle}s with no change under ${dir}`);

  let lastIdleCheck = 0, lastChange = armedAt;
  const superseded = () => (readJson(stateFile) || {}).pid !== process.pid;
  const cancelled = () => {
    if (!fs.existsSync(cancelFile)) return false;
    rm(cancelFile);
    return true;
  };

  const trigger = (reason) => {
    log(`shutting down in ${opts.grace}s: ${reason}`);
    setState({ status: 'shutting_down', reason, at: iso(now() + opts.grace * 1000) });
    rm(nowFile);
    if (process.platform === 'win32' && !process.env.FACTORY_SHUTDOWN_CMD) {
      // cancel writes its file and then reads the state set above. So either it sees that state and runs
      // shutdown /a itself, or one of these two looks sees its file.
      if (cancelled()) { log('cancelled'); setState({ status: 'cancelled' }); process.exit(0); }
      const r = osShutdown(opts.grace, reason);
      if (cancelled()) {
        const aborted = r.ok && shutdownExe('/a');
        log(`cancelled while it was being scheduled${aborted ? '; aborted with shutdown /a' : ''}`);
        setState({ status: 'cancelled' });
        process.exit(0);
      }
      log(r.ok ? `scheduled with ${r.how}` : `could not shut down (${r.how} failed)`);
      setState({ status: r.ok ? 'scheduled' : 'failed', reason });
      process.exit(0);
    }
    const end = now() + opts.grace * 1000;
    const wait = () => {
      if (superseded()) process.exit(0);
      if (cancelled()) { log('cancelled during the grace period'); setState({ status: 'cancelled' }); process.exit(0); }
      if (now() < end) return setTimeout(wait, 1000);
      const r = osShutdown(0, reason);
      log(r.ok ? `shutdown started with ${r.how}` : `could not shut down (${r.how} failed)`);
      setState({ status: r.ok ? 'shut_down' : 'failed', reason });
      process.exit(0);
    };
    wait();
  };

  const tick = () => {
    if (superseded()) { log('replaced by another guard'); process.exit(0); }
    if (cancelled()) { log('cancelled'); setState({ status: 'cancelled' }); process.exit(0); }
    if (fs.existsSync(nowFile)) {
      let reason = 'the run ended';
      try { reason = fs.readFileSync(nowFile, 'utf8').trim() || reason; } catch { /* keep default */ }
      const targeted = /^(\d+)\n([\s\S]*)$/.exec(reason);
      if (!targeted || Number(targeted[1]) === process.pid) return trigger(targeted ? targeted[2] : reason);
      rm(nowFile);
    }
    if (now() - lastIdleCheck >= Math.min(30, opts.idle / 4) * 1000) {
      lastIdleCheck = now();
      lastChange = Math.max(lastChange, newestChange(dir));
      const quietS = Math.floor((now() - lastChange) / 1000);
      if (quietS >= opts.idle) {
        const quiet = quietS >= 120 ? `${Math.round(quietS / 60)} minutes` : `${quietS} seconds`;
        return trigger(`no progress for ${quiet} (last change ${iso(lastChange)}); the run looks stuck`);
      }
    }
    setTimeout(tick, POLL_S * 1000);
  };
  tick();
}

// ---------------------------------------------------------------------------------------------
// Commands.
// ---------------------------------------------------------------------------------------------
const [cmd, ...rest] = process.argv.slice(2);
const opts = parseArgs(rest);
const dir = runsDir(opts.runs);
const stateFile = path.join(dir, 'shutdown.json');

if (cmd === '_watch') {
  watch(dir, opts);
} else if (cmd === 'arm') {
  fs.mkdirSync(dir, { recursive: true });
  if (!fs.existsSync(path.join(dir, '.gitignore'))) fs.writeFileSync(path.join(dir, '.gitignore'), '*\n');
  rm(path.join(dir, 'shutdown.now'));
  rm(path.join(dir, 'shutdown.cancel'));
  const note = path.join(dir, 'shutdown.job');
  let pid;
  try { pid = startDetached([SELF, '_watch', '--runs', dir, '--idle', `${opts.idle}s`, '--grace', `${opts.grace}s`], note); }
  catch (e) { print({ ok: false, problem: e.message }); process.exit(1); }
  finally { rm(note); }
  // The new guard writes shutdown.json with its pid, which tells an older guard to stop.
  const deadline = now() + 10000;
  const pause = new Int32Array(new SharedArrayBuffer(4));
  while (now() < deadline && (readJson(stateFile) || {}).pid !== pid) Atomics.wait(pause, 0, 0, 100);
  const s = readJson(stateFile) || {};
  if (s.pid !== pid) { print({ ok: false, problem: 'the guard did not start' }); process.exit(1); }
  print({ ok: true, status: 'armed', pid, idle_s: opts.idle, grace_s: opts.grace, state_file: stateFile });
} else if (cmd === 'now') {
  const s = readJson(stateFile);
  const reason = opts.reason || 'the run ended';
  if (opts.armedPid && (s?.pid !== opts.armedPid || !alive(s.pid) || s.status !== 'armed')) {
    print({ ok: false, problem: 'the requested guard is no longer armed' });
    process.exit(1);
  }
  if (!s || !alive(s.pid) || s.status !== 'armed') {
    // No guard running: start one, so the grace period still runs in a process of its own.
    const r = spawnSync(process.execPath, [SELF, 'arm', '--runs', dir, '--idle', `${opts.idle}s`, '--grace', `${opts.grace}s`], { encoding: 'utf8' });
    if (r.status !== 0) { process.stdout.write(r.stdout || ''); process.exit(1); }
  }
  fs.writeFileSync(path.join(dir, 'shutdown.now'), (opts.armedPid ? opts.armedPid + '\n' : '') + reason + '\n');
  const g = (readJson(stateFile) || {}).grace_s;
  print({ ok: true, status: 'shutting_down', reason, grace_s: g, cancel: `node "${SELF}" cancel` });
} else if (cmd === 'cancel') {
  let aborted = false;
  fs.mkdirSync(dir, { recursive: true });
  fs.writeFileSync(path.join(dir, 'shutdown.cancel'), 'cancel\n');
  const s = readJson(stateFile); // after the file is there: see trigger
  rm(path.join(dir, 'shutdown.now'));
  if (s && ['shutting_down', 'scheduled'].includes(s.status) && process.platform === 'win32' && !process.env.FACTORY_SHUTDOWN_CMD) {
    aborted = shutdownExe('/a');
  }
  if (s) writeJson(stateFile, { ...s, status: 'cancelled' });
  try { fs.appendFileSync(path.join(dir, 'shutdown.log'), `${iso(now())} cancelled by the user\n`); } catch { /* best effort */ }
  print({ ok: true, status: 'cancelled', was: s ? s.status : 'not armed', aborted_scheduled: aborted });
} else if (cmd === 'status') {
  const s = readJson(stateFile);
  if (!s) print({ ok: true, status: 'not armed' });
  else print({ ok: true, ...s, running: alive(s.pid) });
} else {
  const lines = fs.readFileSync(SELF, 'utf8').split('\n').slice(1);
  const end = lines.findIndex((l) => !l.startsWith('//'));
  process.stdout.write(lines.slice(0, end).map((l) => l.replace(/^\/\/ ?/, '')).join('\n') + '\n');
  process.exit(cmd ? 2 : 0);
}
