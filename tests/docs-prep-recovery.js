// Called by worktree-prep-tests.sh in its disposable Git project.
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { docs } = require('../runner/command-report.js');
const { places } = require('../runner/common.js');
const { copyIgnored, setupResult } = require('../runner/worktree-prep.js');

async function test(main) {
  const at = places(main, 'docs-recovery');
  const c = { id: 'recovery' };
  const rows = [{ t: { state: 'merged', work_branch: 'work' }, state: {} }];
  const steps = [];
  let saved;
  const scheduler = {
    main, log() {},
    lock: {
      addStep(name, pid) { assert.ok(pid); steps.push(name); },
      removeStep(name) { steps.push('removed ' + name); },
    },
    save() {
      if (c.docs_prepared) throw new Error('simulated interruption');
      saved = JSON.parse(JSON.stringify(c));
    },
  };
  const settings = {
    worktree_copy: ['.env.local'],
    worktree_setup: 'echo initialized >> .env.local',
    get roles() { throw new Error('reached worker'); },
  };
  await assert.rejects(docs(scheduler, c, rows, settings), /simulated interruption/);
  assert.deepEqual(steps, ['worktree-setup', 'removed worktree-setup']);
  assert.equal(saved.docs_setup_started, true);
  const file = path.join(at.worktree, '.env.local');
  fs.appendFileSync(file, 'after setup\n');
  const expected = fs.readFileSync(file, 'utf8');
  assert.match(expected, /initialized/);
  scheduler.save = () => {};
  await assert.rejects(docs(scheduler, saved, rows, settings), /reached worker/);
  assert.equal(saved.docs_prepared, true);
  assert.equal(fs.readFileSync(file, 'utf8'), expected);
  assert.equal(steps.length, 2);

  const tmp = path.join(at.folder, 'interrupted');
  fs.mkdirSync(tmp);
  // Directory junctions also exercise linked destinations on Windows
  // installations where creating file symlinks requires extra privileges.
  fs.symlinkSync(tmp, path.join(at.worktree, 'local-assets'), 'junction');
  const problems = [];
  const copied = copyIgnored({ main, worktree: at.worktree, entries: ['local-assets'], problems, log: scheduler.log });
  assert.deepEqual(copied, []);
  assert.ok(problems.some(p => p.includes('linked')));
  assert.deepEqual(fs.readdirSync(tmp), []);
  fs.writeFileSync(path.join(tmp, 'worktree-setup.automated.tmp'), 'partial output');
  assert.throws(() => setupResult(tmp, 'unknown', scheduler.log, settings),
    e => e.problems[0].includes('partial output') && e.problems[1].endsWith('.automated.tmp'));
}

test(process.argv[2]).catch(e => { console.error(e); process.exitCode = 1; });
