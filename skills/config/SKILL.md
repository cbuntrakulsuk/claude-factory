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

- none, or `show`: print the effective settings, in a few lines, and where each value comes from
  (default / user / project). Then list the engines available (below).
- `<role> <engine>` or `<role>=<engine>`, several at once: set `roles.implementer`, `roles.reviewer` or
  `roles.tester`. Role names: `implementer`, `reviewer`, `tester`; `all` sets the three.
- `<role>.simple <engine>` / `<role>.complex <engine>`: give a role one engine per ticket level, e.g.
  `implementer.simple opencode`. Setting one level on a role that has a single engine turns it into
  `{ "simple": ..., "complex": ... }` with the old engine on the other level. `<role> <engine>` sets it
  back to one engine for both.
- `fallback <from> <to>`: set one fallback-map entry; `fallback <from> none` removes it.
- `<key> <value>` for the plain options: `max_fix_rounds` (number), `mode` (`auto`, `full` or `light`), `review_and_test` (`parallel` or
  `sequential`), `on_blocked` (`revert` or `keep`), `close_done` (`true` or `false`), `watch` (`true` or `false`), `usage_report` (`true` or `false`), `ready_label` (text), `max_budget_usd` (number or `none`), `test_command` (a command, or `none`),
  `rate_limit_retries`, `rate_limit_wait_seconds` (numbers).
- `max_turns.<role> <n>` and `timeout_minutes.<role> <n>`, with role `implement`, `fix`, `review`, `test`.
- `allow.<role> add <rule>` / `allow.<role> remove <rule>`, role `implement`, `review` or `test`, e.g.
  `allow.test add "Bash(npm run e2e:*)"`.

## Engines

An engine is a file `<name>.env` in `.factory/engines/`, `~/.claude/factory/engines/` or
`${CLAUDE_PLUGIN_ROOT}/engines/` (first found wins). List the names available in each. Before saving a
role or fallback change, check the engine with
`bash "${CLAUDE_PLUGIN_ROOT}/runner/run-step.sh" --check --engine <name>`. If it isn't usable, still save it
if the user insists, but show the `problem` and how to fix it (README, Engines).

Reject an unknown role, key or value, listing the valid ones. After a change, reply in one line with the
new effective roles and what changed, e.g.
`Saved to .factory/config.json · implementer sonnet, reviewer deepseek, tester sonnet · fallback deepseek → sonnet`.
