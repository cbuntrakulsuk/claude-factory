---
name: run
description: "Start GitHub tickets in the background factory, or say how they are going. Use when the user asks to start, work on, continue or queue an issue (\"let's start on #123\", \"also start #130\", \"start 123 and 124, skip testing\"), gives a direction for a ticket the factory is running (\"tell #123 to use the blue one\"), says that a ticket the factory merged doesn't work right or should change (\"#123 still doesn't open the door\"), or asks how the factory's tickets are going (\"how's #123 doing?\"). Don't use it when they only talk about an issue: what it says, whether it is a good idea, planning, editing or reviewing it."
---

Queue the work from the project's main checkout. Let the scheduler run the tickets. Read its JSON
receipt and end the turn after acknowledging the request.

## What the user wants

Go by the user's own message:

- **They typed `/factory:run`**: follow **Arguments** and everything after it. Skip **The ticket read**.
  Anything they added about how to do the work is a direction: save it (**Directions**) before **Hand off**.
- **They asked in conversation to start, work on or continue tickets**: turn their words into arguments
  (**Plain words**), then give **The ticket read** before queuing.
- **They said how a ticket that is already queued or running should be done**, such as "make #123's button
  blue after all": follow **Directions** only. It queues nothing. If they don't say which ticket and more
  than one fits, ask.
- **They said that a merged ticket doesn't work right, or should be changed**, such as "the door from #123
  doesn't open": follow **Play-test fixes** only. If they don't say which ticket, find the merged one it is
  about on the board, and ask if more than one fits.
- **They asked how things are going**: follow **Status** only. It starts nothing.
- **Anything else**, such as "what does #123 say?" or "is #123 worth doing?": answer it and start
  nothing. If you can't tell whether they want it started, ask.

Start only the tickets they named. Never add a blocker, a related ticket or the rest of the queue
yourself. If they described a ticket without its number, find it with `gh issue list --search`, and ask
if more than one fits. If there is no such ticket, say the factory needs one and start nothing.

## Plain words

| The user says | Arguments |
| --- | --- |
| "start 123 and 124, skip testing" | `123 124 light` |
| "start 123 and test it properly" | `123 full` |
| "start 412 through 418" | `412-418` |
| "start 123, have opus review it" | `123 reviewer=opus` |
| "do 123 all on haiku" | `123 all=haiku` |
| "start 123 and let me watch" | `123 watch` |
| "start 123 and turn the computer off after" | `123 shutdown` |
| "start everything that's ready" | `queue` |
| "pick up where you left off" | `resume` |
| "continue #123", "try #123 again" | `123`, not `resume`, which goes on with every unfinished ticket. See **Tickets already on the board** |

Use only the options under **Arguments**. If they ask for something none of them does, say so.

## The ticket read

For tickets started from conversation. First check that `.factory/config.json` and `.factory/project.md`
exist. If not, say the factory isn't set up here, and offer `/factory:setup` or doing the work in this
session instead. Stop there. Otherwise read each ticket, check **Tickets already on the board**, and do
steps 1, 4 and 5 of **Preflight**. Then reply with, for each ticket:

1. What it will change, in one or two sentences. For a parent, name the sub-issues that would run.
2. Any directions saved for it earlier, in `.factory/runs/<n>/directions.md`. Quote them and say they still
   apply. If one disagrees with what the issue says now, ask which they want.
3. Anything unclear, missing or contradictory in it, and any open blocker. If nothing is, say so briefly.

End with one question for all the tickets together: anything to steer, or go? Put anything preflight
needs to ask, such as about uncommitted files, into that same question. Then end the turn. Queue nothing
until they answer.

Workers see the issue, not this conversation. So say in the question that anything they want done
differently is passed on to the workers in their own words. When they answer "no" or "not yet", queue nothing. Otherwise apply what they said,
in this answer and in their first message, without asking again:

- **Options**, such as "skip testing": turn them into arguments.
- **Order**, such as "do 124 first": pass `--wait 123:124`. It comes before the issue-number order.
- **Anything about the work itself**, such as "use the blue one" or "leave the menu alone": save it as a
  direction (**Directions**).

