// fake-tree.js: stands in for something a worker started, for the tests that end a step early.
// Usage: node fake-tree.js <file> [<command> [<argument>...]]
// Adds a dot to <file> five times a second, so a test can see whether it still runs, and starts the
// command, if any. It ends by itself after 60 s, so a failing test leaves nothing behind for long.
'use strict';
const fs = require('fs');
const [file, command, ...args] = process.argv.slice(2);
if (command) require('child_process').spawn(command, args, { stdio: 'ignore', windowsHide: true });
setInterval(() => fs.appendFileSync(file, '.'), 200);
setTimeout(() => process.exit(), 60000);
