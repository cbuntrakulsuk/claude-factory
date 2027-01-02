// fake-gh.js: stands in for the gh CLI in the ticket runner's tests (FACTORY_GH_BIN).
// It serves issues from $FAKE_GH/<number>.json: { number, title, body, parent? }, and adds every call to
// $FAKE_GH/calls.txt. Only scheduler tests enable issue changes with FAKE_BOARD.
'use strict';
const fs = require('fs');
const path = require('path');
const folder = process.env.FAKE_GH;
const args = process.argv.slice(2);
fs.appendFileSync(path.join(folder, 'calls.txt'), args.join(' ') + '\n');
const fail = (text) => { process.stderr.write(text + '\n'); process.exit(1); };
const issue = (n) => {
  try { return JSON.parse(fs.readFileSync(path.join(folder, `${n}.json`), 'utf8')); } catch { return fail(`GraphQL: Could not resolve to an issue or pull request with the number of ${n}.`); }
};
const parent = /^repos\/\{owner\}\/\{repo\}\/issues\/(\d+)\/parent$/.exec(args[1] || '');
const blockedBy = /^repos\/\{owner\}\/\{repo\}\/issues\/(\d+)\/dependencies\/blocked_by$/.exec(args[1] || '');
if (args[0] === 'issue' && args[1] === 'view' && args[3] === '--json') {
  const found = issue(args[2]);
  console.log(JSON.stringify(Object.fromEntries(args[4].split(',').map((f) => [f, f === 'state' ? (found.state || 'open') : found[f]]))));
} else if (args[0] === 'api' && blockedBy) {
  const found = issue(blockedBy[1]);
  if (found.dependenciesUnavailable) fail('gh: Service Unavailable (HTTP 503)');
  const numbers = (found.blocked_by || []).map(Number);
  console.log(args.includes('--jq') ? numbers.join('\n') : JSON.stringify(numbers.map((number) => ({ number }))));
} else if (args[0] === 'api' && parent && args[2] === '--jq' && args[3] === '.number' && args.length === 4) {
  const found = issue(parent[1]);
  if (!found.parent) fail('gh: Not Found (HTTP 404)');
  console.log(found.parent);
} else if (process.env.FAKE_BOARD && args[0] === 'issue') {
  const n = args[2], found = issue(n);
  if (args[1] === 'edit') {
    if (found.waitForRelease) {
      for (let i = 0; !fs.existsSync(path.join(folder, 'release')); i++) {
        if (i === 100) fail('scheduler did not release the edit');
        Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
      }
    }
    if (found.reject) fail('label unavailable');
    const values = flag => args.includes(flag) ? args[args.indexOf(flag) + 1].split(',') : [];
    found.labels = found.labels.filter(l => !values('--remove-label').includes(l)).concat(values('--add-label'));
  } else if (args[1] === 'comment') (found.comments ||= []).push(args[4]);
  else if (args[1] === 'close') {
    if (found.rejectClose) fail('closure denied');
    found.state = 'closed';
  }
  else fail('unknown issue call');
  fs.writeFileSync(path.join(folder, n + '.json'), JSON.stringify(found));
  if (found.lost && args[1] === 'comment') fail('response lost');
} else if (process.env.FAKE_BOARD && args[0] === 'api') {
  const [, n, action] = args[1].match(/issues\/(\d+)\/(comments|sub_issues)$/);
  const found = issue(n);
  console.log(action === 'comments' ? (found.comments || []).join('\n') : JSON.stringify([found.children.map(issue)]));
} else fail(`fake gh: not a call a runner may make: ${args.join(' ')}`);
