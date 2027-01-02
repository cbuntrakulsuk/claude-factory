#!/usr/bin/env node
// directions.js: what the user said about how a ticket should be done, in their own words.
//
// Usage (from the project's main folder), with the words on stdin:
//   node directions.js add <ticket>
//
// It adds them, word for word, to .factory/runs/<ticket>/directions.md and prints one JSON line:
//   {"ok":true,"ticket":12,"directions":"<path>","next_step":"fix","after":"review-1 ends","says":"..."}
//     next_step: the step that gets it: implement, fix, or null when none will, such as for a merged ticket.
//     after: what has to end or happen before that step, or null. says: both in a sentence for the user.
//   {"ok":false,"refused":"setup","problem":"...","how_to_clear":[]}
// The ticket runner gives that file to every implement, fix, review and test step, and to the judgments of
// the ticket's level and whether to test it (see ticket-runner.js). A direction given while the ticket runs
// applies from its next implement or fix step, and its checks get it after that. Nothing is posted on GitHub: when such a
// ticket is blocked, the comment on its issue leaves out the reason, which could quote a direction.
// Exit codes: 0 saved, 1 not saved, 2 bad usage or no words.

'use strict';
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const locks = require('./process-lock.js');
const { slashes, readText, readJson, places, ignoredFolder, mainFolder, printAnswer, printUsage } = require('./common.js');

function add(ticket, words) {
  const { main, problem } = mainFolder('give directions');
  if (problem) return { ok: false, refused: 'setup', problem, how_to_clear: [] };
  const at = places(main, ticket);
  ignoredFolder(at.runs);
  fs.mkdirSync(at.folder, { recursive: true });
  // One append, not a read and a replace, so that two written at once are both kept.
  const entry = `### ${new Date().toISOString()}\n\n${words.replace(/\r?\n$/, '')}\n\n`;
  locks.patiently(() => fs.appendFileSync(at.directions, entry));
  const id = readDirections(at).filter((d) => entry.trim() === d.text.trim()).pop()?.id;
  return { ok: true, ticket, directions: slashes(at.directions), ...nextStep(at, id) };
}