Then always do all of **Preflight** that is left, with the new options, and **Select and order tickets**,
before **Hand off**.

Skip the question, and do all of that in the same turn, when they asked for `queue` or `resume`, or already
said to go ("start #123, just go"). Then put what the ticket will change, and anything unclear, in the
receipt. Still ask what preflight needs to ask.

## Directions

A direction is what the user says about how a ticket should be done. Every implement, fix, review and test
step gets the ticket's directions, and they win over the ticket where the two disagree. Save each one as
soon as the user gives it: before you queue its ticket, or at any time while it runs. Do it from the main
checkout, with the Bash tool:

```sh
node "${CLAUDE_PLUGIN_ROOT}/runner/directions.js" add <n> <<'END_OF_DIRECTION'
<the user's words>
END_OF_DIRECTION
```

- It prints which step gets the direction. Tell the user that in your reply, from `says`: for example, "#123
  gets a fix step for it once review-1 ends". Such a step doesn't use up a fix round.
- When `next_step` is null, no step will get it. If that is because the ticket is merged already, start a fix
  with `--saved` (**Play-test fixes**). Otherwise say why, from `says`.
- Use the user's own words, exactly. Don't summarize, correct or translate them. Leave out only what isn't
  about the work, such as "go" or "skip testing".
- If the words only make sense in this conversation, such as "yes, the second one", keep them and add what
  they refer to on a line of its own starting with "Context:".
- Save it for each ticket it is about. For a parent, that is each open sub-issue it affects.
- Don't put directions on the issue, as an edit or a comment. Edit the issue only if the user asks for that.
- To take one back, save what they say now. A later direction wins over an earlier one.
- If saving fails, say so and don't queue that ticket.

Directions stay with the ticket, so they still apply when it is started again. Say in the receipt which
tickets have directions, new or saved earlier.

## Play-test fixes

What the user says about a ticket that is merged already is the problem to fix. The ticket runs again as a fix
in a new worktree, gets a review of only that fix, and merges like any other. Do steps 1 and 2 of
**Preflight**, and then start it without asking first:

```sh
node "${CLAUDE_PLUGIN_ROOT}/runner/scheduler.js" fix <n> [--still] <<'END_OF_REPORT'
<the user's words>
END_OF_REPORT
```

- The words follow the same rules as a direction (**Directions**): exactly the user's own, with a "Context:" line
  if they need one. They are saved with the ticket's directions, so don't save them separately. If they are
  saved already, use `--saved` instead of giving them.
- Add `--still` when the last fix was for the same problem and they say it is still wrong. Leave it out for
  another problem, or when they want it done in a different way. If you can't tell, ask.
- It takes `--engine`, `--fallback`, `--watch`, `--shutdown` and `--usage-since`, as in **Hand off**.
- Say in the receipt that the fix has started, and which attempt it is (`attempt`).
- Refused as `attempts`: two attempts at this didn't work. Tell the user what was `tried`, and ask how to go on.
  With something new to try, start a fix without `--still`.
- Any other refusal: say why, and how to clear it (`how_to_clear`). For a fix that isn't finished, save the words
  as a direction. Before removing a blocked fix's worktree, look at what it holds and ask.
- A fix that ends as blocked made two attempts, or couldn't go on. Its report says what was tried. What was
  merged before stays merged. Never revert it yourself.
- The report of the original run is in `.factory/runs/<n>/run-1/`, and later ones in `run-2/` and so on.

## Tickets already on the board

Look each named ticket up with the command under **Status** before the ticket read:

- **Merged**: what they say is wrong with it, or want changed, is a play-test fix (**Play-test fixes**). Queue it only
  if they ask for the whole ticket to be done again.
- **Waiting, running or merging**: it is already queued. Say where it is, and don't queue it again. A direction
  is saved as usual, and applies from the ticket's next step.
- **Out of usage**: queuing it goes on from where it stopped. A direction is saved as usual, and
  gets a fix step if its implement step is over.
- **Blocked**, and `status` in `.factory/runs/<n>/state.json` is `done`: only its merge failed. Queuing it
  tries the merge again. A direction is saved as usual, and applied before that merge.
