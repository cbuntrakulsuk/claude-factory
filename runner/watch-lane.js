#!/usr/bin/env node
// watch-lane.js: the program of one pane in the herdr app's step grid (implement, review or test).
//
// Usage: node watch-lane.js <lane.json>
//
// herdr-pane.js starts it as the pane's own program (no shell, so no prompt and no typed command in
// the pane) and hands it each step by rewriting <lane.json>: { "seq": <n>, "log": "<step>.jsonl",
// "full": false, "at": <ms> }. On each new seq it stops the step it was showing, if still running,
// and runs watch-step.js --fresh for the new one, which prints under a "#<ticket> <step>" header
// below the last, so the pane's scrollback holds the run's history. It runs until the pane closes.

'use strict';
const fs = require('fs');
const path = require('path');
const { spawn } = require('child_process');

const laneFile = process.argv[2];
if (!laneFile) { console.error('usage: node watch-lane.js <lane.json>'); process.exit(2); }
const watcher = path.join(__dirname, 'watch-step.js');
const poll = Number(process.env.FACTORY_LANE_POLL_MS) || 300;

if (process.stdout.isTTY) process.stdout.write('\x1b[?25l'); // no cursor blinking in a view
let child = null, seq = null;
const born = Date.now();
const stop = () => { if (child) { child.kill(); child = null; } };
const quit = () => { stop(); if (process.stdout.isTTY) process.stdout.write('\x1b[?25h'); process.exit(0); };
process.on('SIGINT', quit);
process.on('SIGTERM', quit);
process.on('SIGHUP', quit);

function check() {
  let req;
  try { req = JSON.parse(fs.readFileSync(laneFile, 'utf8')); } catch { return; } // not written yet, or mid-write
  if (!req || !req.log || req.seq === seq) return;
  const first = seq === null;
  seq = req.seq;
  if (first && req.at && req.at < born - 30000) return; // left from an earlier run: wait for a new step
  stop();
  const a = [watcher, '--fresh', ...(req.at ? ['--since', String(req.at)] : []), ...(req.full ? ['--full'] : []), req.log];
  const c = spawn(process.execPath, a, { stdio: 'inherit', windowsHide: true });
  c.on('exit', () => { if (child === c) child = null; });
  child = c;
}

check();
setInterval(check, poll);
