---
name: config
description: "Show or change the factory's saved settings: which engine each role uses, the fallback map, and other run options. `/factory:config` alone shows them."
disable-model-invocation: true
---

Show or change the factory's settings. Plugin files are under `${CLAUDE_PLUGIN_ROOT}`.

Settings come from three files, later ones winning, with objects merged key by key:

1. `${CLAUDE_PLUGIN_ROOT}/defaults.json` (built in; never edit it)
2. `~/.claude/factory/config.json` (yours, all projects)
3. `.factory/config.json` (this project)

Changes go to `.factory/config.json`, or to `~/.claude/factory/config.json` when the arguments include
`--user` (or "for all projects"). Create the file if it doesn't exist, with only the keys being set.
Keep every other key, and the file's `_help`, as they are.

## Arguments

- `show`: print the effective settings, in a few lines, and where each value comes from
  (default / user / project). Then list the engines available (below).
- none: print the settings as `show` does, then open the menu (below).

## Menu

With no arguments, ask with the AskUserQuestion tool (a picker, not a typed reply). Two rounds:

1. One question, multi-select: "What do you want to change?" Options: **Engines** (implementer,
   reviewer, fixer, tester, runner), **Mode** (auto / light / full), **Watch windows**, **Other settings**
   (fix rounds, close done tickets, review and test order, usage report, worktree setup and copied files,
   parallel ticket limit). If the user picks nothing or cancels, stop.
2. One question per picked area, at most four in the call, plus a last question **Save for** with
   options **All my projects** (`~/.claude/factory/config.json`) and **This project only**
   (`.factory/config.json`). Put the more likely one first: this project when `.factory/config.json`
   already sets one of the chosen keys, else all projects.
   - Engines: one question per role the user is likely to change (implementer, reviewer, fixer; the
     tester only when the mode isn't `light`; the runner when they ask for it), each with the available engine names as options, up
     to four, current first and labelled "(current)". For the fixer add **None** (fix rounds use the
     implementer). If that would make more than four questions with Save for, ask the roles first
     and Save for in a third round.
   - Mode: auto, light, full, with a one-line description each, current labelled.
   - Watch windows: On / Off.
   - Other settings: one question for which setting, then its values in the next round.
   The picker always offers "Other" for a typed answer; treat it like the matching argument below.

Then save exactly as the arguments below would, check any new engine (see Engines), and reply with the
one-line summary. Change nothing the user didn't pick.
- `<role> <engine>` or `<role>=<engine>`, several at once: set `roles.implementer`, `roles.reviewer` or
  `roles.tester`, `roles.fixer` or `roles.runner`. Role names: `implementer`, `reviewer`, `tester`, `fixer`,
  `runner`; `all` sets every role. `runner` is the engine a background ticket runner asks for its short
  judgments (level, test or not, which suite failures are new); a cheap one will do. `fixer none` removes the fixer (fix rounds then always use the implementer).
- `<role>.simple <engine>` / `<role>.complex <engine>`: give a role one engine per ticket level, e.g.
  `implementer.simple opencode`. Setting one level on a role that has a single engine turns it into
  `{ "simple": ..., "complex": ... }` with the old engine on the other level. `<role> <engine>` sets it
  back to one engine for both. Not for `runner`, which is always one engine.
- `fallback <from> <to>`: set one fallback-map entry; `fallback <from> none` removes it.
- `<key> <value>` for the plain options: `max_fix_rounds` (number), `max_parallel_tickets` (number, 1 or more), `mode` (`auto`, `full` or `light`), `review_and_test` (`parallel` or
  `sequential`), `close_done` (`true` or `false`), `watch` (`true` or `false`, off by default), `usage_report` (`true` or `false`), `shutdown_idle_minutes` (number), `ready_label` (text), `max_budget_usd` (number or `none`), `test_command` (a command, or `none`),
  `rate_limit_retries`, `rate_limit_wait_seconds` (numbers).
- `worktree_setup <command>` sets the command run once in each new worktree before the implement step,
  such as `npm ci`; `worktree_setup none` clears it.
- `worktree_copy add <path>` and `worktree_copy remove <path>` change the list of git-ignored files or
  folders copied from the main folder into each new worktree (paths relative to the repository root;
  globs such as `assets/music/*.ogg` work); `worktree_copy none` clears the list.
- `max_turns.<role> <n>` and `timeout_minutes.<role> <n>`, with role `implement`, `fix`, `review`, `test`.
  `timeout_minutes.setup <minutes>` sets how long `worktree_setup` may run (default 15; a positive
  number of minutes).
- `allow.<role> add <rule>` / `allow.<role> remove <rule>`, role `implement`, `review` or `test`, e.g.
  `allow.test add "Bash(npm run e2e:*)"`.

## Engines

`on_blocked` is deprecated and ignored. A blocked ticket keeps its worktree and branch. A saved
`watch: "auto"` is treated as off.

An engine is a file `<name>.env` in `.factory/engines/`, `~/.claude/factory/engines/` or
`${CLAUDE_PLUGIN_ROOT}/engines/` (first found wins). List the names available in each. Before saving a
role or fallback change, check the engine with
`bash "${CLAUDE_PLUGIN_ROOT}/runner/run-step.sh" --check --engine <name>`. If it isn't usable, still save it
if the user insists, but show the `problem` and how to fix it (README, Engines).

Reject an unknown role, key or value, listing the valid ones. After a change, reply in one line with the
new effective roles and what changed, e.g.
`Saved to .factory/config.json · implementer sonnet, reviewer deepseek, tester sonnet · fallback deepseek → sonnet`.
