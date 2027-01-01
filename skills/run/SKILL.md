---
name: run
description: "Run GitHub tickets through the factory: each ticket is implemented, then reviewed and tested in parallel, fixed if needed, and labelled, all unattended on the engines configured per role. Ends with one combined list of checks only a person can do."
disable-model-invocation: true
---

You are the orchestrator. You never write the project's code yourself. You start each step with the
runner script, read its short results, keep the ticket's labels and the run state current, and report.

Paths used below:

- `RUNNER` = `${CLAUDE_PLUGIN_ROOT}/runner/run-step.sh` (always run it with `bash "<RUNNER>" ...`)
- `WATCHER` = `${CLAUDE_PLUGIN_ROOT}/runner/watch-step.js`
- `USAGE` = `${CLAUDE_PLUGIN_ROOT}/runner/plan-usage.sh` (run it with `bash "<USAGE>" ...`)
- `GUARD` = `${CLAUDE_PLUGIN_ROOT}/runner/shutdown-guard.js` (run it with `node "<GUARD>" ...`)
- `DEFAULTS` = `${CLAUDE_PLUGIN_ROOT}/defaults.json`
- `RUNS` = `.factory/runs/` in the repository root (git-ignored)

## Arguments

Ticket numbers (`412-418`, `412 415 417`), parent tickets (`416`, which expand to their open sub-issues),
`queue` (every open issue with the ready label), or `resume` (continue the last unfinished run), plus
optional `auto`, `light` or `full` (overrides SETTINGS `mode` for this run), `watch` (open a live watch
window per step, as if SETTINGS `watch` were true), `shutdown` (turn the computer off when the run
ends or gets stuck; see "Shutdown") and engine choices, in any order.

**Modes.** Every ticket is implemented and reviewed (and fixed if the review finds problems). The mode
decides which tickets also get the test step:

- `full`: every ticket is tested.
- `light`: no ticket is tested. The `tester=` option is ignored.
- `auto` (the default): decided per ticket, after the implement step, from its WHAT TO TEST list (see
  "Test or not" under 2a). Tickets about values, rules and state are tested; tickets about looks, feel
  and sound, which a tester would hand back to a person anyway, are not.

A ticket that isn't tested is **untested**: the user plays its whole WHAT TO TEST list once, at the end of
the run.

| Option | Picks the engine for |
|---|---|
| `implementer=<engine>` | implement steps, and the first fix round |
| `fixer=<engine>` | fix rounds after a fix that didn't pass (see "Fixer" under 2c) |
| `reviewer=<engine>` | review steps |
| `tester=<engine>` | test steps |
| `runner=<engine>` | the short judgments of a background ticket runner (not used by this command yet) |
| `all=<engine>` | every role |
| `fallback=<engine>` | replaces any role whose engine runs out of usage (instead of the fallback map) |

These apply to this run only; `/factory:config` changes the saved defaults. The user can also say
mid-run "switch the tester to sonnet"; apply it from the next step on. An option given as a plain
engine sets that role for both levels (below).

**Levels.** A role in SETTINGS `roles` is either one engine (`"sonnet"`) or one engine per level of
ticket: `{ "simple": "opencode", "complex": "sonnet" }`. Each ticket gets a level before it is
implemented (see "Level" under 2), and each step uses its role's engine for that level. A role given as
one engine uses it for both levels. When no role has levels, skip the level step entirely.

With no ticket numbers, no `queue` and no `resume`, don't start a run: show the effective settings
(as `/factory:config` would) and stop.

## 0. Load settings

Read `DEFAULTS`, then `~/.claude/factory/config.json` if it exists, then `.factory/config.json`. Later files
win; objects (`roles`, `fallback`, `allow`, `max_turns`, `timeout_minutes`) merge key by key (a role's
value is replaced whole, whether it is one engine or a levels object). Then apply
the options above. Read `.factory/project.md`. Call the result SETTINGS.

