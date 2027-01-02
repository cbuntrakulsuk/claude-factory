# Changelog

## Unreleased

- Play-test fixes for merged tickets: `scheduler.js fix <ticket>`, with what the user said on stdin. It runs in a
  new worktree from the current work branch, as a fix step (`fix-play-<n>`) and a review of only the fix's
  commits, and merges as usual. The first attempt goes on in the implementer's session if that can be found,
  else it starts fresh. If that fails its review, or the user says it is still wrong (`--still`), the next one
  uses `roles.fixer` when set. After two attempts at the same problem it stops and says what was tried. They
  don't count toward `max_fix_rounds`. The files of the earlier run move to `.factory/runs/<n>/run-<k>/`, and
  an old ticket branch with commits of its own is renamed to `kept/<n>-<commit>`. In conversation, "#123 still
  doesn't open" starts one.
- A direction can be given while a ticket runs, and `directions.js add` says which step gets it. One that comes
  during or after the implement step gets a fix step of its own (`fix-directions-<n>`) and the usual checks,
  without using up a fix round. One that comes during a check joins the fix round if that check fails. One
  that comes after the checks passed is applied before the ticket is merged. `state.json` records the
  directions each step was given (`directions_given`) and those that are in the work (`directions_applied`).
- What you say about how a ticket should be done is saved word for word in `.factory/runs/<n>/directions.md`
  (`runner/directions.js add <n>`), and every implement, fix, review and test step gets it under
  **Directions from the user**. A direction wins over the ticket: the reviewer reports an ignored one, and
  doesn't report a followed one as out of scope. The issue is no longer edited for this, and
  the comment on a blocked ticket with directions points to its report instead of giving the reason.
- Tickets can be started from conversation: "let's start on #123" gets a short read of the ticket and one
  question, then queues it. Plain words map to the options, and "how is it going?" is answered from the
  board and the ticket's report. `session.js status` prints the board and whether its scheduler is really
  running. Typed `/factory:run` commands don't ask the new question, and no longer
  ask whether to resume when the scheduler is already working. Background workers can't start tickets.
  `setup` and `config` still have to be typed. `docs/conversation-checks.md` lists phrases to check by hand.
- A step with a lot of output that ended because of usage or a rate limit is recognized as such again, so
  the fallback engine or the retry isn't skipped.
- Asking again for a ticket that ran out of usage keeps the new options and waits, and starts it from the
  beginning if its worktree was removed. A resumed fix that changes nothing is followed by another fix
  round, or blocks the ticket, instead of a review of no changes. Ready tickets that ended can run again.
- The scheduler runs queued tickets side by side, up to `max_parallel_tickets` (default 2; set it to 1
  to run one after another). Tickets started together share the same starting commit, so they don't see
  each other's changes, and merges still happen one at a time. A ticket waits until every ticket its
  **Blocked by** section or GitHub blocking link names has merged, and starts from the branch that has
  them; a ticket whose blocker is blocked keeps waiting, and one whose blocker is open and not queued
  isn't started, each saying why on the board. `scheduler.js queue --wait <ticket>:<other>:<files>` adds
  a wait between queued tickets that change the same part of a file, with that reason on the board. When
  an engine runs out of usage in one runner the others switch to their fallback on their next step; a
  request lets engines be tried again. Tests cover two runners at once on Windows, and force-killing a
  runner repeatedly while several tickets run: its worker and everything it started end, and the others
  keep running.
- Each new ticket worktree is prepared before the implement step. `worktree_setup` runs once in it
  (blocking the ticket with its output if it fails or runs longer than `timeout_minutes.setup`);
  `worktree_copy` copies the named git-ignored files in without ever committing them, naming missing
  files in the report. Every step and test suite in a worktree gets the same `FACTORY_PORT`, with no
  two live worktrees sharing one. `/factory:setup` proposes these settings with `max_parallel_tickets`
  and checks the project's test, lint and typecheck commands ignore `.factory/worktrees/`;
  `/factory:config` shows and changes them. Existing projects need no change.
- A merge fix interrupted during its second try resumes that try on `resume`, rather than re-reviewing the
  rejected first one. A fix accepted on its second try leaves fresh tries for a later, different merge
  problem.
- `runner/scheduler.js queue <ticket>...`: run tickets one after another in the background and merge each one
  that passes into the work branch, at exactly the commit the suite passed on. `status/board.json` lists
  every ticket. A conflict or new suite failures go back to the ticket's runner, which judges the failures,
  fixes a conflict or the new failures with a fix step, and has the fix reviewed (only its own commits and,
  for a conflict, how it was resolved). These tries don't count toward `max_fix_rounds`; after two failed
  tries the ticket is blocked and the work branch is unchanged. Failures already on the work branch don't
  stop the merge. Uncommitted files in the way are named, never touched. `scheduler.js resume` goes on with
  what is left. `/factory:run` doesn't use it yet.
