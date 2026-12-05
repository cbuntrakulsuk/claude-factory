#!/usr/bin/env node
// watch-step.js: follow a factory step's live event stream and print it as readable text.
//
// Usage: node watch-step.js <path/to/<step>.jsonl> [--full] [--fresh] [--since <ms>] [--no-color]
//
// By default it shows the step's story: the worker's one-line progress notes, each with its time,
// a dim count of the tools used between notes, and a short final answer (one line per item, never
// whole paragraphs). When a worker goes several tool calls without a note, the first sentence of its
// latest thinking stands in for one.
// --full    show everything instead: thinking, messages, each tool call and a short view of its result.
// --fresh   wait for this run of the step: ignore a log or summary left by an earlier run with the
//           same name (a rerun), until the runner rewrites it. Use it when the watcher is started
//           before the step, as the orchestrator does in Claude Code's Terminal panel.
// --since   with --fresh, count files written from this time (milliseconds since 1970) instead of
//           from the watcher's start: for a watcher started a moment after it was asked for.
//
// --full shows the agent's thinking (when the stream carries it), what it says, each tool call
// (coloured by kind: reading, editing, running, agents), a short view of each tool result, permission
// refusals, background tasks and the final answer with its verdict highlighted. Both views wait for the log
// to appear, starts over if the runner recreates it (a rerun), and stops once the step's result
// arrives or the runner writes <step>.summary.json (a step that ended without a result).
// Colours follow NO_COLOR and --no-color.
//
// In the herdr app (HC_TERMINAL_ID set) it also reports the step's status to herdr, so the pane shows
// as working while the step runs and as done (or error) when it ends, with the latest note as its
// message. These are OSC 7501 sequences, which other terminals ignore; FACTORY_HC_STATUS=1 forces them.

'use strict';
const fs = require('fs');
const path = require('path');

const args = process.argv.slice(2);
const sinceAt = args.indexOf('--since');
const logPath = args.find((a, i) => !a.startsWith('--') && !(sinceAt >= 0 && i === sinceAt + 1));
if (!logPath) {
  console.error('usage: node watch-step.js <step>.jsonl [--full] [--fresh] [--since <ms>] [--no-color]');
  process.exit(2);
}
const color = !args.includes('--no-color') && !process.env.NO_COLOR;
const fresh = args.includes('--fresh');
const full = args.includes('--full');
const since = sinceAt >= 0 ? Number(args[sinceAt + 1]) : NaN;
const startedMs = Math.min(Date.now(), Number.isFinite(since) ? since : Infinity) - 1000; // slack for file-time rounding
// With --fresh, a file counts only once something wrote it after the watcher started.
const current = (p) => {
  try { const m = fs.statSync(p).mtimeMs; return !fresh || m >= startedMs; } catch { return false; }
};
const summaryPath = logPath.replace(/\.jsonl$/, '.summary.json');
const title = path.basename(path.dirname(path.resolve(logPath))) + ' ' + path.basename(logPath, '.jsonl');

// herdr app status: ESC ] 7501 ; state=<word>:app=factory:msg=<base64> ESC \
const reportStatus = Boolean(process.env.FACTORY_HC_STATUS || (process.env.HC_TERMINAL_ID && process.stdout.isTTY));
let lastStatus = '';
function status(state, msg) {
  if (!reportStatus) return;
  const text = String(msg || '').replace(/\s+/g, ' ').trim().slice(0, 120);
  const seq = '\x1b]7501;state=' + state + ':app=factory' +
    (text ? ':msg=' + Buffer.from(text).toString('base64') : '') + '\x1b\x5c';
  if (seq !== lastStatus) { process.stdout.write(seq); lastStatus = seq; }
}