If `.factory/config.json` or `.factory/project.md` is missing, stop and tell the user to run
`/factory:setup` first.

## 1. Preflight (stop and tell the user if any check fails)

- `git rev-parse --show-toplevel` works and `git branch --show-current` is not the default branch
  (`gh repo view --json defaultBranchRef --jq .defaultBranchRef.name`). Every ticket commits to this branch.
- `gh auth status` succeeds.
- Every engine named in SETTINGS roles (the fixer too, when set), at both levels (leave out the tester in light mode; check it in
  auto mode), and in the fallback map entries those engines can reach, passes
  `bash "<RUNNER>" --check --engine <name>`. Show the `problem` field for any that doesn't.
  Check `roles.runner` the same way, but only show its problem and go on: this command doesn't use it yet.
- Every command under **Preflight** in project.md succeeds.
- `git status --short`. If anything is uncommitted, show the list and ask once whether to go on. Workers
  stage only their own files, so those changes stay out of their commits.
- **Resume.** If `RUNS/state.json` exists with tickets not `done`, `blocked` or `skipped`, on this branch,
  ask once: "Resume the previous run (n tickets left) or start fresh?". `resume` as the argument means yes.
- **Tickets.** For each number given, run
  `gh api repos/{owner}/{repo}/issues/<n>/sub_issues --jq '.[] | select(.state=="open") | .number'`.
  If it returns numbers, replace the parent with them (the parent itself is never implemented); if not,
  keep the number as a ticket. Don't expand further. Drop duplicates.
  **Run exactly what was asked.** Expansion only goes down, from a parent the user named to its
  sub-issues. A sub-issue the user named runs alone: never add its parent's other sub-issues, its
  siblings, or tickets it blocks, even when its parent is found below. The user names the parent
  (`/factory:run 495`) to run the whole set. For `queue`, use
  `gh issue list --label <ready_label> --state open --json number --jq '.[].number'`.
- Fetch each with `gh issue view <n> --json number,title,body,labels,state`. Drop closed issues and
  tickets already labelled `factory:done` or `factory:needs-human` unless the user named them directly.
- **Parent spec.** Record each ticket's `parent`: the expanded parent it came from, otherwise
  `gh api repos/{owner}/{repo}/issues/<n>/parent --jq .number` (a 404 means none: leave it out). The
  parent is only context for the review; finding it adds no tickets to the run. Fetch each
  distinct parent once with `gh issue view <p> --json number,title,body` and keep it for this run's review
  tasks (on resume, fetch it again from the recorded `parent`).
- **Order.** Lowest number first, but move a ticket after any ticket its **Blocked by** section (or native
  blocking link) names. A ticket blocked by an issue that is open and not in this run is skipped: say so.

**Plan usage.** Unless SETTINGS `usage_report` is false, run `bash "<USAGE>" snapshot` (one tiny call on the
user's Claude plan). If it prints `"ok":true`, record its `at` as `usage_since` in the state (a resumed
run takes a new snapshot and a new `usage_since`: the report then covers this part of the run) and add
`· plan 5-hour <five_hour_pct>%, weekly <seven_day_pct>%` to the line below. If it fails, say once
that plan usage isn't available (an API-only sign-in has none) and leave it out of the final report.

**Shutdown.** Only when the run's options include `shutdown`. Check `node --version` works (else say
shutdown isn't available without node and go on without it). After the line below, run
`node "<GUARD>" arm --idle <k>m` and check it prints `"ok":true`, with `<k>` the larger of SETTINGS
`shutdown_idle_minutes` and the longest `timeout_minutes` plus 30 (a long step plus its suite run). The guard
is a separate process: it turns the computer off when you call `now` at the end of the run, or by
itself when nothing under `RUNS` has changed for that long (a hung step, an unanswered prompt, or this
session out of usage), so a stuck run still ends. Record `shutdown: true` in the state; a resumed run
with `shutdown` arms it again. Add to the line below:
`· shutdown when done (or after <k> min with no progress; say "cancel shutdown" to stop it)`.