- A review can report a `[ticket]` problem when the ticket itself is wrong and no commit could meet it,
  giving the reason. The ticket runner then blocks the ticket at once with that reason, without starting
  a fix step or using up fix rounds; merge fixes block instead of starting another try. Other failed
  reviews work as before.
- `ticket-runner.js start <ticket> --branch <branch>`: start from a branch that isn't checked out.
- `run-step.sh --role suite`: only run the test suite, with no worker.
- On Windows, ending a step with `taskkill /T` no longer leaves programs running that its worker had
  started. A step that times out while its worker is still starting keeps its "timed out" note.
- `runner/ticket-runner.js start <ticket>`: take one ticket through implement, review and test in the
  background, in its own git worktree, ending in a short report. It goes on after the session that
  started it closes. `/factory:run` doesn't use it yet.
- The background runner handles failures as `/factory:run` does: fix rounds with a re-test and a fix
  review, one rerun of a failed step, one move of a simple ticket to the complex engines, waiting out rate
  limits, and fallbacks. A blocked ticket's report says what failed and what was tried. With no fallback
  left, a ticket ends as `out_of_usage` instead of blocked. Uncommitted leftovers are stashed.
- `run-step.sh --suite-from <sha>`: run the suite after a step that was run again and only finished what
  its first try had committed.
- New role `runner` (default `sonnet`): the engine the background runner asks, in one short call without
  tools, for a ticket's level, whether to test it, and which suite failures are new. Labels and settings
  that decide come first. After two bad answers it uses complex, tested, and "the failure is new". Each
  judgment and its reason is in the ticket's `state.json`.
- `run-step.sh --role judge --schema <file>`: a step that answers one question in a fixed JSON shape.
- Node.js is now required, and `/factory:setup` checks for it.
- `run-step.sh --runs-dir <dir>`: run a step in a git worktree and keep its run files in the main
  folder's `.factory/runs`. Settings are read from the main folder too. The worker's file tools are
  limited to the worktree and its ticket's run folder; its Bash commands are not a security boundary.
- Ending `run-step.sh` early, even by force, now ends the worker and everything it started. On
  Windows this and a timeout also reach programs that were missed before, such as a dev server
  started with `npm run`. There, each worker and suite now runs in a Windows job object
  (`runner/step-job.ps1`), which adds about half a second. If that can't be set up, the step stops
  with an error.
- A suite result kept for a commit is put in place whole, so another step never reads half of one.

## 0.1.13

Step status in the herdr app, clean panes, and the orchestrator beside its steps.

- In the herdr app, each step's pane now reports its status: idle while it waits for the step,
  working while the step runs (with the worker's latest note as the message), and done (with the
  review's or test's verdict) or error when it ends. Before, the panes only showed a shell.
- The watcher run without `--fresh` no longer stops at once when the step hasn't started yet.
- In the herdr app, the step panes show only the steps: each pane's program is the new
  `runner/watch-lane.js`, started by herdr, instead of a shell with the watcher typed into it, so
  there is no prompt and no command line. A step is handed to its pane through
  `.factory/runs/herdr-lanes/<lane>.json`. Panes from an earlier version are replaced.
- In the herdr app, the orchestrator (the Claude Code session running the factory) moves into the
  `factory · <repo>` space on the first step, left of the steps, and that space is shown: implement
  top right, review and test below it. If it was the only pane of its tab, a shell is left in its
  place so that space stays open. Move it back and it stays there; a later run's orchestrator sends
  the earlier one back to where it came from. `FACTORY_HERDR_MOVE=0` turns the move off.
- `watch-step.js --since <ms>`: with `--fresh`, count files written from that time.

## 0.1.12

The herdr app.

- The live view now works in the herdr app (herdr-app with herdr-core), not only in standalone herdr.
  Inside it (`HC_TERMINAL_ID` set), steps show in a `factory · <repo>` space opened in the background,
  with the same grid as before: implement and fix on the left, review top right, test bottom right.
  The panes it made are kept in `.factory/runs/herdr-app.json`, so every ticket reuses them.
- `watch: auto` turns the view on inside either kind of herdr.
- An interrupted run no longer leaves the shutdown guard armed: the orchestrator cancels it when
  you next talk to it without resuming, and a run without `shutdown` cancels an earlier run's guard.
- A sub-issue named on its own runs alone. The orchestrator no longer widens the run to the parent's
  other sub-issues; name the parent to run the whole set. The run's first line says so.