// ---------------------------------------------------------------------------------------------
// Styles
// ---------------------------------------------------------------------------------------------
const sgr = (code) => (s) => (color ? '\x1b[' + code + 'm' + s + '\x1b[0m' : s);
const dim = sgr('90'), think = sgr('3;90'), white = sgr('97'), bold = sgr('1'),
  cyan = sgr('36'), blue = sgr('94'), yellow = sgr('33'), red = sgr('91'), green = sgr('92'),
  magenta = sgr('95'), verdictPass = sgr('1;30;42'), verdictFail = sgr('1;97;41');

const width = Math.max(60, Math.min(process.stdout.columns || parseInt(process.env.COLUMNS, 10) || 120, 160));
const rule = (ch) => dim(ch.repeat(Math.min(width, 80)));
const oneLine = (s, n) => {
  s = String(s ?? '').replace(/\s+/g, ' ').trim();
  return s.length > n ? s.slice(0, n - 1) + '…' : s;
};
const clock = () => new Date().toTimeString().slice(0, 8);
const indentFor = (e) => (e.parent_tool_use_id ? dim('  │ ') : ''); // a subagent's work

// Word-wrap text to the window: the first line after `first`, the rest after `rest`.
function wrap(text, first, rest, style = (x) => x, room = width - 8) {
  const lines = [];
  for (const para of String(text).split('\n')) {
    let line = '';
    for (const word of para.split(' ')) {
      if (line && line.length + word.length + 1 > room) { lines.push(line); line = word; }
      else line = line ? line + ' ' + word : word;
    }
    lines.push(line);
  }
  lines.forEach((l, i) => console.log((i ? rest : first) + style(l)));
}

// Tools by kind, one icon and colour each, so a glance tells reading from editing from running.
const kinds = {
  read:  { icon: '○', style: blue,    tools: ['Read', 'Glob', 'Grep', 'LS', 'WebFetch', 'WebSearch'] },
  edit:  { icon: '✎', style: yellow,  tools: ['Edit', 'Write', 'MultiEdit', 'NotebookEdit'] },
  run:   { icon: '$', style: cyan,    tools: ['Bash', 'BashOutput', 'KillShell', 'Monitor'] },
  agent: { icon: '◆', style: magenta, tools: ['Task', 'Agent', 'Skill'] },
  plan:  { icon: '☰', style: dim,     tools: ['TodoWrite'] },
};
const kindOf = (name) => Object.values(kinds).find((k) => k.tools.includes(name)) || { icon: '▶', style: cyan };

// The few input fields worth showing for each tool; anything else gets its JSON, cut short.
function describeTool(name, input = {}) {
  const where = (p) => (p ? '  in ' + p : '');
  const pick = {
    Bash: input.command,
    Read: input.file_path,
    Write: input.file_path,
    Edit: input.file_path,
    MultiEdit: input.file_path,
    NotebookEdit: input.notebook_path,
    Glob: input.pattern && input.pattern + where(input.path),
    Grep: input.pattern && input.pattern + where(input.path) + (input.glob ? '  (' + input.glob + ')' : ''),
    Task: input.description || input.prompt,
    Agent: input.description || input.prompt,
    Skill: input.skill,
    TodoWrite: Array.isArray(input.todos)
      ? input.todos.map((t) => (t.status === 'completed' ? '✓' : t.status === 'in_progress' ? '→' : '·') + ' ' + t.content).join('  ')
      : undefined,
  }[name];
  return oneLine(pick ?? JSON.stringify(input), width - 18);
}

function resultText(content) {
  if (typeof content === 'string') return content;
  if (Array.isArray(content)) return content.map((c) => (c.type === 'text' ? c.text : '[' + c.type + ']')).join('\n');
  return JSON.stringify(content ?? '');
}