Tell the user, in one line, the order and the engines, naming any expanded parent (when a single sub-issue was named, say
`#488 only (sub-issue of #495; name #495 to run all 7)`)
(e.g. `#416 → 417, 418, 420 · implementer sonnet, reviewer deepseek, tester sonnet · fallback haiku`, or
`... · auto: tester only for rules/logic tickets`, and with levels
`implementer opencode/sonnet (simple/complex)`),
then start. Ask nothing else from here on: the run is unattended.

## Run state

Keep `RUNS/state.json` current, writing it after every step, so a crashed or interrupted run can resume:

```json
{ "branch": "...", "started": "<ISO time>", "usage_since": <epoch seconds>, "engines": { "implementer": "...", "reviewer": "...", "tester": "..." },
  "tickets": [ { "n": 412, "title": "...", "status": "pending|implementing|checking|fixing|done|blocked|skipped",
                 "base": "<sha>", "implement_session": "<id>", "fix_rounds": 0, "commit": "<sha>",
                 "what_to_test": "...", "needs_human": ["..."], "reason": "...", "cost_usd": 0,
                 "parent": 416, "level": "simple|complex", "level_reason": "...", "escalated": false,
                 "tested": true, "test_reason": "...", "suite": "pass|fail|not run (...)", "suite_failures": ["..."],
                 "new_shared": ["..."], "consolidate": ["..."], "suggestions": ["..."] } ] }
```

`new_shared` and `consolidate` collect the implementer's `new shared:` and `consolidate:` NOTES lines
(from the implement step and every fix step); `suggestions` collects the reviewers' SUGGESTIONS lines.

`level` is the ticket's current level (it becomes `complex` when escalated); steps run after a resume
use the engines for the recorded level.

