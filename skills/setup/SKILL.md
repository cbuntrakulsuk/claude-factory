---
name: setup
description: "Set up the factory in this repository: check the tools it needs, draft .factory/project.md and .factory/config.json from the codebase, create the GitHub labels, and check every engine. Run once per project, and again to update."
disable-model-invocation: true
---

Set this repository up for `/factory:run`. Work through the steps in order and keep the user informed in
short lines. Ask only where a step says to. Plugin files are under `${CLAUDE_PLUGIN_ROOT}`.

## 1. Check the tools

Run these and collect the results into one table (tool, status, how to fix):

| Check | Command | Needed for |
|---|---|---|
| git repository | `git rev-parse --show-toplevel` | everything |
| GitHub remote | `gh repo view --json nameWithOwner` | tickets and labels |
| GitHub CLI signed in | `gh auth status` | tickets and labels |
| Claude Code CLI | `claude --version` | every step |
| bash | (you are running it) | the runner; on Windows this is Git Bash, which Claude Code already needs |

A failed **git**, **GitHub** or **claude** check stops setup: show the table and how to fix each failure.

Optional: if no `tdd` skill is available in this session, say in one line that the implementer works
without it but uses it for test-first work when it's installed. Don't install anything.

## 2. Look at the project

If `.factory/project.md` or `.factory/config.json` already exists, read them: this is an update. Keep
what the user wrote and change only what's missing or clearly out of date; show the differences before
writing.

Otherwise, find out how the project builds and tests, from the files that exist:

- `package.json` scripts (`test`, `typecheck`, `lint`, `build`), and which package manager its lockfile implies
- `pyproject.toml` / `setup.cfg` / `pytest.ini` / `tox.ini`, `Cargo.toml`, `go.mod`, `*.csproj` / `*.sln`,
  `Gemfile`, `Makefile`, `justfile`
- Unity: `ProjectSettings/ProjectVersion.txt`. If it exists, start from
  `${CLAUDE_PLUGIN_ROOT}/examples/unity/` and adapt it.
- CI workflows under `.github/workflows/`: the commands CI runs are the ones known to work
- `CLAUDE.md`, `CONTRIBUTING.md`, `CODING_STANDARDS.md`, a glossary, ADRs: standards for the reviewer
- how a person would try the product: a CLI entry point, a dev server, an app

## 3. Draft the two files

Start from `${CLAUDE_PLUGIN_ROOT}/templates/project.md` and `${CLAUDE_PLUGIN_ROOT}/templates/config.json`.

- **project.md**: fill every section with concrete commands found in step 2. **Testing** must tell the
  tester how to run the automated tests and how to see the product working without a person, and must
  warn about anything that waits for input or runs forever (watch modes, dev servers: say how to run them
  in the background and stop them). Leave a section as "none" rather than inventing commands.
- **config.json**: under `allow.implement` and `allow.test`, one permission rule per command that
  project.md tells that role to run, written as `Bash(<command prefix>:*)`, e.g. `Bash(npm test:*)`,
  `Bash(npx tsc:*)`. The runner refuses every shell command not on its built-in read-only list or on
  these lists, so a missing rule means a check silently can't run. Don't add rules for `git push`, `rm`,
  or anything that deploys or publishes: the runner denies those regardless.
  Leave `roles` on the defaults unless the user said otherwise.

Show both drafts to the user and ask once: "Write these as they are, or what should change?" Apply their
changes, then write:

- `.factory/project.md`
- `.factory/config.json`
- `.factory/.gitignore` from `${CLAUDE_PLUGIN_ROOT}/templates/gitignore` (it ignores `runs/`)

## 4. Labels

The factory uses these labels; `ready_label` comes from the settings (default `ready-for-agent`):

| Label | Color | Description |
|---|---|---|
| `<ready_label>` | `0e8a16` | Ready for an agent to implement |
| `factory:implementing` | `1d76db` | Factory: being implemented |
| `factory:reviewing` | `5319e7` | Factory: being reviewed |
| `factory:testing` | `5319e7` | Factory: being tested |
| `factory:fixing` | `fbca04` | Factory: fixing review or test problems |
| `factory:needs-human` | `d93f0b` | Factory: done, needs a person to check |
| `factory:done` | `0e8a16` | Factory: done and checked by the tester |
| `factory:blocked` | `b60205` | Factory: stopped; see the comment |

List which already exist (`gh label list --limit 200 --json name --jq '.[].name'`). If any are missing,
ask once, naming the repository: "Create these n labels on <owner/repo>?" On yes, create each with
`gh label create "<name>" --color <color> --description "<description>"`.

## 5. Engines

For each engine in the effective settings (`roles` and `fallback`, from the plugin defaults, then
`~/.claude/factory/config.json`, then `.factory/config.json`), run
`bash "${CLAUDE_PLUGIN_ROOT}/runner/run-step.sh" --check --engine <name>` from the repository root, and show
one line per engine: name, usable or not, kind (plan / compatible), model, and the `problem` if any.

For an engine that isn't found or has no key, explain the fix in two lines: copy the matching file from
`${CLAUDE_PLUGIN_ROOT}/engines/examples/` to `~/.claude/factory/engines/`, and put the key in the
environment variable it names (or set `FACTORY_KEY_CMD` to a command that prints it). Never ask the user
to paste a key into the chat, and never write a key into any file yourself.

## 6. Finish

Summarize in a few lines: what was written, which labels exist, which engines are ready. Suggest
committing `.factory/project.md`, `.factory/config.json` and `.factory/.gitignore` (don't commit them
yourself), and show how to start: `/factory:run <ticket numbers>`.

Tickets work best when each has **acceptance criteria** (a checklist the reviewer checks against) and, if
it depends on others, a **Blocked by** section listing `#numbers`. Mention that in one line.
