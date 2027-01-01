// judgments.js: the three things a ticket runner can't work out by itself: a ticket's level, whether to
// test it, and which suite failures are new. Each is settled by the settings or an issue label when they
// do, else by one short question to the `runner` engine, whose answer must have a fixed JSON shape. After
// two bad answers the careful choice is made: complex, tested, and the failure is new.
//
// Every function returns what goes in state.json: the judgment and its reason. They take a judge:
//   ask(question, task, schema)  one call; resolves to the answer's JSON, or throws. An error with
//                                outOfUsage set isn't a bad answer: it is passed on
//   note(text)                   something the user should read in the report
'use strict';

const TRIES = 2;
const text = { type: 'string' };
const shape = (properties) => ({ type: 'object', additionalProperties: false,
  properties: { ...properties, reason: text }, required: [...Object.keys(properties), 'reason'] });
const isText = (value) => typeof value === 'string' && value.trim() !== '';

// The answer, or null after two bad ones; why holds what was wrong with the last.
async function answerTo(judge, { question, rules, material, schema, valid }) {
  const task = `QUESTION: ${question}\n\n${rules}\n\n---\n\n${material}\n`;
  let why;
  for (let i = 0; i < TRIES; i++) {
    try {
      const answer = await judge.ask(question, task, schema);
      if (answer && typeof answer === 'object' && isText(answer.reason) && valid(answer)) return { answer };
      why = 'not the shape asked for';
    } catch (e) {
      if (e.outOfUsage) throw e; // no answer, rather than a bad one
      why = e.message;
    }
  }
  return { answer: null, why };
}
function careful(judge, choice, why) {
  judge.note(`The runner engine gave no usable answer twice, so the careful choice was made: ${choice}. Last problem: ${why}`);
  return `no usable answer from the runner engine twice; careful choice (${why})`;
}
const hasLabel = (ticket, name) => (ticket.labels || []).some((l) => l.name === name);
// Long text, without its middle: names come first in some output, and the totals last. Of the middle, the
// lines that look like failures are kept, up to a limit; complete says whether all of those are in.
const FAILURE_LINE = /fail|error|exception|panic|not ok|[✗✕✖×]/i;
function cut(long, length = 60000, most = 30000) {
  if (long.length <= length) return { text: long, complete: true };
  const head = Math.floor(length / 4), tail = length - head;
  const lines = long.slice(head, -tail).split(/\r?\n/).filter((l) => FAILURE_LINE.test(l)).join('\n');
  return { complete: lines.length <= most, text: `${long.slice(0, head)}\n[... ${long.length - length} characters left out, except ` +
    `these lines ...]\n${lines.slice(0, most)}\n[... the end of the output follows ...]\n${long.slice(-tail)}` };
}
const ticketText = (ticket) => `Ticket #${ticket.number}: ${ticket.title}\n` +
  `Labels: ${(ticket.labels || []).map((l) => l.name).join(', ') || 'none'}\n\n${ticket.body}`;

// ---------------------------------------------------------------------------------------------
const LEVEL_RULES = `Is this ticket simple or complex? It decides which engine works on it. Judge from the issue (title, body,
acceptance criteria, labels) and the code it names.

1. **Complex** when the ticket touches any of: game rules or logic (scoring, missions, conditions,
   anything under a rules folder), networking or multiplayer sync, shaders or rendering code, save data
   or migrations, code shared by many systems, or more than one system at once; or when it has
   more than about five acceptance criteria, or says it needs design decisions.
2. **Simple** when it is contained: tuning numbers, data or config, placing assets or decals, text, one
   isolated script or component, a change that follows an existing pattern the ticket points to.
3. When unsure, complex.`;

async function level(judge, settings, ticket) {
  const levels = Object.entries(settings.roles || {})
    .some(([role, engine]) => role !== 'runner' && engine && typeof engine === 'object');
  if (!levels) return { level: null, level_reason: 'no role has an engine per level' };
  for (const name of ['complex', 'simple']) { // with both labels, the careful one
    if (hasLabel(ticket, `factory:${name}`)) return { level: name, level_reason: `label factory:${name}` };
  }
  const { answer, why } = await answerTo(judge, { question: 'level', rules: LEVEL_RULES, material: ticketText(ticket),
    schema: shape({ level: { type: 'string', enum: ['simple', 'complex'] } }),
    valid: (a) => ['simple', 'complex'].includes(a.level) });
  return answer ? { level: answer.level, level_reason: answer.reason }
    : { level: 'complex', level_reason: careful(judge, 'the ticket counts as complex', why) };
}

