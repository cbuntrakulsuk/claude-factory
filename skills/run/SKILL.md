---
name: run
description: "Preflight and queue GitHub tickets for the background factory. The scheduler runs the workers, merges passing tickets, and writes one combined report."
disable-model-invocation: true
---

Queue the work from the project's main checkout. Let the scheduler run the tickets. Read its JSON
receipt and end the turn after acknowledging the request.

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
   work use `.factory/runs/status/board.json`. With unfinished work on this branch and no explicit
   `resume`, ask once whether to resume it or queue the new selection.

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

For each selected ticket, use the issue's description, acceptance criteria, **Where things live**,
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
