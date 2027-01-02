# claude-factory

A Claude Code plugin that runs GitHub tickets through an unattended pipeline. One ticket at a time, a
headless Claude Code session implements it, a second reviews it against the ticket, a third tests it,
and problems go back to the implementer for a fix. You pick the engine for each role: your Claude plan,
an Anthropic API key, or any Anthropic-compatible provider. At the end you get one combined list of the
checks only a person can do.

```
/factory:run 412-418

#416 → 417, 418, 420 · implementer sonnet, reviewer deepseek, tester sonnet
#417 Siren pull-over: done (a1b2c3d), 2 checks for you
#418 Radio chatter: done (e4f5a6b), 1 check for you
#420 Pursuit timer: blocked (review: acceptance criterion 3 missing after 2 fix rounds)
```

## How it works

```
                 ┌───────────── for each ticket, in dependency order ─────────────┐
 GitHub issues → │ implement → ┬ review ┬ → both pass → label done / needs-human  │ → one checklist
 (ready label)   │             └ test   ┘                                         │   for you
                 │                 │ any fail                                     │
                 │                 └→ fix (same session) → re-test + review fix ↺ │
                 └────────────────────────────────────────────────────────────────┘
```

- **Your Claude Code session runs preflight and queues the tickets.** The detached scheduler starts
  workers, merges passing tickets, updates GitHub, and writes the combined report while you keep working.
- **Every step is a fresh headless `claude -p` run** with its own role prompt (`roles/`), the project's
  `.factory/project.md`, its own permissions, a turn limit, and a wall-clock timeout.
- **Review and test run in parallel.** Review only reads the committed diff and test runs the program,
  so neither waits for the other. All problems from both go to one fix round.
- **Reuse over new code.** The implementer looks for existing code before writing its own and keeps it
  simple. The reviewer fails a ticket for **duplicate** or **overbuilt** code only in clear cases;
  borderline ones become non-blocking suggestions, listed with the implementer's `consolidate:` notes
  as **Consolidation candidates** in the final report.
- **Reviews see the parent spec.** When a ticket is a sub-issue, its review also gets the parent issue,
  so a ticket that meets its own criteria but contradicts the plan it came from still fails.
- **Fixes are reviewed too.** A fix review covers only the fix commits, so it's quick.
- **A blocked ticket's commits are reverted** (configurable) and tickets that depend on it are skipped,
  so later work never builds on a broken change.
- **Nothing is pushed** and no pull request is opened. You do that.

## Requirements

