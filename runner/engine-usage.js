// engine-usage.js: which engines ran out of usage across the runners of one project.
//
// Each runner records an engine it found out of usage in .factory/runs/engines-out/<engine>.json, and reads
// the folder before every step, so the other runners switch to their fallbacks on their next step instead of
// each spending a call to find out. A request to the scheduler (queue or resume) clears it, as an engine may
// have usage again. Written whole, one file per engine, so runners never overwrite one another's record.
'use strict';
const fs = require('fs');
const path = require('path');
const locks = require('./process-lock.js');
const { readJson } = require('./common.js');

const folderOf = (main) => path.join(main, '.factory', 'runs', 'engines-out');
const fileOf = (main, engine) => path.join(folderOf(main), `${engine}.json`);

// { engine: { why, step, ticket, at } }
function sharedOut(main) {
  let names = [];
  try { names = fs.readdirSync(folderOf(main)); } catch { return {}; }
  const out = {};
  for (const name of names) {
    if (!name.endsWith('.json')) continue;
    const record = readJson(path.join(folderOf(main), name));
    const engine = record && record.engine;
    if (typeof engine !== 'string' || !engine) continue;
    out[engine] = record;
  }
  return out;
}

function markOut(main, engine, { why, step, ticket }) {
  fs.mkdirSync(folderOf(main), { recursive: true });
  const record = { engine, why: why || null, step: step || null, ticket, at: new Date().toISOString() };
  locks.writeWhole(fileOf(main, engine), JSON.stringify(record) + '\n');
  return record;
}

function clearOut(main) {
  let names = [];
  try { names = fs.readdirSync(folderOf(main)); } catch { return; }
  for (const name of names) if (name.endsWith('.json')) locks.remove(path.join(folderOf(main), name));
}

module.exports = { sharedOut, markOut, clearOut };