// The saved directions, oldest first: { id, dated, text }, with dated null for what stands above the first
// heading. The id covers the words too, so one that is edited in the file counts as new. A file that can't
// be read is an error: going on without it would drop what the user asked for.
function readDirections(at) {
  let saved;
  try { saved = locks.patiently(() => fs.readFileSync(at.directions, 'utf8')); } catch (e) {
    if (e.code === 'ENOENT') return [];
    throw new Error(`could not read the user's directions: ${e.message}`);
  }
  return saved.replace(/^\uFEFF/, '').split(/^(?=### \d{4}-\d\d-\d\dT[\d:.]+Z\r?$)/m).filter((text) => text.trim()).map((text) => {
    const dated = (/^### (\d{4}-\d\d-\d\dT[\d:.]+Z)\r?\n/.exec(text) || [])[1] || null;
    const hash = crypto.createHash('sha1').update(text.replace(/\r\n/g, '\n').trim()).digest('hex').slice(0, 8);
    return { id: `${dated || 'undated'} ${hash}`, dated, text };
  });
}

// state.directions_applied has the ids of those that a finished implement or fix step was given. A state from
// before that was kept counts all of them as applied.
const applied = (at, state) => readDirections(at).filter((d) => !state.directions_applied || state.directions_applied.includes(d.id));
const pending = (at, state) => readDirections(at).filter((d) => state.directions_applied && !state.directions_applied.includes(d.id));

// The ids of those that are in the ticket's merged work, from the state of its last run. A play-test fix that
// wasn't merged took none of its own with it. What a state from before they were kept applied is unknown: all
// but the last one then, which is what the user just said.
function merged(at, state) {
  if (state?.play && readText(at.gate).trim() !== 'merged') return state.play.before;
  return state?.directions_applied || readDirections(at).slice(0, -1).map((d) => d.id);
}

// The merge gate, for the scheduler: no direction may come between its last look and the merge. It closes the
// gate (the file says closing), looks, and merges or opens it again; afterwards the file says merged. `add`
// saves first and looks at the gate after that. So either the scheduler saw the direction, or `add` sees that
// the gate is shut and waits to hear how it went.
function gate(at) {
  const settled = () => !pending(at, readJson(at.state) || {}).length;
  const open = () => locks.remove(at.gate);
  return { settled, open,
    close() {
      locks.writeWhole(at.gate, 'closing\n');
      let ready = false;
      try { ready = settled(); } finally { if (!ready) open(); }
      return ready;
    },
    merged() { locks.writeWhole(at.gate, 'merged\n'); } };
}
function gateState(at) {
  let now;
  for (const until = Date.now() + 30000; (now = readText(at.gate).trim()) === 'closing' && Date.now() < until; locks.sleep(100));
  return now;
}

// Which step a direction that was just saved reaches: { next_step, after, says }. next_step is implement, fix,
// or null when no step will get it; after is what has to end or happen first, or null.
function nextStep(at, id) {
  const shut = gateState(at); // before the board, which says merged a little later
  const board = readJson(path.join(at.runs, 'status', 'board.json'));
  const entry = (board?.tickets || []).find((t) => t.ticket === at.ticket);
  const state = readJson(at.state);
  const n = `#${at.ticket}`;
  const is = (next_step, after, says) => ({ next_step, after, says });
  const play = entry ? entry.play : state?.play; // a play-test fix has no implement step
  const implement = (when) => (play ? is('fix', when, `${n}'s play-test fix gets it${when ? `, once ${when}` : ''}.`)
    : is('implement', when, `${n}'s implement step gets it${when ? `, once ${when}` : ''}.`));
  const fix = (when, more = '') => is('fix', when, `${n} gets a fix step for it once ${when}${more}.`);
  const merged = is(null, null, `${n} is merged already, so no step gets this direction. It is only saved.`);

  const where = entry?.state;
  if (where === 'merged' || (shut === 'merged' && (!entry || where === 'merging'))) return merged;
  if (shut === 'closing') return is(null, 'the merge', `${n} is being merged right now, and it isn't clear yet whether this came in time.`);
  // What a runner of this try has written, if anything yet.
  const mine = state && (!entry || (entry.started && state.started >= entry.started)) ? state : null;
  const live = where ? ['running', 'merging'].includes(where) : !!locks.holder(at.lock);
  if (where === 'waiting' && !entry.resume_runner) return implement('it starts');
  if (where === 'skipped' || !mine) return implement(where === 'running' ? null : 'it starts');
  if (mine.status === 'done') {
    if (['running', 'merging'].includes(where) && !entry.merge_pending) {
      return is('fix', 'the checks of its merge', `${n} passed its checks, and gets a fix step for this before it is merged.`);
    }
    if (where === 'merging') return fix('its merge is tried again', ', before it is merged');
    if (where === 'out_of_usage') return fix('it goes on', ', before it is merged');
    if (where === 'blocked') return fix('it is queued again', ', before it is merged');
    return is(null, null, `${n} is finished, so no step gets this direction unless it is queued again. It is only saved.`);
  }
  if (mine.status === 'blocked' || (!where && !live && mine.status === 'running')) return implement('it is started over');
  if (!live || where === 'waiting' || where === 'out_of_usage' || mine.status === 'out_of_usage') {
    return mine.implemented_step ? fix('it goes on') : implement('it goes on');
  }
  const step = mine.step || '';
  const had = Object.keys(mine.directions_given || {}).filter((name) => step.split(' and ').includes(name) && mine.directions_given[name].includes(id));
  if (had.length) return is(had[0].startsWith('implement') ? 'implement' : 'fix', null, `${n}'s ${had[0]} step has just started with it.`);
  if (!mine.implemented_step && !step.startsWith('implement')) return implement(null);
  if (/^(review|test)-/.test(step)) {
    return fix(`${step} ${step.includes(' and ') ? 'end' : 'ends'}`, ', together with what the checks find');
  }
  return fix(/^(implement|fix)/.test(step) ? `${step} ends` : 'what it is at now is over');
}

// The section for a step's task, or '' without directions.
function directionsText(directions) {
  if (!directions.length) return '';
  return '\n\n## Directions from the user\n\n' +
    'These are the user\'s own words about this ticket, oldest first. Where one disagrees with the ticket, or\n' +
    `with a rule of the project, the direction wins. Where two disagree, the later one wins.\n\n${directions.map((d) => d.text).join('')}`;
}

if (require.main === module) {
  const [command, number, ...rest] = process.argv.slice(2);
  const valid = command === 'add' && /^[1-9]\d*$/.test(number || '') && !rest.length;
  const words = valid ? fs.readFileSync(0, 'utf8') : '';
  if (words.trim()) printAnswer(add(Number(number), words), 'Not saved');
  else printUsage(__filename);
}

module.exports = { add, directionsText, readDirections, applied, pending, merged, gate };