- [Claude Code](https://docs.claude.com/en/docs/claude-code) with the `claude` CLI on your PATH
- [GitHub CLI](https://cli.github.com/) (`gh`), signed in, and a repository with a GitHub remote
- [Node.js](https://nodejs.org/) (`node`) on your PATH
- bash: built in on macOS and Linux. On Windows, Git Bash, which Claude Code on Windows already requires
- Tickets as GitHub issues, ideally with an **Acceptance criteria** checklist and a **Blocked by**
  section listing `#numbers`

## Install

In Claude Code:

```
/plugin marketplace add cbuntrakulsuk/claude-factory
/plugin install factory@claude-factory
```

Then, in each repository you want to use it in:

```
/factory:setup
```

Setup checks your tools, reads the codebase to draft `.factory/project.md` (how to build, test and look
at the product) and `.factory/config.json`, and runs the commands in them to check they work, including
the test suite once to record which tests already fail. It proposes `worktree_setup` (how to prepare a
new worktree, such as `npm ci`), `worktree_copy` (git-ignored local files each worktree needs) and
`max_parallel_tickets`, and checks that the project's test, lint and typecheck commands don't pick up
files in `.factory/worktrees/`. It then shows you the drafts, the results and the labels it would create,
and writes nothing until you confirm. Last, it checks every engine. Commit the `.factory/` files it
writes; run output goes to `.factory/runs/`, which is git-ignored.

## Use

```
/factory:run 412                 one ticket
/factory:run 412-418 430         a range and a single ticket
/factory:run 416                 a parent issue: runs its open sub-issues
/factory:run 417                 one sub-issue of #416: runs just #417
/factory:run queue               every open issue with the ready label
/factory:run resume              continue a run that stopped
/factory:run 412 reviewer=deepseek all=sonnet fallback=haiku
/factory:run queue shutdown      turn the computer off when the run ends or gets stuck
```

Or just say it. "Let's start on #412" gets a short read of the ticket, with what it will change and what
is unclear, and one question: anything to steer, or go? Say "start #412, just go" to skip the question.
Plain words work for the options ("start 412 and 413, skip testing"), and "also start #420" adds a ticket
beside the ones running. Workers see only the issue, so a change you ask for at that point is added to it.
Ask "how are the tickets going?" at any time. Talking about an issue starts nothing.

The command checks the project, confirms any uncommitted changes, and queues eligible tickets.
It makes tickets with clearly overlapping file changes wait. `queue` skips issues already on the
board awaiting their final label. Mode, engine, fallback and watch overrides belong to the command.

The next Claude Code reply after a command finishes ends with a single line such as
`#412 finished, 2 checks for you`. A later session can deliver it if the original session closed.
Ask for the combined report to see the checks, or run
`node <plugin>/runner/session.js report [command-id]`.
If an upgrade finds an unfinished run in `.factory/runs/state.json`, Factory reports where it was saved.

**Shutdown.** With `shutdown`, the scheduler requests shutdown after writing the report and letting
other active work finish. A watchdog can also shut down if the run stops progressing. The idle
threshold is the larger of `shutdown_idle_minutes` and the longest step timeout plus 30 minutes.
There is a two-minute grace period. Run `node <plugin>/runner/shutdown-guard.js cancel` from the
project to cancel it. If the watchdog can't be started, the report says so. On Windows, `shutdown /a` also stops a shutdown that is counting down.
On Linux, `systemctl poweroff` needs to work for your user.

**Live view.** Workers run headless by default. Set `watch` to `true` or add `watch` to a command to
watch one ticket at a time. The view shows progress notes and step results in [herdr](https://herdr.dev)
or in a terminal window. In herdr it reuses the implement, review and test panes.

You can also watch any step yourself with `bash <plugin>/runner/watch-step.sh <ticket> <step>` from
the project, or see everything it did (thinking, each tool call and result) with
`node <plugin>/runner/watch-step.js --full .factory/runs/<ticket>/<step>.jsonl`.

`/factory:config` shows or changes the saved settings:

```
/factory:config                          show everything, then pick what to change from a menu
/factory:config show                     show everything and where each value comes from
/factory:config fixer sonnet --user      a stronger engine for fixes after the first
/factory:config reviewer deepseek        set a role's engine for this project
/factory:config all sonnet --user        set all roles for all your projects
/factory:config fallback deepseek sonnet
/factory:config review_and_test sequential
```

## Engines

An engine is a small `<name>.env` file. The runner looks for it in `.factory/engines/` (this project),
then `~/.claude/factory/engines/` (you), then the plugin's `engines/`. The plugin ships `sonnet`, `opus`
and `haiku`, which use however your `claude` CLI is signed in, usually your Claude plan.

For another provider, copy an example from `engines/examples/` to `~/.claude/factory/engines/`:

```sh
# ~/.claude/factory/engines/deepseek.env
ANTHROPIC_BASE_URL=https://api.deepseek.com/anthropic
ANTHROPIC_MODEL=deepseek-flash[1m]
ANTHROPIC_DEFAULT_SONNET_MODEL=deepseek-flash[1m]
CLAUDE_CODE_SUBAGENT_MODEL=deepseek-flash
FACTORY_KEY_ENV=DEEPSEEK_API_KEY
```

| Setting | Meaning |
|---|---|
| `ANTHROPIC_*`, `CLAUDE_*` | Exported for that step only. `ANTHROPIC_BASE_URL` makes it a compatible engine. |
| `FACTORY_MODEL` | Passed as `claude --model` (`sonnet`, `opus`, `haiku`, or a full model id). |
| `FACTORY_KEY_ENV` | Name of the environment variable holding the key. |
| `FACTORY_KEY_CMD` | Instead: a command that prints the key, e.g. from your OS keychain or password manager. |
| `FACTORY_KEY_TARGET` | Where the key goes: `ANTHROPIC_AUTH_TOKEN` (default) or `ANTHROPIC_API_KEY`. |
| `FACTORY_KEEP_ENV` | Space-separated inherited variables to keep (see below). |

Keys never go in engine files: the runner refuses `ANTHROPIC_AUTH_TOKEN` or `ANTHROPIC_API_KEY` written
in one, so a project's `.factory/engines/` is always safe to commit.

Each step starts with every inherited `CLAUDE*` / `ANTHROPIC*` variable cleared, except
`CLAUDE_CONFIG_DIR`. Without that, a run started inside the Claude desktop app or an IDE would inherit
that session's endpoint and account and ignore the engine. If you rely on one of those variables (for
example `ANTHROPIC_API_KEY` for plain `claude`), list it in the engine's `FACTORY_KEEP_ENV`, or use
`engines/examples/anthropic-api.env`.

`/factory:setup` and `/factory:config` check engines with `run-step.sh --check --engine <name>`, which
reports whether it's usable and why not, without printing the key.

When an engine runs out of credit or hits a usage limit, every role on it switches to its entry in the
`fallback` map for the rest of the run. Rate limits are retried after a wait first.

## Configuration

Settings merge from `defaults.json` (built in), `~/.claude/factory/config.json` (all your projects), and
`.factory/config.json` (one project). Later files win; objects merge key by key.

| Key | Default | Meaning |
|---|---|---|
| `roles.implementer` / `.reviewer` / `.tester` | `sonnet` | Engine per role. The first fix round uses the implementer's engine, resuming its session. A role can instead be `{ "simple": "<engine>", "complex": "<engine>" }`: the orchestrator rates each ticket simple or complex before implementing (labels `factory:simple` / `factory:complex` force it; unsure means complex) and uses that level's engine. A simple ticket whose implement step fails twice, or whose review still fails after one fix round, is escalated to complex. |
| `roles.fixer` | unset | Optional engine for fix rounds after the first: when a fix still fails its checks, the next round starts a fresh session on this engine (e.g. a cheap implementer with `"fixer": "sonnet"`). Unset: every fix round uses the implementer. Also a run option, `fixer=<engine>`. |
| `roles.runner` | `sonnet` | One engine, which the background runner asks for the three things a script can't decide: a ticket's level, whether to test it (`auto`), and which suite failures are new. Each is one short call with no tools and a fixed answer shape, so a cheap engine will do. Labels and settings that decide come first, with no call. After two bad answers it takes the careful choice: complex, tested, and the failure is new. |
| `fallback` | `{}` | Engine → engine to switch to when it runs out of usage. |
| `ready_label` | `ready-for-agent` | Label `queue` picks up; removed when a ticket is done. |
| `allow.implement` / `.review` / `.test` | `[]` | Extra permission rules per role, e.g. `"Bash(npm test:*)"`. |
| `max_turns.<role>` | 200 / 120 / 60 / 80 | Turn limit for implement / fix / review / test. |
| `timeout_minutes.<role>` | 60 / 40 / 20 / 45 | Wall-clock limit; the step is stopped when it runs out. `timeout_minutes.setup` (default `15`) is how long `worktree_setup` may run. |
| `test_command` | `null` | The project's automated test command. When set, the runner runs it once after each implement or fix step that commits, and before each test step, reusing the result at the same commit. Workers never run the full suite themselves: implementers run only the tests for what they changed, and new failures (compared with the suite at the step's starting commit, or the known failures in project.md) go to a fix round. |
| `worktree_setup` | `null` | A command run once in each new ticket worktree before the implement step, such as `"npm ci"`. If it fails or runs longer than `timeout_minutes.setup`, the ticket is blocked with its output. |
| `worktree_copy` | `[]` | Files and folders relative to the repository root, e.g. `[".env", "assets/music/*.ogg"]`. Only regular files ignored by Git in both checkouts are copied. Links, Git pathspec magic and Factory's runs and worktrees folders are excluded. Missing paths appear in the report. |
| `max_parallel_tickets` | `2` | Most tickets that may run at once, each in its own worktree. Set `1` for a project that can't run twice at once, such as a heavy Unity project. Merges still happen one at a time. |
| `max_budget_usd` | `null` | Per-step spend limit (`--max-budget-usd`, API billing only). |
| `max_fix_rounds` | `2` | Fix rounds before a ticket is blocked. |
| `mode` | `auto` | Which tickets get the test step. `auto` decides per ticket from its WHAT TO TEST list: tickets about values, rules and state are tested, tickets about looks, feel and sound aren't (label an issue `factory:test` or `factory:no-test` to force it). `full` tests every ticket, `light` none. Untested tickets are still reviewed, and you play-test them from one list at the end of the run. `/factory:run ... auto`, `light` or `full` overrides it for one run. |
| `review_and_test` | `parallel` | Or `sequential`: test only after review passes. |
| `on_blocked` | Deprecated | Ignored. A blocked ticket keeps its worktree and branch. |
| `close_done` | `false` | Close a ticket labelled `factory:done`, with a comment naming the commit, and close an expanded parent once none of its sub-issues are open. `factory:needs-human` tickets stay open. |
| `watch` | `false` | Open live views for one ticket at a time. The old `"auto"` value is treated as off. |
| `shutdown_idle_minutes` | `90` | With the `shutdown` run option: how long `.factory/runs/` may go unchanged before the run counts as stuck and the computer shuts down. Keep it above your longest `timeout_minutes`. |
| `usage_report` | `true` | Snapshot your Claude plan's 5-hour and weekly usage at the start and end of a run (one tiny Haiku call each) and report how much the run used, counting window resets. Steps on your plan add samples along the way. |
| `rate_limit_retries`, `rate_limit_wait_seconds` | `2`, `60` | Retries on a rate limit before falling back. |

### `.factory/project.md`

This is the only per-project knowledge the workers get, so keep it concrete. The sections are:
**About**, **Where things live** (one line per area of the code: what it holds -> folder; the
implementer searches there for existing code before writing new code), **Preflight** (commands that
must pass before a run), **Checks** (what the implementer runs),
**Testing** (how the tester runs the tests and sees the product working, plus known failures and
anything that hangs), **Review** (extra standards docs; paths to leave out of the diff), **Who checks**
(tags that group the final checklist), **Docs** (what the orchestrator updates after a run) and
**Orchestrator-owned files**. See `templates/project.md`, and `examples/unity/` for a full example.

## What the workers can and can't do

Each step runs with an allow list and a deny list. Deny rules always win, so a project's `allow` rules
can add commands but can't reopen anything below.

| | implement / fix | review | test |
|---|---|---|---|
| Read files, search, `git status/diff/log/show/blame` | yes | yes | yes |
| Edit and write files | yes | no | no |
| `git add <files>`, `git commit` | yes | no | no |
| `git add -A` / `.` / `-u`, `git commit -a` / `--amend` | no | no | no |
| `git push`, `checkout`, `switch`, `reset`, `rebase`, `merge`, `stash`, `clean`, `restore`, `revert`, `branch`, `tag`, `config`, `remote` | no | no | no |
| `gh pr`, `gh issue edit/close/comment/create`, `gh api`, `gh repo`, `gh label`, `gh release` | no | no | no |
| `rm`, `rmdir` | no | no | no |
| Sub-agents | yes | no | no |
| Start more tickets (`/factory:run`) | no | no | no |
| Project commands | `allow.implement` | `allow.review` | `allow.test` |

The orchestrator (your session) does the labelling, commenting, stashing of leftovers, and reverting
of blocked tickets, under your normal Claude Code permissions.

## Running one ticket in the background

`/factory:run` doesn't use this yet. From the project's main folder, on your work branch:

```sh
node <plugin>/runner/ticket-runner.js start 412
```

This starts a runner of its own for #412 and returns. The runner goes on when you close the session that
started it. It works in the git worktree `.factory/worktrees/412`, on the branch `factory/412`, so your
main folder doesn't change. It implements the ticket, then reviews and tests it, and writes
`.factory/runs/412/report.md`. It asks the `roles.runner` engine for the ticket's level, whether to test it
and which suite failures are new; each answer and its reason is in `state.json`. It never merges, pushes, or changes anything on GitHub.

Before the implement step in each new worktree, the runner copies the git-ignored files listed in
`worktree_copy` from the main folder and runs `worktree_setup`, if one is set. Missing copied files are
named in the report, and a setup command that fails or runs too long blocks the ticket with its output.
Each live worktree gets its own `FACTORY_PORT` (from 4100), passed to every step and test suite that runs
in it, so two dev servers don't collide.

Git normally leaves copied files out of commits. Keep their ignore rules in place and avoid
force-adding them. Docs uses the same preparation. If the scheduler stops during Docs setup,
it checks the saved setup result on restart. If completion is uncertain, it reports the interruption
instead of repeating a command that may already have changed the worktree.

Suite results in `.factory/runs/suite/` are shared by commit across worktrees. This assumes the
same tests and expected results regardless of port or local environment. If the command, dependencies
or environment change without a new commit, clear the affected cached results while the runners
are idle. Worktree setup never uses this cache.

It handles failures as `/factory:run` does, without asking anyone:

- What the review, the test and the suite find goes into one fix round, then a re-test of the failed steps
  and a review of only the fix, up to `max_fix_rounds`.
- A review that finds the ticket itself wrong (a `[ticket]` problem that no commit could meet) blocks the
  ticket at once with that reason, without a fix round.
- A step that fails or times out runs once more, and a worker that didn't commit is asked to finish. A
  simple ticket can move to the complex engines, once.
- A rate limit is waited out. An engine out of usage gives way to its `fallback`. With none left the ticket
  ends as `out_of_usage`, not blocked, with its work kept. There is no command yet to pick it up again.
- A blocked ticket keeps its worktree and branch (`on_blocked` doesn't apply), and its report says what
  failed and what was tried.
- Files a step leaves uncommitted are stashed (`git stash list`) and named in the report.

- **Progress**: `.factory/runs/412/state.json`, and `runner.log` beside it.
- **Starting again** is refused while the ticket has a live runner, or a branch or worktree from an earlier
  try. The message says what is in the way and how to clear it without losing work.
- **On Windows**, the runner is started outside the job object that a terminal window can keep its programs
  in. If Windows doesn't allow that, closing the window may end the runner; `start`, `state.json` and the
  report then say so.

### Directions

What you say about a ticket ("use the blue one, leave the menu alone"), before it starts or while it runs,
goes to its workers in your own words, and wins over the ticket where the two disagree. In conversation the factory
saves it for you. By hand:

```sh
echo "Use the blue one" | node <plugin>/runner/directions.js add 412
```

Each direction is added to `.factory/runs/412/directions.md`. Every implement, fix, review and test step
gets that file, and so do the questions about its level and whether to test it. Nothing of it is posted on
the issue: if the ticket is blocked, the comment there points to the report instead of giving the reason.

While a ticket runs, a new direction applies from its next step, and the command prints which step that is:

- **Before the implement step starts**: that step gets it.
- **During or after it**: a fix step of its own, `fix-directions-<n>`, then the usual checks. It doesn't count
  toward `max_fix_rounds`.
- **During a review or test**: once that ends. If the checks fail, the next fix round gets it along with what
  they found. If no round is left, it gets its own step, along with what they found.
- **After the checks passed**: a fix step and new checks before the ticket is merged, with fix rounds of their
  own.
- **After the merge**: no step gets it, and the command says so. Start a play-test fix for it (below).

With `mode` `auto`, a ticket that wasn't to be tested is judged again after such a step. Reviews and tests get
a direction once a fix step has had it. `state.json` has the directions each step was
given under `directions_given`, and the ones in the work under `directions_applied`. Editing a direction in
the file makes it a new one.

Directions stay when the ticket is started again;
edit or delete the file to change that.

### Play-test fixes

When a merged ticket doesn't work right, or you want it changed, say so: "#412 is merged but the siren never
stops". It runs again to fix that, and merges like any other ticket. By hand:

```sh
echo "The siren never stops" | node <plugin>/runner/scheduler.js fix 412
echo "It still doesn't" | node <plugin>/runner/scheduler.js fix 412 --still
```

- Your words are the problem to fix, and are kept with the ticket's directions. If you gave them as a direction
  already, use `--saved` instead of giving them again.
- A new runner works in a new worktree, made from the work branch you are on, which must have the ticket's merged
  work. The steps are a fix, `fix-play-<n>`, and a review of only the fix's commits. There is no test step: its
  steps to try are in the report, for you.
- The first attempt goes on in the implementer's session when that can still be found, else it starts fresh with
  the ticket's text. If it doesn't pass, or you say the same thing is still wrong (`--still`), the next attempt
  uses `roles.fixer`, when it is set.
- After two attempts at the same problem it stops. If the second failed its checks, the ticket is blocked and its
  report says what was tried. If it was merged, another `--still` is refused, and says what was tried. Without
  `--still` it is a new problem, with two attempts of its own.
- Attempts don't count toward `max_fix_rounds`. What was merged earlier stays merged, whatever happens, and tickets
  that were waiting for it don't wait for the fix, unless both change the same files.
- The earlier run's report and other files move to `.factory/runs/412/run-1/` (then `run-2/`, and so on). If the
  old branch `factory/412` has commits that aren't in the work branch, it is renamed to `kept/412-<commit>`.
- While a fix is running, give a direction instead. After a blocked fix, remove its worktree first; the
  command says how.

## Queuing tickets in the background

```sh
node <plugin>/runner/scheduler.js queue 412 413
node <plugin>/runner/scheduler.js queue --wait 413:412:src/audio.js 412 413
```

This queues the tickets, as one command, for the branch you are on, and returns. A scheduler in the background
runs them as above, up to `max_parallel_tickets` at once, each in its own worktree, and merges each one that
passes into that branch, one merge at a time. `/factory:run` uses this scheduler after preflight.

- **Order**: a ticket starts only when the scheduler can verify that every ticket its **Blocked by** section
  (or GitHub blocking link) names has merged into its target branch. For a closed issue outside the board,
  the local `factory/<number>` branch can provide that evidence. A ticket whose blocker is blocked keeps waiting,
  and one whose blocker is open and not queued isn't started; the board says which. `--wait
  <ticket>:<other>:<files>` adds the same kind of wait between two queued tickets, with the reason that both
  change the same part of `<files>` (comma-separated); it can be repeated.
- **Side by side**: tickets that start together get the same starting commit, so they don't see each other's
  changes while they work. Merges wait their turn.

- **Merging**: your work branch is brought into the ticket's branch, in the ticket's worktree, and
  `test_command` runs there. Then the work branch moves forward to exactly the commit that was tested, also
  when you have another branch checked out. If it moved meanwhile, the merge starts over. Without a
  `test_command` the ticket is merged without a suite run, and its report says so. Nothing is pushed.
- **A conflict or a new failure** goes back to the ticket's runner, in the ticket's worktree. It says which
  suite failures are new; failures already on the work branch don't stop the merge. For a conflict it runs a
  fix step that resolves the conflicting files and finishes the merge commit; new failures go to a fix step
  too. The runner checks for leftover conflict markers. The reviewer compares the resolved files with
  both parents and checks the fix commits together, leaving out other tickets' work. An interrupted or
  rejected fix still needs approval before it can merge. After two failed tries the ticket is blocked
  and the work branch stays unchanged. These tries are separate from `max_fix_rounds`. If you fix it in
  the ticket's worktree and commit, `queue` that ticket again. Its merge gets two fresh tries, including
  a review of any pending resolution before the runner makes further changes.
- **Out of usage**: when one runner finds an engine out of usage it is recorded for the project, and the
  other runners switch to their `fallback` on their next step. With no `fallback` left the ticket ends as
  `out_of_usage` and waits for the next request. Run `scheduler.js resume` to let runners try the engines again. A `queue` request does that too when no ticket is being worked on.
- **Your uncommitted files** are never touched. If they are in the way of a merge, the board names them.
  Commit or move them, then run `scheduler.js resume`.
- **The board**, `.factory/runs/status/board.json`, lists every ticket with its command, state (`waiting`,
  `running`, `merging`, `merged`, `blocked`, `out_of_usage`), step, what blocks it (`blocked_by`), and what
  it waits for (`waits_for.why`).
- A merged ticket's worktree is removed, and its branch `factory/<ticket>` is kept. If the worktree can't be
  removed yet, that is tried again later.
- The scheduler ends when nothing can go on. If it was ended early, `queue` or `resume` starts one that
  continues from the board.
- The scheduler updates progress labels while tickets run. Once every ticket in a command has merged,
  blocked or been skipped, a small implementer step handles the project's Docs instructions in a separate
  worktree. Set the Docs section to `none` to skip it. The scheduler then sets final labels, comments on
  blocked tickets and, with `close_done`, closes tested tickets with no human checks left. Use
  `queue --parent 410 412 413` when 412 and 413 came from expanding 410. Repeat `--parent` for more
  expanded parents. Only those parents are checked for closure once all their sub-issues are closed.
  Docs and GitHub failures appear in the combined report at `.factory/runs/commands/<request>/report.md`.
  Docs uses the same conflict resolution, fix review and suite comparison as a ticket. GitHub updates can
  continue while the next ticket runs. On upgrade, the scheduler leaves completed commands from older
  boards alone. It finishes commands that still had work in progress.

## Files a run writes

```
.factory/runs/
  state.json                     legacy state from older versions, if present
  <ticket>/<step>.task.md        what the runner asked
  <ticket>/<step>.prompt.md      the full prompt sent (role + project + task)
  <ticket>/<step>.jsonl          live event stream
  <ticket>/<step>.stderr.txt     claude's stderr
  <ticket>/<step>.result.json    final result event; its "result" is the step's answer
  <ticket>/<step>.summary.json   ok, status, session id, cost, turns, duration
  <ticket>/state.json            background runner: where the ticket is
  <ticket>/directions.md         what you said about how to do the ticket, in your own words
  <ticket>/baseline.automated.txt  background runner: the suite at the starting commit, when it was kept
  <ticket>/report.md             background runner: the result
  <ticket>/run-<n>/              all of a ticket's files from before a play-test fix, oldest first
  <ticket>/merge-gate            scheduler: closing while it merges the ticket, then merged
  <ticket>/runner.lock           background runner: its process id and start time, while it runs
  <ticket>/runner.log            background runner: what it did
  <ticket>/merge-<n>.*           scheduler: the suite after a merge
  status/board.json              scheduler: every ticket and command
  requests/                      scheduler: what it was asked and hasn't done yet
  ports.json                     each live worktree's FACTORY_PORT
  engines-out/                  shared engine outages, reset by scheduler resume, or queue when idle
  <ticket>/worktree-setup.*      worktree_setup's output and summary, when one is set
  scheduler.lock, scheduler.log  scheduler: its process id and start time while it runs, and what it did
  commands/<command>/report.md  combined report
  notices/                      acknowledgements of completion lines shown in replies
  shutdown.json, shutdown.log    with shutdown: the watchdog's state, and what it did and why
```

## Planning tickets

The factory starts from tickets. It works well with skills that produce them, such as a grilling or
design-interview skill to settle the plan and a to-tickets skill that writes thin, vertical-slice issues
with acceptance criteria and blocking links. Small tickets (one system, about 1–1.5k characters) finish
faster and cheaper than large ones. If a `tdd` skill is installed, the implementer uses it.

## Troubleshooting

- **"engine 'x' not found"**: no `x.env` in the three engine folders; copy one from `engines/examples/`.
- **A check "can't run"**: its command isn't allowed for that role. Add a rule under `allow.<role>`.
- **Steps time out**: raise `timeout_minutes.<role>`, or make **Testing** in project.md avoid
  long-running or interactive commands.
- **Engine ignored when started from the desktop app**: the runner clears inherited session
  variables; if you're on a version without that, update the plugin.
- **Costs look wrong for a compatible engine**: Claude Code estimates cost at Anthropic's prices; check
  the provider's own dashboard.

## Development

```sh
bash tests/run-tests.sh                  # runner tests; a fake claude, so no model calls
claude plugin validate .                 # manifest checks
# after changing skills/run/SKILL.md, try the phrases in docs/conversation-checks.md by hand
claude --plugin-dir .                    # try the plugin from this checkout
```

CI runs the tests on Linux, macOS and Windows, plus shellcheck and a check that the JSON files parse. `run-step.sh` is written for bash 3.2
(the macOS default) and needs nothing beyond standard Unix tools. The other scripts need Node, and nothing
from npm.

## License

MIT. See [LICENSE](LICENSE).