// The roles' answer format: highlight the verdict, headings and each kind of finding.
function styleAnswerLine(l) {
  if (/^VERDICT:\s*PASS/.test(l)) return verdictPass(' ' + l + ' ');
  if (/^VERDICT:\s*FAIL/.test(l)) return verdictFail(' ' + l + ' ');
  if (/^(PROBLEMS|CRITERIA|SUMMARY|WHAT TO TEST|NOTES|AUTOMATED|PASSED EARLIER|NEEDS HUMAN EARLIER):/.test(l)) return bold(white(l));
  if (/^COMMIT:/.test(l)) return green(l);
  if (/\bFAILED\b|^\s*-\s*\[(fail|failed|missing|broken|unmet)\]/i.test(l)) return red(l);
  if (/\bNEEDS HUMAN\b/.test(l)) return magenta(l);
  if (/\bPASSED\b|^\s*-\s*\[(ok|fixed|met|done|pass)\]/i.test(l)) return green(l);
  if (/^\s*-\s*\[/.test(l)) return yellow(l);
  return white(l);
}

// ---------------------------------------------------------------------------------------------
// Events
// ---------------------------------------------------------------------------------------------
const toolNames = new Map(); // tool_use_id -> tool name, for labelling results
let done = false, lastWasEmptyThought = false;

function show(e) {
  const pad = indentFor(e);
  const emptyThoughtOnly = e.type === 'assistant' &&
    (e.message?.content || []).every((b) => b.type === 'thinking' && !(b.thinking || '').trim());
  if (!emptyThoughtOnly && e.type !== 'system') lastWasEmptyThought = false;

  switch (e.type) {
    case 'system':
      if (e.subtype === 'init') {
        console.log(dim(clock() + '  model ' + (e.model || '?') + '  ·  ' + (e.permissionMode || '') + '  ·  session ' + e.session_id) + '\n');
      } else if (e.subtype === 'permission_denied') {
        console.log(pad + yellow('  ⛔ refused ' + e.tool_name + ': ') + dim(oneLine(e.message || '', width - 30)));
      } else if (e.subtype === 'task_started') {
        console.log(pad + magenta('  ⧗ background  ') + dim(oneLine(e.description || e.task_id, width - 20)));
      } else if (e.subtype === 'task_notification') {
        console.log(pad + magenta('  ⧗ ' + e.status + '  ') + dim(oneLine(e.summary || e.task_id, width - 20)));
      }
      return; // thinking_tokens and the rest are noise here

    case 'assistant':
      for (const b of e.message?.content || []) {
        if (b.type === 'thinking' || b.type === 'redacted_thinking') {
          const t = (b.thinking || '').trim();
          if (t) wrap(t.replace(/\n{2,}/g, '\n'), pad + think('  💭 '), pad + '     ', think);
          else if (!lastWasEmptyThought) console.log(pad + think('  💭 thinking…'));
          lastWasEmptyThought = !t;
        } else if (b.type === 'text' && b.text.trim()) {
          console.log();
          wrap(b.text.trim(), pad + bold(white('  ● ')), pad + '    ', styleAnswerLine);
          console.log();
        } else if (b.type === 'tool_use') {
          toolNames.set(b.id, b.name);
          const k = kindOf(b.name);
          console.log(pad + k.style('  ' + k.icon + ' ' + b.name.padEnd(6)) + ' ' + describeTool(b.name, b.input));
        }
      }
      return;

    case 'user': {
      const content = e.message?.content;
      if (!Array.isArray(content)) return;
      for (const b of content) {
        if (b.type !== 'tool_result') continue;
        const name = toolNames.get(b.tool_use_id);
        if (!b.is_error && kinds.edit.tools.includes(name)) { console.log(pad + green('      ✓ saved')); continue; }
        const lines = resultText(b.content).replace(/\s+$/, '').split('\n');
        const shown = lines.slice(0, b.is_error ? 6 : 3).map((l) => oneLine(l, width - 12));
        const style = b.is_error ? red : dim;
        shown.forEach((l, i) =>
          console.log(pad + style((i ? '        ' : b.is_error ? '      ✗ ' : '      ↳ ') + (l || (i ? '' : '(no output)')))));
        if (lines.length > shown.length) console.log(pad + dim('        … ' + (lines.length - shown.length) + ' more lines'));
      }
      return;
    }

    case 'result': {
      done = true;
      const ok = e.is_error === false && e.subtype === 'success';
      const mins = e.duration_ms ? (e.duration_ms / 60000).toFixed(1) + ' min' : '';
      const cost = typeof e.total_cost_usd === 'number' ? '$' + e.total_cost_usd.toFixed(2) : '';
      console.log('\n' + rule('═'));
      console.log((ok ? green : red)(bold(ok ? '✔ step finished' : '✘ step ended: ' + e.subtype)) +
        dim('   ' + (e.num_turns ?? '?') + ' turns · ' + mins + ' · ' + cost));
      console.log(rule('═'));
      if (e.result) String(e.result).trim().split('\n').forEach((l) => console.log('  ' + styleAnswerLine(l)));
      return;
    }
  }
}

// ---------------------------------------------------------------------------------------------
// Story view: one line per progress note, the tools between notes as one dim count line, and a
// short answer. Nothing here prints more than one line per item.
// ---------------------------------------------------------------------------------------------
const NOTE_GAP = 8; // tool calls without a note before a thought stands in for one
const tally = { read: 0, edit: 0, run: 0, agent: 0, other: 0, refused: 0, error: 0 };
let sinceNote = 0, lastThought = '';
const stamp = (e) => {
  const t = e.timestamp ? new Date(e.timestamp) : null;
  return dim((t && !isNaN(t) ? t.toTimeString() : new Date().toTimeString()).slice(0, 5) + '  ');
};
const firstSentence = (t) => oneLine(String(t).split(/(?<=[.!?])\s|\n/)[0], 400); // note() trims it to two lines

function flushTally() {
  const words = [['read', 'read'], ['edit', 'edited'], ['run', 'ran'], ['agent', 'started'], ['other', 'used']]
    .filter(([k]) => tally[k]).map(([k, w]) => w + ' ' + tally[k]);
  let line = words.join(' · ');
  if (tally.refused) line += (line ? ' · ' : '') + yellow(tally.refused + ' refused');
  if (tally.error) line += (line ? ' · ' : '') + red(tally.error + ' failed');
  if (line) console.log('       ' + dim(line));
  for (const k of Object.keys(tally)) tally[k] = 0;
}

// A note gets at most two lines, so it still reads in a narrow herdr pane but never becomes a paragraph.
function note(e, text, style = white) {
  flushTally();
  const room = width - 9;
  const words = oneLine(text, room * 2).split(' ');
  let first = '';
  while (words.length && (first + ' ' + words[0]).trim().length <= room) first = (first + ' ' + words.shift()).trim();
  console.log(stamp(e) + style(first || oneLine(text, room)));
  if (first && words.length) console.log('       ' + style(oneLine(words.join(' '), room)));
  sinceNote = 0;
  status('working', '#' + title + ': ' + text);
}

function showStory(e) {
  switch (e.type) {
    case 'system':
      if (e.subtype === 'init') console.log(dim('model ' + (e.model || '?')) + '\n');
      else if (e.subtype === 'permission_denied') tally.refused++;
      return;
    case 'assistant':
      for (const b of e.message?.content || []) {
        if (b.type === 'thinking' && (b.thinking || '').trim()) lastThought = b.thinking.trim();
        else if (b.type === 'text' && b.text.trim() && !e.parent_tool_use_id) {
          // The final message repeats as the result; only its first line shows here.
          const first = b.text.trim().split('\n')[0];
          if (!/^(SUMMARY|VERDICT|PASSED|FAILED|NEEDS HUMAN|AUTOMATED):/.test(first)) note(e, first);
        } else if (b.type === 'tool_use') {
          toolNames.set(b.id, b.name);
          const k = Object.entries(kinds).find(([, v]) => v.tools.includes(b.name));
          if (!k || k[0] !== 'plan') tally[k ? k[0] : 'other']++;
          if (++sinceNote >= NOTE_GAP && lastThought) { note(e, firstSentence(lastThought), think); lastThought = ''; }
        }
      }
      return;
    case 'user':
      for (const b of Array.isArray(e.message?.content) ? e.message.content : []) {
        if (b.type === 'tool_result' && b.is_error && !/permission/i.test(resultText(b.content))) tally.error++;
      }
      return;
    case 'result': {
      done = true;
      flushTally();
      const ok = e.is_error === false && e.subtype === 'success';
      const mins = e.duration_ms ? (e.duration_ms / 60000).toFixed(1) + ' min' : '';
      console.log('\n' + (ok ? green : red)(bold(ok ? '✔ finished' : '✘ ended: ' + e.subtype)) +
        dim('  ' + mins + ' · ' + (e.num_turns ?? '?') + ' turns'));
      const lines = String(e.result || '').trim().split('\n').map((l) => l.trim()).filter(Boolean);
      const MAX = 14;
      lines.slice(0, MAX).forEach((l) => console.log('  ' + styleAnswerLine(oneLine(l, width - 4))));
      if (lines.length > MAX) console.log(dim('  … ' + (lines.length - MAX) + ' more lines in ' + path.basename(logPath, '.jsonl') + '.result.json'));
      return;
    }
  }
}

// ---------------------------------------------------------------------------------------------
// Follow the file by polling: fs.watch is unreliable on Windows and network drives.
// ---------------------------------------------------------------------------------------------
let offset = 0, partial = '', announcedWait = false, lastSize = -1, following = !fresh;
console.log('\n' + bold(white('▌ #' + title)) + (full ? dim('   ' + logPath) : ''));
status('idle', '#' + title + ': waiting for the step to start');
if (full) {
  console.log('  ' + [think('💭 thinking'), white('● says'), blue('○ reads'), yellow('✎ edits'), cyan('$ runs'),
    magenta('◆ agents'), red('✗ error'), yellow('⛔ refused')].join(dim('  ·  ')) + '\n');
}
const render = (e) => {
  (full ? show : showStory)(e);
  if (e.type === 'result') {
    const ok = e.is_error === false && e.subtype === 'success';
    const verdict = String(e.result || '').split('\n').map((l) => l.trim()).find((l) => l.startsWith('VERDICT:'));
    status(ok ? 'done' : 'error', '#' + title + ': ' + (ok ? verdict || 'finished' : 'ended: ' + e.subtype));
  }
};

function tick() {
  let size;
  try {
    if (!following && !current(logPath)) throw new Error('old log');
    size = fs.statSync(logPath).size;
    if (!following || lastStatus.includes('state=idle')) status('working', '#' + title);
    following = true;
  } catch {
    if (!announcedWait) { console.log(dim('waiting for the step to start…')); announcedWait = true; }
    return;
  }
  if (size < offset || (size === 0 && lastSize > 0)) {
    console.log(yellow('\n' + clock() + '  log restarted (step rerun)\n'));
    offset = 0; partial = ''; done = false; toolNames.clear(); sinceNote = 0; lastThought = '';
    for (const k of Object.keys(tally)) tally[k] = 0;
  }
  lastSize = size;
  if (size > offset) {
    const fd = fs.openSync(logPath, 'r');
    const buf = Buffer.alloc(size - offset);
    fs.readSync(fd, buf, 0, buf.length, offset);
    fs.closeSync(fd);
    offset = size;
    const lines = (partial + buf.toString('utf8')).split('\n');
    partial = lines.pop();
    for (const line of lines) {
      if (!line.trim()) continue;
      try { render(JSON.parse(line)); } catch { /* a line still being written, or not JSON */ }
    }
  }
}

const timer = setInterval(() => {
  tick();
  if (done || (following && current(summaryPath))) {
    tick();
    if (!done) {
      console.log(red('\n' + clock() + '  the step ended without a result; see ' + path.basename(summaryPath)));
      status('error', '#' + title + ': ended without a result');
    }
    clearInterval(timer);
  }
}, 500);
tick();
