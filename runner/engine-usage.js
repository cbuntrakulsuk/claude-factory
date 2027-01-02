// engine-usage.js: which engines ran out of usage across the runners of one project.
//
// Every step reads the current generation of shared outages. Resume starts a new generation so an
// in-flight step from before the reset cannot overwrite an outage reported after it.
'use strict';
const fs = require('fs');
const path = require('path');
const { randomUUID } = require('crypto');
const locks = require('./process-lock.js');
const { readJson, withoutSecrets } = require('./common.js');

const folderOf = (main) => path.join(main, '.factory', 'runs', 'engines-out');
const generationFile = (main) => path.join(folderOf(main), 'generation.json');
const engineName = /^[A-Za-z0-9][A-Za-z0-9._-]*$/;

function generation(main) {
  const value = readJson(generationFile(main))?.generation;
  return typeof value === 'string' && /^[0-9a-f-]{36}$/.test(value) ? value : 'initial';
}

// { engine: { why, step, ticket, at } }
function sharedOut(main, current = generation(main)) {
  const folder = path.join(folderOf(main), current);
  let names = [];
  try { names = fs.readdirSync(folder); } catch { return Object.create(null); }
  const out = Object.create(null);
  for (const name of names) {
    if (!name.endsWith('.json')) continue;
    const record = readJson(path.join(folder, name));
    const engine = record && record.engine;
    if (typeof engine !== 'string' || !engineName.test(engine) || name !== `${engine}.json`) continue;
    out[engine] = record;
  }
  return out;
}

function markOut(main, current, engine, { why, step, ticket }) {
  if (!engineName.test(engine) || current !== generation(main)) return;
  const folder = path.join(folderOf(main), current);
  fs.mkdirSync(folder, { recursive: true });
  const record = { engine, why: why ? withoutSecrets(why) : null, step: step || null, ticket, at: new Date().toISOString() };
  locks.writeWhole(path.join(folder, `${engine}.json`), JSON.stringify(record) + '\n');
  return record;
}

function clearOut(main) {
  fs.mkdirSync(folderOf(main), { recursive: true });
  locks.writeWhole(generationFile(main), JSON.stringify({ generation: randomUUID() }) + '\n');
}

module.exports = { generation, sharedOut, markOut, clearOut };
