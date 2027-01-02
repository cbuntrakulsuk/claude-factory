// fake-tree.js: stands in for something a worker started, for the tests that end a step early.
// Usage: node fake-tree.js [--again] <file> [<command> [<argument>...]]
// Writes its process id and start time to <file>.pids, for survivors.js.
// Adds a dot to <file> five times a second, so a test can see whether it still runs, and starts the
// command, if any; with --again, 40 times, one every 300 ms. It ends by itself after 10 minutes, so a failing
// test leaves nothing behind for long, and then writes a file named expired beside <file>: a test that finds
// none knows that this was ended.
'use strict';
const fs = require('fs');
const path = require('path');
const argv = process.argv.slice(2);
let left = argv[0] === '--again' ? 40 : 1;
if (left > 1) argv.shift();
const [file, command, ...args] = argv;
try { fs.appendFileSync(file + '.pids', `${process.pid} ${Math.round(Date.now() - process.uptime() * 1000)}\n`); } catch { /* the folder may be gone */ }
const start = () => {
  if (command && left-- > 0) require('child_process').spawn(command, args, { stdio: 'ignore', windowsHide: true });
};
start();
setInterval(start, 300);
setInterval(() => fs.appendFileSync(file, '.'), 200);
setTimeout(() => { fs.writeFileSync(path.join(path.dirname(file), 'expired'), ''); process.exit(); }, 600000);