- **Blocked** otherwise: it can't be continued, only started over, and queuing is refused while its old
  worktree or branch is there. Say why it was blocked (`reason`), and that its worktree
  `.factory/worktrees/<n>` and branch `factory/<n>` have to be moved or removed first. Look at what they
  hold and ask before you do that. Don't queue it until they are out of the way.

## Status

Run `node "${CLAUDE_PLUGIN_ROOT}/runner/session.js" status`. It prints the board, and whether its scheduler
is really running (`scheduler_running`). Answer in a few lines: what is running and on which `step`,
what is waiting and why (`waits_for.why`, and any `waits_for.files` in the way), and what needs the user,
such as a ticket that is blocked or out of usage (`reason`). Leave out tickets of older, finished commands
unless asked. With no tickets, nothing has been queued here. If `scheduler_running` is false and tickets
are unfinished, the board can be out of date: say that the scheduler has stopped and that they can ask to
resume.

For one ticket, read the file its board entry names in `report`. Until it has one, answer from the board
entry. Never read logs, step output or the worktree for this: no `.log`, `.jsonl`, `.result.json` or
`.runner.txt` files. If the board and report don't answer it, say so.

## Arguments

- Ticket numbers, ranges such as `412-418`, and parents. Expand a named parent to its open immediate
  sub-issues. Naming one sub-issue selects that issue alone.
- `queue` selects every open issue with the configured `ready_label`.
- `resume` goes on with the unfinished work on the current branch. It can be used by itself.
- `auto`, `light`, `full` override the mode. All modes implement and review. Full tests every ticket,
  light skips the tester, and auto decides per ticket. The project's automated suite still runs when
  configured.
- `implementer=<engine>`, `reviewer=<engine>`, `tester=<engine>`, `fixer=<engine>`,
  `runner=<engine>`, and `all=<engine>` override role engines for this command. An override replaces
  both levels of that role. `fallback=<engine>` replaces the fallback map for this command.
- `watch` enables a live view for one ticket at a time. The default is off.
- `shutdown` requests shutdown after the combined report and other active work, or after the
  configured idle timeout if work gets stuck.

Options can occur in any order. With no ticket numbers, `queue` or `resume`, show effective settings
as in `/factory:config show`.

## Preflight

Load `${CLAUDE_PLUGIN_ROOT}/defaults.json`, then `~/.claude/factory/config.json`, then
`.factory/config.json`. Later files win. Merge objects one level deep and replace individual roles
whole. Apply the argument overrides. For a resume, check the effective roles and modes of the
unfinished commands, including their previous overrides unless the user replaced them. Read
`.factory/project.md`; if the project config or project file is missing, ask the user to run
`/factory:setup`.

1. Check `node --version`, `git rev-parse --show-toplevel`, `gh auth status`, and
   `git branch --show-current`. Require the main checkout and an attached work branch. Get the
   default branch from `gh repo view --json defaultBranchRef --jq .defaultBranchRef.name` and
   stop if the current branch is the default or the default cannot be verified.
2. For the configured roles and reachable fallbacks, run
   `bash "${CLAUDE_PLUGIN_ROOT}/runner/run-step.sh" --check --engine <name>` from the main checkout.
   Check both levels where configured and omit the tester in light mode. With `fallback=<engine>`,
   check that fallback in place of the saved map. Stop and show the `problem` for any failed check.
3. Run each command under **Preflight** in the project file and stop on failure.
4. Run `git status --short`. If dirty, show the entries and ask once whether to proceed. Workers
   use their own worktrees. A merge may wait for the user's files to be moved or committed.
5. Check `.factory/runs/state.json` for an older run with tickets other than `done`, `blocked`,
   or `skipped`. The reply hook reports the saved state once. Preserve the file. If `resume` has
   only that older state to resume, explain that this scheduler cannot resume it. For current
   work use the command under **Status**. If `scheduler_running` is true, that work is going on: queue
   the new selection beside it, without asking. Otherwise, with unfinished work on this branch and no
   explicit `resume`, ask once whether to resume it or queue the new selection. Say that queuing also
   goes on with the unfinished work.