On resume, skip finished tickets. A ticket left `implementing` restarts its implement step with
`--resume <implement_session>` if one was recorded (task: "You were interrupted. Finish the ticket and end
with the final message."), otherwise from scratch with BASE = current HEAD. A ticket left `checking` or
`fixing` restarts at step 2c with its recorded BASE.

## 2. Per ticket, in order

### Starting a step

Write the step's task to `RUNS/<n>/<step>.task.md`, then start it in the background
(Bash with `run_in_background: true`) from the repository root:

```
bash "<RUNNER>" --ticket <n> --step <step> --role <role> --engine <engine> --task .factory/runs/<n>/<step>.task.md \
  --max-turns <SETTINGS.max_turns[role]> --timeout <SETTINGS.timeout_minutes[role]>m \
  [--allow '<rule>' for each SETTINGS.allow[implement|review|test]] [--max-budget <SETTINGS.max_budget_usd>] [--resume <id>] \
  [--pretest '<SETTINGS.test_command>'] [--suite '<SETTINGS.test_command>'] [--watch]
```

`<role>` is `implement`, `fix`, `review` or `test`; fix uses the `allow.implement` rules. Pass `--pretest`
on test steps only, and only when SETTINGS `test_command` is set: the runner then runs the automated
suite once before the tester starts (reusing the result for a later test step at the same commit) and
hands the tester its output, so the tester never runs the full suite itself. Pass `--suite` on implement
and fix steps, again only when `test_command` is set: the worker is told not to run the full suite, and
the runner runs it once after the step, if the step committed (see "Suite result"). A later test step at
the same commit reuses that run. See "Watching a step"
for SETTINGS `watch`. Step names number each repeat: `implement`, `review-1`, `test-1`, `fix-1`, `review-2`, `test-2`, ...

The runner adds the role's instructions and project.md to the prompt itself; the task file holds only
this step's specifics. When it finishes, its last stdout line is the summary JSON
(`ok`, `status`, `session_id`, `cost_usd`, `duration_ms`, `num_turns`, `result_file`, ...). The step's answer
is the `result` field of the JSON in `result_file`; read it from there.

### Watching a step

When SETTINGS `watch` is true, or the run's options include `watch`, or `watch` is `auto` (the default)
and you are running inside herdr. You are inside herdr when `printenv HC_TERMINAL_ID` prints anything
(the herdr app) or `printenv HERDR_ENV` prints `1` (standalone herdr): check it once, in preflight. Each step then gets a live view for the user: the worker's one-line progress notes
with their times, a count of the tools it used between notes, and a short final answer. The view is
for the user only: never read it, wait on it, or let it change how the run goes.

- **Inside herdr**: pass `--watch` to the runner on every step. The runner opens the view in herdr
  itself: a space `factory · <repo>` (opened without taking focus) with one grid tab, `steps`:
  a pane for implement and fix steps, one for review steps and one for test steps. Every ticket's
  steps reuse those panes. In the herdr app, your own pane moves into that space on the first step,
  left of the steps, and the space is shown: that is expected, carry on. Say in the run's first line
  that steps show in herdr. Don't use the Terminal panel.
- **In Claude Code's Terminal panel** (you have a tool that runs a command in a new Terminal-panel tab,
  such as `run_in_terminal`): just before starting each step, open a tab titled `#<n> <step>` in the
  repository root (pass its full path as the tab's directory) running, as one literal line:
  ```
  node "<WATCHER>" --fresh ".factory/runs/<n>/<step>.jsonl"
  ```
  with `<WATCHER>` written out as a full path. Send the tab call in the same message as the step's
  runner call (and, for parallel review and test, both tabs with both steps), so watching costs no
  extra turn; `--fresh` makes the watcher ignore an earlier attempt's log of the same name, whichever
  starts first. Don't pass `--watch` to the runner. Keep each tab's id; when the next ticket starts,
  close the previous ticket's tabs (stop the tab with close) in that same message, so the panel holds
  only the current ticket. Leave the last
  ticket's tabs open at the end of the run. If opening a tab fails or is refused, say so in one line,
  and use the next way for the rest of the run.
- **Otherwise**, pass `--watch` to the runner on every step: it opens a terminal window itself (a tab
  of one "factory" window in Windows Terminal, mintty, Terminal.app or a Linux terminal).

The user can see everything a step did, not just its notes, with
`node "<WATCHER>" --full .factory/runs/<n>/<step>.jsonl`.

### Handling a step's status

- `ok`: continue.
- `out_of_usage`: that engine is out of credit. Switch every role on it to its fallback (the run's
  `fallback=` option, else the SETTINGS fallback map) for the rest of the run, tell the user in one line,
  and rerun the step on the fallback. No fallback, or the fallback is out too: stop the run, write the
  state, send a push notification if a push tool is available, and report what finished, with the
  plan usage line from "End of run" (and, with `shutdown`, do step 6 of "End of run"). Never fall back
  to `opus` unless the user named it.
- `rate_limited`: wait `rate_limit_wait_seconds` (a background `sleep`, then continue on its notification)
  and rerun, up to `rate_limit_retries` times; after that treat it as `out_of_usage`.
- `timed_out`, `max_turns`, `no_result`, `error`: rerun the step once. If it fails again, block the
  ticket (below) with the status and the last lines of the step's `.stderr.txt` as the reason. A simple
  ticket's implement step escalates instead of blocking (see "Level").

A fix step that is resumed keeps working even if the engine changed since the implement step.

### Suite result

After an `ok` implement or fix step run with `--suite`, read the summary's `automated_exit_code`:

- `null`: the suite didn't run (the step made no commit). Nothing to do.
- `0`: it passed. Record `suite: "pass"` on the ticket.
- `124`: it timed out. Record `suite: "not run (timed out)"`, carry on, and list it in the final report.
- Anything else: read the output (`automated_file`) and work out which tests failed. A failure is
  **new** unless it also fails in the baseline: the file in `suite_baseline_file` (the suite at the
  step's starting commit) when it isn't `null`, otherwise the known failures listed in project.md's
  **Testing**. Only new failures count. Record them as `suite_failures` (test names and the first line
  of each error) and `suite: "fail"`, or `suite: "pass"` when every failure was already there.

`suite_failures` count as test failures in step c, even for an untested ticket: they go to the fix
round under "Test failures", as `AUTOMATED: new failures: <names, with their first error lines>`. Never
start a fix just for them while a review or test step is still running: they wait for the same round.

### Level: simple or complex

Only when some role has levels. Before the implement step, decide the ticket's level from the issue
(title, body, acceptance criteria, labels) and the code it names, and record `level` and a short
`level_reason`:

1. An issue label wins: `factory:simple` or `factory:complex`.
2. **Complex** when the ticket touches any of: game rules or logic (scoring, missions, conditions,
   anything under a rules folder), networking or multiplayer sync, shaders or rendering code, save data
   or migrations, code shared by many systems, or more than one system at once; or when it has more than
   about five acceptance criteria, or says it needs design decisions.
3. **Simple** when it is contained: tuning numbers, data or config, placing assets or decals, text, one
   isolated script or component, a change that follows an existing pattern the ticket points to.
4. When unsure, complex.

Tell the user one line: `#<n> simple → <implementer engine>: <reason>` (or complex).

**Escalation.** A simple ticket moves to complex, for the rest of that ticket only, when:

- its implement step fails twice (any failing status, or no commit after the retry). Rerun the
  implement step from scratch on the complex engine instead of blocking: `git revert --no-edit
  BASE..HEAD` first if it left commits, and record the new BASE;
- or its review has failed after one fix round. The next fix round, and every check after it, uses the
  complex engines.

Set `escalated: true`, say it in one line (`#<n> escalated to complex: <why>`), and don't count the
escalation itself as a fix round. A complex ticket never moves down.

### a. Implement

Record `BASE=$(git rev-parse HEAD)` in the state. Label `factory:implementing` (`gh issue edit <n>
--add-label ...`). Task file:

```
Ticket #<n>: <title>

<issue body>
```

Role `implement`. When it's `ok`, check:

- `git log --oneline BASE..HEAD` shows at least one new commit, and the final message's `COMMIT:` hash
  equals `git rev-parse HEAD`.
- `git status --short` shows nothing that wasn't there before the run started. If it shows new leftovers,
  run `git stash push --include-untracked -m "factory #<n> implement leftovers" -- <those paths>` and note
  it for the final report (the user can inspect or drop the stash).

No new commit is a failure: rerun once with `--resume <session>` and the task "You ended without
committing. Finish and commit the ticket, then end with the final message." Then block if still none
(a simple ticket escalates instead).

Keep the `implement` session id and the final message's SUMMARY and WHAT TO TEST in the state, and add
its NOTES lines starting `new shared:` or `consolidate:` to `new_shared` and `consolidate` (do the same
after each fix step).

**Test or not.** In `full` mode the ticket is tested; in `light` it is untested. In `auto`, decide now and
record `tested: true|false` and a short `test_reason` in the state:

1. An issue label wins: `factory:test` means tested, `factory:no-test` means untested.
2. Otherwise read the WHAT TO TEST steps. A step is **checkable** when a tester could see the result
   without a person's judgment, using the ways **Testing** in project.md gives: a number, a rule's
   outcome, a state change, a spawned or removed object, an event, a message, a switch turning
   something on or off. A step is **for a person** when it is about how something looks, feels or
   sounds, about timing or smoothness, or needs several players or devices (project.md's **Testing**
   names what it treats as NEEDS HUMAN).
3. Tested when at least half the steps are checkable, or when the ticket changes game rules, numbers or
   logic (anything under a rules folder, a scoring or mission change, a new condition). Untested
   otherwise. When unsure, test.

Tell the user in the ticket's one-line updates which it was and why (e.g. `#430 untested: all 4 steps
are about looks`).

### b. Check: review and test

**Untested ticket:** run only the review step (label `factory:reviewing`, no `factory:testing`), and in
c and d below treat the test step as not run: there is no test result, no tester failures, and no
re-test. The suite's new failures still count (see "Suite result").

Label `factory:reviewing` and `factory:testing` (remove `factory:implementing`). If SETTINGS
`review_and_test` is `parallel`, start both steps in the same message and wait for both notifications;
if `sequential`, run review first, and test only if the review passes. Never start a fix while either is
still running: a fix commits while the other step is reading the tree.

Review task (role `review`):

```
Ticket #<n>: <title>

<issue body>

Parent spec #<p>: <parent title>
<parent body>

BASE: <BASE>
Review the commits BASE..HEAD.
```

Leave out the two parent spec lines when the ticket has no `parent`. Fix reviews don't get it.

Test task (role `test`):

```
Ticket #<n>: <title>. Commits BASE..HEAD, BASE = <BASE>.

WHAT TO TEST:
<the implementer's WHAT TO TEST list>
```

After the test step, check `git status --short` again and stash any new leftovers the same way
(`factory #<n> test leftovers`).

### c. Decide

Parse `VERDICT:` from each result. A result with no `VERDICT:` line counts as a failed step (rerun once).
A review may end with a `SUGGESTIONS:` section: add its lines to the ticket's `suggestions` and do
nothing else with them. They never change the verdict, are never sent to a fix step, and never start a
fix round.
For an untested ticket only the review's verdict and the suite's new failures count, the fix task's
"Test failures" holds only the suite's new failures (or "none"), and step 3 below runs the fix review only.

Clear `suite_failures` when a new fix step's suite result comes in; the latest one is what counts.

- **Both PASS** (untested: the review passes), and no `suite_failures`: go to d.
- **A `[ticket]` problem** in a review's PROBLEMS: block the ticket at once (see **Blocking a ticket**),
  using the text after `[ticket]` as the reason, without a fix round, whether fix rounds are left or not.
- **Any other FAIL**, or `suite_failures`: if `fix_rounds` < SETTINGS `max_fix_rounds`, do one fix round:
  1. Record `FIX_BASE=$(git rev-parse HEAD)`. Label `factory:fixing`. Increment `fix_rounds`.
  2. Role `fix`. Pick the engine and session (see **Fixer** below). The first fix round, or every
     round when no fixer is set: the implementer's engine, `--resume <implement session>`. A later
     round with a fixer set: the fixer's engine, a fresh session (no `--resume`), with the fresh-fixer
     lines below put above the problems. Task:
     ```
     The checks found problems. Fix all of them, commit, and end with the final message
     (SUMMARY / WHAT TO TEST / NOTES / COMMIT), WHAT TO TEST covering what you changed.

     Review problems:
     <the PROBLEMS lines, or "none">

     Test failures:
     <the FAILED lines and the AUTOMATED line, plus the suite's new failures (see "Suite result"), or "none">
     ```
     If the resume fails because the session can't be found, run it without `--resume` and put the
     ticket text above the problems.

     **Fixer.** SETTINGS `roles.fixer` (one engine or a levels object, like the other roles) is
     optional; unset means fix rounds always use the implementer. When it is set, it takes every fix
     round after the first, that is, once a fix has already been made and the checks still fail. It
     starts fresh rather than resuming the implementer's long session, so put this above the problems:
     ```
     Another worker implemented this ticket and tried to fix it, but the checks still fail. You are
     taking over. Read the ticket, the diff (`git diff <BASE>..HEAD`) and the code it touches, then fix
     the problems below.

     <the ticket text: title, body, acceptance criteria>
     BASE: <BASE>
     ```
     Say it in one line: `#<n> fix-<k> on <fixer engine>: the earlier fix didn't pass`. Record
     `fixer_used: true` on the ticket.
  3. Re-check, both again, in parallel per SETTINGS:
     - Test: a **re-test**, not the full list again. Task: the test task header, then
       `WHAT TO TEST:` with only the steps that FAILED last round plus the fix's WHAT TO TEST, then
       `PASSED EARLIER:` with every PASSED line from earlier rounds, then `NEEDS HUMAN EARLIER:` with
       every earlier NEEDS HUMAN line. The tester copies the earlier lines into its result without
       re-checking them; the automated suite (run again at the new commit) guards against regressions.
     - Review: a **fix review** of `FIX_BASE..HEAD` only. Task: the ticket text, `BASE: <FIX_BASE>`, and
       "This is a fix review. The commits FIX_BASE..HEAD were meant to fix these problems: <the problems
       you sent>." If the first round's review had passed and the fix touched only what the tester
       reported, still run the fix review: unreviewed fix code is how regressions get in.
  4. Back to the start of c.
- **Any FAIL with no fix rounds left**: block the ticket with the remaining PROBLEMS and FAILED lines,
  and the suite's new failures.

### d. Done

Remove `ready_label` and every `factory:` label, then add `factory:needs-human` if the tester returned
any NEEDS HUMAN lines, else `factory:done`. Keep the NEEDS HUMAN lines in the state.

For an untested ticket nothing was play-tested, so the label is always `factory:needs-human` and the ticket's
checks are its whole WHAT TO TEST list: the implementer's, plus each fix's WHAT TO TEST. Store them in
`needs_human`, each kept as the implementer wrote it, tagged `[<who>]` from the step's own who-plays
tag (e.g. `Solo:`), matched to **Who checks** in project.md.

If SETTINGS `close_done` is true and the label is `factory:done`, close the issue:
`gh issue close <n> --reason completed --comment "Done by the factory in <short commit> on branch <branch> (not pushed or merged yet)."`
A `factory:needs-human` ticket stays open: a person still has checks to do. Record `closed: true` in the state.

Tell the user one line: `#<n> <title>: done (<short commit>), <k> checks for you`, adding `, closed` if it was.

### Blocking a ticket

1. Label `factory:blocked` (remove the other `factory:` labels; keep `ready_label`).
2. Comment on the issue (`gh issue comment <n> --body-file <file>`): what failed, the remaining problems,
   and which commits it made. Keep it short and factual.
3. If SETTINGS `on_blocked` is `revert` and BASE..HEAD has commits, run `git revert --no-edit BASE..HEAD`
   so later tickets don't build on broken work. If the revert conflicts, `git revert --abort`, leave the
   commits, and say so in the comment and the final report. With `keep`, leave them.
4. Mark every later ticket in this run whose Blocked by names this one as `skipped` ("blocked by #<n>").
5. Tell the user one line, `#<n> <title>: blocked (<reason>)`, and go to the next ticket.

## 3. End of run

1. **Docs.** If project.md's **Docs** section isn't "none", do what it says for the tickets that finished,
   yourself, and commit those changes on their own (stage the files by name). When it says to update
   **Where things live**, add or adjust one line per area from the finished tickets' `new_shared` lines
   (folders only, keep the user's lines), and commit that change by itself.
2. **Parents.** If SETTINGS `close_done` is true, for each expanded parent check its sub-issues again
   (`gh api repos/{owner}/{repo}/issues/<parent>/sub_issues --jq '[.[] | select(.state=="open")] | length'`).
   If none are open, close the parent with `--reason completed` and a comment listing the sub-issues this
   run finished. Otherwise leave it open.
3. **Plan usage.** If `usage_since` is set, run `bash "<USAGE>" snapshot` again, then
   `bash "<USAGE>" report --since <usage_since>`. Keep its `text` for the final message.
4. Send a push notification that the run finished, if a push tool is available.
5. Final message, short:
   - one line per ticket: number, title, done / blocked (why) / skipped (why), short commit, and closed if so;
   - for each expanded parent: whether all its sub-issues are now done, and whether the parent was closed;
   - which engines actually ran, and any fallback switch;
   - **Plan usage**: the report's `text`, e.g. `5-hour: 62% -> 81%, used 19 points, next reset Sun 23:40;
     Weekly: 22% -> 25%, used 3 points, next reset Sat 14:00`. It counts everything on the user's plan
     during the run (this session and any other), not only the workers;
   - with levels: each ticket's level (and escalations, with why), and time and cost split by level, so
     the user can see whether the simple engine is paying off;
   - time and cost: total and per role, from the summaries (`elapsed_s`, `cost_usd`). For engines with a
     base URL, cost figures are Claude Code's estimates at Anthropic prices, not the provider's bill;
   - any stashes created, by name;
   - any ticket whose suite didn't run (`suite: "not run (...)"`), so the user can run it;
   - **Consolidation candidates**, when any ticket has `consolidate` or `suggestions` lines: each line
     with its ticket number, so the user can turn them into cleanup tickets later;
   - **Checks for you**: every NEEDS HUMAN line from every ticket, grouped by its `[who]` tag, each as
     "do this -> you should see this", with the ticket number.
   - **Play-test**, when any ticket was untested: one block per finished untested ticket in run order (later
     tickets build on earlier ones), each with its number, title, short commit and its numbered
     WHAT TO TEST steps. Say they were reviewed but not play-tested, and that if a step fails the user
     can tell you the ticket and what they saw: you then run a play-test fix (below).
6. **Shutdown**, when the run's options include `shutdown`: write the final message to
   `RUNS/report.md` too (the user reads it after the computer is back on), then run
   `node "<GUARD>" now --reason "factory run finished"` (or `"factory run stopped: <why>"`), then give
   the final message, ending with one line: `Shutting down in 2 minutes. Say "cancel shutdown" to stop
   it.` Do this however the run ends, finished or stopped.

**Cancel shutdown.** Whenever the user asks to cancel or stop the shutdown (during the run or after),
run `node "<GUARD>" cancel` and say it's cancelled. The run itself goes on. The guard can't tell
when the user interrupts the run, so it stays armed and would shut the computer down once the folder
goes quiet. When the user's next message after an interrupt doesn't resume the run, cancel it the same
way and say so in one line. In preflight, when this run's options don't include `shutdown`, run
`node "<GUARD>" status`; if it reports `"status":"armed"`, cancel it too (it belongs to an earlier run). On Windows the user can
also stop a shutdown that is counting down with `shutdown /a`.

## Play-test fixes

When the user reports a failed check after the run (or during it, for a finished ticket), run a fix
round for that ticket as in step 2c, with the user's report as the "Test failures" and "none" for the
review problems, then a fix review of what it changed. Engines, per report rather than per ticket:

1. The first attempt uses the implementer, resuming its session, even if the ticket had fix rounds
   during the run: this is a new problem.
2. If the fix review fails, or the user says the same thing is still wrong, the next attempt goes to
   the fixer (fresh session, as in **Fixer**), when one is set; else the implementer again.
3. Play-test fixes don't count toward `max_fix_rounds` and never block or revert a ticket. After two
   attempts that didn't work, stop and tell the user what was tried, the commits, and the last
   problems, and ask how to go on.

Say each attempt in one line (`#<n> play-test fix 1 on opencode`), add the fix's WHAT TO TEST steps to
the play-test list, and keep the ticket's labels as they were unless the user says it's done.

Nothing is pushed and no pull request is opened; the user does that. Issues are closed only when
`close_done` is true, and then only as described above.
