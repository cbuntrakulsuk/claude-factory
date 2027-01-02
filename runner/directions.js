#!/usr/bin/env node
// directions.js: what the user said about how a ticket should be done, in their own words.
//
// Usage (from the project's main folder), with the words on stdin:
//   node directions.js add <ticket>
//
// It adds them, word for word, to .factory/runs/<ticket>/directions.md and prints one JSON line:
//   {"ok":true,"ticket":12,"directions":"<path>"}
//   {"ok":false,"refused":"setup","problem":"...","how_to_clear":[]}
// The ticket runner gives that file to every implement, fix, review and test step, and to the judgments of
// the ticket's level and whether to test it (see ticket-runner.js). Nothing is posted on GitHub: when such a
// ticket is blocked, the comment on its issue leaves out the reason, which could quote a direction.
// Exit codes: 0 saved, 1 not saved, 2 bad usage or no words.

'use strict';
const fs = require('fs');
const locks = require('./process-lock.js');
const { slashes, places, ignoredFolder, mainFolder, printAnswer, printUsage } = require('./common.js');

function add(ticket, words) {
  const { main, problem } = mainFolder('give directions');
  if (problem) return { ok: false, refused: 'setup', problem, how_to_clear: [] };
  const at = places(main, ticket);
  ignoredFolder(at.runs);
  fs.mkdirSync(at.folder, { recursive: true });
  // One append, not a read and a replace, so that two written at once are both kept.
  const entry = `### ${new Date().toISOString()}\n\n${words.replace(/\r?\n$/, '')}\n\n`;
  locks.patiently(() => fs.appendFileSync(at.directions, entry));
  return { ok: true, ticket, directions: slashes(at.directions) };
}

// The section for a step's task, or '' without directions. A file that can't be read is an error: going
// on without it would drop what the user asked for.
function directionsText(at) {
  let saved;
  try { saved = locks.patiently(() => fs.readFileSync(at.directions, 'utf8')); } catch (e) {
    if (e.code === 'ENOENT') return '';
    throw new Error(`could not read the user's directions: ${e.message}`);
  }
  return '\n\n## Directions from the user\n\n' +
    'These are the user\'s own words about this ticket, oldest first. Where one disagrees with the ticket, or\n' +
    `with a rule of the project, the direction wins. Where two disagree, the later one wins.\n\n${saved}`;
}

if (require.main === module) {
  const [command, number, ...rest] = process.argv.slice(2);
  const valid = command === 'add' && /^[1-9]\d*$/.test(number || '') && !rest.length;
  const words = valid ? fs.readFileSync(0, 'utf8') : '';
  if (words.trim()) printAnswer(add(Number(number), words), 'Not saved');
  else printUsage(__filename);
}

module.exports = { directionsText };