## 0.1.11

Shutdown when done.

- New run option `shutdown`: the computer turns off two minutes after the run ends, finished or
  stopped. The final report is also saved to `.factory/runs/report.md`.
- A watchdog (`runner/shutdown-guard.js`) runs as its own process for the whole run, so it still works
  if the orchestrating session hangs, waits on a prompt or runs out of usage. When nothing under
  `.factory/runs/` changes for `shutdown_idle_minutes` (default 90), it shuts down by itself.
- "cancel shutdown" (or `shutdown-guard.js cancel`) stops it; on Windows `shutdown /a` also works
  during the countdown.

## 0.1.10

Progress notes, a short live view, and herdr.

- Every worker (implementer, fixer, reviewer, tester) writes one-line progress notes as it works:
  what it's doing next, or what it decided and why. Each note goes in the same message as the next
  tool call, so it costs no extra turn.
- The live view (`watch-step.js`) now shows a step's story by default: each note with its time, a dim
  count of the tools used between notes, and a short final answer. Every item is cut to one line.
  When a worker goes eight tool calls without a note, the first sentence of its latest thinking
  stands in. `--full` gives the old detailed view.
- herdr: when Claude Code runs inside a herdr pane, the steps show in a `factory · <repo>` workspace,
  opened in the background, as one grid tab `steps`: implement and fix steps on the left, review top
  right, test bottom right, all visible at once. Every ticket reuses the same three panes, each step
  under a `#<n> <step>` header (`runner/herdr-pane.js`).
- `watch` now defaults to `auto`: on inside herdr, off elsewhere.

## 0.1.9

The full test suite runs once per step, by the runner.

- With `test_command` set, implement and fix steps get the new runner option `--suite`. The worker is
  told not to run the full suite and to run only the tests for what it changed. After the step commits,
  the runner runs the suite once, and the orchestrator sends any new failure to the fix round with the
  review's problems, even for an untested ticket. In one Unity project's history, implementers ran the
  full suite up to nine times per step, about 100 minutes of waiting over 38 tickets.
- New failures are found by comparing with the suite at the step's starting commit (normally the
  previous ticket's result), or with the known failures in project.md when there is none.
- Suite results are now kept per commit in `.factory/runs/suite/<sha>.txt`, shared across tickets. A
  test step at the same commit reuses the run. `--suite-timeout` (default 15m) limits it.

## 0.1.8

Reviews see the parent spec.

- When a ticket is a sub-issue (expanded from a parent, or with a native parent link), its review task
  also carries the parent issue. The reviewer treats it as context: it reports a **spec** problem only
  when the diff contradicts the parent, never for parts other tickets cover. Fix reviews don't get it.
- `state.json` records each ticket's `parent`.

## 0.1.7

Fixer role.

- New optional `roles.fixer` (and run option `fixer=<engine>`). The first fix round still resumes the
  implementer's session on its engine. When that fix doesn't pass, later rounds start a fresh session
  on the fixer's engine with the ticket, the diff and the problems. This lets a cheap implementer try
  first, with a stronger model taking over only when it gets stuck. Unset: no change.
- Play-test fixes (a failed check you report after the run) get their own rules: first attempt on
  the implementer, then the fixer if the fix review fails or you say it's still wrong. They don't use
  up `max_fix_rounds` and never block or revert the ticket; after two attempts the orchestrator asks you.
- `/factory:config` with no arguments now opens a picker menu for engines, mode, watch windows
  and other settings, and asks whether to save for all projects or this one. `/factory:config show`
  only prints the settings.

## 0.1.6

Reuse and simplicity.