## Select and order tickets

For each named number, use
`gh api repos/{owner}/{repo}/issues/<n>/sub_issues --paginate --jq '.[] | select(.state=="open") | .number'`.
If the issue has children and all are closed, it has no work to queue. Verify whether it has
children when the open result is empty before treating it as a leaf. Record expanded parent
numbers. For `queue`, read all matching issues with
`gh api repos/{owner}/{repo}/issues --method GET -f state=open -f labels=<ready_label> --paginate --jq '.[] | select(has("pull_request") | not) | .number'`.

Read each candidate with `gh issue view <n> --json number,title,body,labels,state`. Drop duplicates
and closed issues. Drop `factory:done` and `factory:needs-human` issues unless the user named them
directly. For `queue`, also drop issues already on the board whose command has no `report` yet,
including tickets merged while their command is finishing. Keep the others: a finished ticket with the
ready label can run again. Report omissions briefly on the queue receipt.
If nothing is eligible, stop. The ticket runner reads any parent spec for review context.

Read **Blocked by** sections and the native blocking links
(`gh api repos/{owner}/{repo}/issues/<n>/dependencies/blocked_by --paginate --jq '.[].number'`).
Order blockers first, then use lowest issue number as the tie-breaker. An issue with an open
blocker outside the selection and the board is skipped. Say why. Dependents of skipped issues
also stay out until their blockers are available. Leave cycle and unreadable dependency details
for the scheduler to surface on the board.

For each selected ticket, use the issue's description, acceptance criteria, its directions
(`.factory/runs/<n>/directions.md`, if there, and any still to save), **Where things live**,
and a quick look at the named or clearly implicated code to identify files it will probably edit.
Compare those files across the selection and with tickets already waiting, running or merging on
the same work branch. Use a running ticket's worktree diff from its recorded base if available.
Give an earlier ticket priority for every clear overlap. Submit a `--wait later:earlier:file1,file2`
for each pair that overlaps, with repository-relative file paths. Prefer existing queued work
unless its declared dependencies already put the new ticket first. Avoid introducing a cycle
through declared dependencies or existing waits. Only add waits to tickets that have yet to
start (or are waiting to retry a merge). A shared directory alone is insufficient.

## Hand off

If plan usage reporting is enabled, run `bash "${CLAUDE_PLUGIN_ROOT}/runner/plan-usage.sh" snapshot`.
When it succeeds, pass its `at` as `--usage-since <epoch-seconds>` and include the current usage
in the receipt. If it fails, mention once that the plan snapshot was unavailable.

Verify the current branch still matches the branch checked in preflight. From the main checkout run
`node "${CLAUDE_PLUGIN_ROOT}/runner/scheduler.js" queue` with:

- The ordered ticket numbers. Use `--explicit <n>` for an individually named ticket, or
  `--ready-only <n>` for a ticket selected only through the ready label. The latter also protects
  against an issue reaching the board after preflight.
- One `--parent <n>` for every expanded parent and one `--wait` per overlapping pair.
- `--mode <mode>` if requested and one `--engine <role>=<name>` for each role override. Expand
  `all=` into implementer, fixer, reviewer, tester and runner. Apply role options in input order.
  Pass `--fallback <name>` when requested.
- `--watch` if requested or the saved setting is true, otherwise `--no-watch`. Treat the old
  saved value `"auto"` as off.
- `--shutdown` only if requested. The scheduler owns the watchdog. Say it can be cancelled with
  `node "${CLAUDE_PLUGIN_ROOT}/runner/shutdown-guard.js" cancel`.

For `resume`, use `scheduler.js resume --current-branch` with any explicitly requested overrides
and a fresh usage snapshot if available. Keep the original options where the user gave no override.

Give the user one compact receipt with the tickets or expanded parents, engines, and any waits,
warnings or launch errors. If the scheduler says a request was kept after a launch error, say so.
Avoid polling. The reply hook appends one line per completed command once, even in a new session.
On request, read the combined report with `node "${CLAUDE_PLUGIN_ROOT}/runner/session.js" report [command-id]`.