// ---------------------------------------------------------------------------------------------
const TESTING_RULES = `Should a tester try this ticket out, or is it left to a person? The ticket is implemented, and someone has
to go through its WHAT TO TEST list. The tester is an agent that runs the program.

1. Read the WHAT TO TEST steps. A step is **checkable** when a tester could see the result without a
   person's judgment, using the ways **Testing** in the Project section gives: a number, a rule's outcome,
   a state change, a spawned or removed object, an event, a message, a switch turning something on or
   off. A step is **for a person** when it is about how something looks, feels or sounds, about timing or
   smoothness, or needs several players or devices (**Testing** names what it treats as NEEDS HUMAN).
2. Tested when at least half the steps are checkable, or when the ticket changes game rules, numbers or
   logic (anything under a rules folder, a scoring or mission change, a new condition).
3. Not tested otherwise. When unsure, tested.`;

// changed: the files the ticket's commits touch. whatToTest: the implementer's list, as it wrote it.
async function testing(judge, settings, ticket, { whatToTest, changed }) {
  if (settings.mode !== 'auto') return { tested: settings.mode === 'full', test_reason: `${settings.mode} mode` };
  for (const [name, tested] of [['factory:test', true], ['factory:no-test', false]]) { // with both, the careful one
    if (hasLabel(ticket, name)) return { tested, test_reason: `label ${name}` };
  }
  const material = `${ticketText(ticket)}\n\nWHAT TO TEST:\n${whatToTest.join('\n') || '(the implementer gave no list)'}\n\n` +
    `CHANGED FILES:\n${cut(changed).text}`;
  const { answer, why } = await answerTo(judge, { question: 'testing', rules: TESTING_RULES, material,
    schema: shape({ tested: { type: 'boolean' } }), valid: (a) => typeof a.tested === 'boolean' });
  return answer ? { tested: answer.tested, test_reason: answer.reason }
    : { tested: true, test_reason: careful(judge, 'the ticket is tested', why) };
}

// ---------------------------------------------------------------------------------------------
const failureRules = (baseline) => `The project's automated test suite fails after a ticket was implemented. Which failures are new?

1. Work out which tests failed from the OUTPUT. A build, import or setup error that stopped tests from
   running counts as a failure too.
2. ${baseline
    ? `A failure is **old** when it also fails in the BASELINE, the same suite at the commit the ticket started
   from. Compare the tests' names and their errors, not line numbers or times.`
    : `A failure is **old** when it is one of the known failures listed under **Testing** in the Project section.
   If none are listed there, every failure is new.`}
3. Every other failure is **new**. When unsure, new. If part of the output was left out and the failures you
   can see don't add up to the number it reports, add "failures in the part left out" as a new one.

Give each failure as the test's name and the first line of its error. The suite failed, so at least one
failure belongs in one of the two lists.`;

// output and baseline: what the suite printed, its exit code first. baseline: null when none was kept.
async function failures(judge, { output, baseline, outputFile }) {
  const names = { type: 'array', items: text };
  const areNames = (list) => Array.isArray(list) && list.every(isText);
  const sent = cut(output);
  const material = `OUTPUT:\n${sent.text}${baseline === null ? '' : `\n\n---\n\nBASELINE:\n${cut(baseline).text}`}`;
  const { answer, why } = await answerTo(judge, { question: 'failures', rules: failureRules(baseline !== null), material,
    schema: shape({ new_failures: names, old_failures: names }),
    valid: (a) => areNames(a.new_failures) && areNames(a.old_failures) && a.new_failures.length + a.old_failures.length > 0 });
  if (!answer) {
    return { suite: 'fail', suite_failures: [`The suite's failures, all taken as new: see ${outputFile}`], suite_old_failures: [],
      suite_reason: careful(judge, "the suite's failures count as new", why) };
  }
  const added = [...answer.new_failures,
    ...(sent.complete ? [] : [`The output is too long to judge whole, so it counts as having a new failure: see ${outputFile}`])];
  return { suite: added.length ? 'fail' : 'pass', suite_failures: added,
    suite_old_failures: answer.old_failures, suite_reason: answer.reason };
}

module.exports = { level, testing, failures };