- The implementer checks for existing code before writing new code (a new **Where things live**
  section in project.md says which folders hold what) and writes the simplest code that meets the
  acceptance criteria. Close matches follow three cases: use as is; extend only when today's behaviour
  is kept (and run its other callers' tests); otherwise leave it and note a `consolidate:` line.
- New NOTES lines from the implementer: `new shared:` and `consolidate:`.
- The reviewer has two new problem kinds, **duplicate** and **overbuilt**, that fail a ticket only in
  clear cases; borderline cases go to a new non-blocking `SUGGESTIONS:` section. A change to existing
  shared code that breaks another caller is a **bug**.
- The orchestrator keeps those lines in `state.json`, can update **Where things live** from
  `new shared:` lines in the Docs step, and lists **Consolidation candidates** in the final report.
- Setup drafts **Where things live** from the source tree, and adds it to existing project files.
- Fix: on Windows, watch windows opened as an empty `cmd` prompt. Git Bash rewrote `cmd /k` to
  `cmd K:/`, so the watcher never started.

## 0.1.5

Plan usage per run.

- New `usage_report` setting (on by default). The orchestrator snapshots your Claude plan's 5-hour and
  weekly utilization at the start and end of a run (`runner/plan-usage.sh snapshot`: one tiny Haiku
  call, about two seconds) and the final report says how much each window used, e.g.
  `5-hour: 62% -> 81%, used 19 points`. The runner also records the usage samples each plan step's
  log carries (`.factory/runs/usage.log`), so a window that resets mid-run is still counted right.

## 0.1.4

Watch workers live.

- New `watch` setting (and run option, and runner `--watch` / `FACTORY_WATCH=1`):
  each step gets a live view of its event stream as readable text (a tab of the Terminal panel when
  the orchestrator runs in the Claude Code app, else a terminal window opened by the runner), showing the
  agent's thinking, messages, tool calls, short tool results, refusals and the final verdict. New
  `runner/watch-step.sh` (also usable by hand: `watch-step.sh <ticket> <step>`) and `watch-step.js`
  (`--fresh` ignores an earlier attempt's log, for a watcher started before its step). Tool calls
  are coloured by kind (reading, editing, running, agents) and the verdict is highlighted.

## 0.1.3

Faster test steps. Profiling real runs showed testers ran the full suite 2 to 4 times per step
(each time to read the output a different way, after a refused attempt to save it), spent many turns
reviewing code, and re-checked everything after a fix.

- New `test_command` setting and runner option `--pretest`. The runner runs the suite once before the
  tester starts, saves the output to `<step>.automated.txt`, keeps it per commit for reuse, and tells
  the tester not to run the full suite. The summary gains `automated_exit_code`.
- The tester no longer reviews the code (the reviewer does), and is told which command shapes get
  refused, so it stops losing turns to permission denials.
- A re-test after a fix checks only what failed plus what the fix changed; earlier PASSED and NEEDS
  HUMAN lines are carried over.
- Default test turn limit lowered from 150 to 80.
- Engines per ticket level: a role can be `{ "simple": "<engine>", "complex": "<engine>" }`. The
  orchestrator rates each ticket before implementing (rules, networking, shaders, shared code or several
  systems are complex; contained tuning, data and asset work is simple; unsure is complex; labels
  `factory:simple` / `factory:complex` force it). A simple ticket that fails implementing twice, or still
  fails review after one fix round, is escalated to complex. The final report splits time and cost by level.
- New `mode` setting for which tickets get the test step. `auto` (the new default) decides per ticket
  after implementing: tickets whose WHAT TO TEST steps check values, rules or state are tested, and
  tickets about looks, feel and sound (which a tester hands back to a person anyway) aren't. Issue
  labels `factory:test` / `factory:no-test` force it. `full` tests every ticket (the old behaviour),
  `light` none. Untested tickets are still reviewed and fixed, end `factory:needs-human`, and the run
  ends with one play-test list of their WHAT TO TEST steps; a failure the user reports gets a fix round.

## 0.1.2

- New `close_done` option (default `false`). When on, a ticket that ends `factory:done` is closed with a
  comment naming its commit and branch, and an expanded parent is closed at the end of the run once none
  of its sub-issues are open. Tickets that end `factory:needs-human` stay open.

## 0.1.1

Fixes from the first real `/factory:setup` run.

- Setup writes nothing and creates no labels until you confirm. The drafts, the verification results and
  the labels to create are shown together, with one question, instead of files being written first.
- New verify step: setup runs the Preflight commands, the quick read-only Checks and Testing commands,
  and (when it takes under about 5 minutes) the test suite once, so the known-failures list comes from a
  real result rather than from memory. Anything not run is reported as unverified.
- The optional `tdd` check looks only at the skills available in the session, so it no longer reports
  contradicting results.

## 0.1.0

First public version, rebuilt from a single-project skill.

- Plugin with three skills: `/factory:run`, `/factory:setup`, `/factory:config`.
- The factory's own role prompts (`roles/implementer.md`, `reviewer.md`, `tester.md`), so it no longer
  depends on other skills being installed under particular names.
- Per-project `.factory/project.md` and `.factory/config.json`, drafted by `/factory:setup`.
- Engines as `.env` files: Claude plan models built in, any Anthropic-compatible provider by example.
  Keys come from an environment variable or a command, never from the file.
- Cross-platform bash runner (macOS, Linux, Windows via Git Bash) with per-role permissions, turn
  limits, wall-clock timeouts that stop the whole process tree, and status from the API error code
  instead of loose text matching.
- Review and test in parallel; one combined fix round; fix-only reviews; revert and skip-dependents on
  a blocked ticket; leftover changes stashed between tickets; resumable runs.
