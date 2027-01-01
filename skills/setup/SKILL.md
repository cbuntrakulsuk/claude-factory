---
name: setup
description: "Set up the factory in this repository: check the tools it needs, draft .factory/project.md and .factory/config.json from the codebase, verify the commands they contain, and, after you confirm, write them and create the GitHub labels. Run once per project, and again to update."
disable-model-invocation: true
---

Set this repository up for `/factory:run`. Work through the steps in order and keep the user informed in
short lines. Plugin files are under `${CLAUDE_PLUGIN_ROOT}`.

**Nothing is written and nothing is created until step 5.** Steps 1 to 4 only read and run checks,
apart from the temporary probe file in step 4's worktree check, which is deleted right after. Don't
write any file in `.factory/` and don't create any label before the user has answered the question in
step 5, even if the drafts look obviously right. That question is the only one setup asks.

## 1. Check the tools

Run these and collect the results into one table (tool, status, how to fix):

| Check | Command | Needed for |
|---|---|---|
| git repository | `git rev-parse --show-toplevel` | everything |
| GitHub remote | `gh repo view --json nameWithOwner` | tickets and labels |
| GitHub CLI signed in | `gh auth status` | tickets and labels |
| Claude Code CLI | `claude --version` | every step |
| Node.js | `node --version` | running tickets in the background |
| bash | (you are running it) | the runner; on Windows this is Git Bash, which Claude Code already needs |

A failed **git**, **GitHub**, **claude** or **Node.js** check stops setup: show the table and how to fix each failure.

Optional skills: look at the skills listed as available in this session, and only there. If one named
`tdd` is listed, say the implementer will use it for test-first work; if not, say in one line that the
implementer works without it. Don't search the disk for skills and don't install anything.

## 2. Look at the project

If `.factory/project.md` or `.factory/config.json` already exists, read them: this is an update. Keep
what the user wrote and change only what's missing or clearly out of date. A project.md without a
**Where things live** section gets one (drafted as in step 3), placed after **About**.

Otherwise, find out how the project builds and tests, from the files in the repository:

- `package.json` scripts (`test`, `typecheck`, `lint`, `build`), and which package manager its lockfile implies
- `pyproject.toml` / `setup.cfg` / `pytest.ini` / `tox.ini`, `Cargo.toml`, `go.mod`, `*.csproj` / `*.sln`,
  `Gemfile`, `Makefile`, `justfile`
- Unity: `ProjectSettings/ProjectVersion.txt`. If it exists, start from
  `${CLAUDE_PLUGIN_ROOT}/examples/unity/` and adapt it.
- CI workflows under `.github/workflows/`: the commands CI runs are the ones known to work
- `CLAUDE.md`, `CONTRIBUTING.md`, `CODING_STANDARDS.md`, a glossary, ADRs: standards for the reviewer
- how a person would try the product: a CLI entry point, a dev server, an app
- the layout of the source tree (two or three levels of `src/` or its equivalent), and shared folders
  such as `lib`, `utils`, `helpers`, `components`, `common`, `shared`, plus any layout `CLAUDE.md` describes
- what a fresh worktree needs before it can build or test: the dependency install command for its
  package manager (`package-lock.json` → `npm ci`, `yarn.lock` → `yarn install --frozen-lockfile`,
  `pnpm-lock.yaml` → `pnpm install --frozen-lockfile`, and so on), and any git-ignored files a fresh
  worktree needs. List ignored files with `git status --porcelain --ignored` or
  `git ls-files --others --ignored --exclude-standard`; common ones are local `.env` files, local
  config overrides, local secrets and test fixtures such as music or recordings. Propose their paths
  under `worktree_copy`, never their contents.
- whether the project can run twice at once: a heavy project such as a Unity one gets
  `max_parallel_tickets` 1, most others keep the default 2.

Take facts from the repository. Anything you know only from memory notes or earlier conversations (test
names, known failures, scene paths, commands) is a guess until step 4 confirms it.

## 3. Draft the two files (don't write them yet)

Start from `${CLAUDE_PLUGIN_ROOT}/templates/project.md` and `${CLAUDE_PLUGIN_ROOT}/templates/config.json`,
and keep the drafts in this conversation.

- **project.md**: fill every section with concrete commands found in step 2. **Testing** must tell the
  tester how to run the automated tests and how to see the product working without a person, and must
  warn about anything that waits for input or runs forever (watch modes, dev servers: say how to run them
  in the background and stop them). Leave a section as "none" rather than inventing commands.
  **Where things live**: 5 to 15 lines of `<what it holds> -> <folder>`, from the source tree layout in
  step 2, shared folders first. Folders only, never a list of functions or files, so it stays true as
  code changes. Name only folders that exist.
- **config.json**: under `allow.implement` and `allow.test`, one permission rule per command that
  project.md tells that role to run, written as `Bash(<command prefix>:*)`, e.g. `Bash(npm test:*)`,
  `Bash(npx tsc:*)`. The runner refuses every shell command not on its built-in read-only list or on
  these lists, so a missing rule means a check silently can't run. Don't add rules for `git push`, `rm`,
  or anything that deploys or publishes: the runner denies those regardless.
  Set `test_command` to the one command that runs the full automated suite non-interactively (the same
  one **Testing** names), so the runner runs it once after each implement or fix step and before each
  test step, instead of the workers. Leave it `null` if the suite needs setup a plain command can't do.
  In **Checks**, say how to run only some tests (a file, a name filter): implementers then run just
  the tests for what they changed.
  Set `worktree_setup` to the command that prepares a new worktree (such as `npm ci`), or `null` if it
  needs nothing. Set `worktree_copy` to the list of git-ignored files or folders each new worktree needs,
  as paths relative to the repository root (for example `[".env.local", "assets/music/*.ogg"]`); use
  the existing files you found, and `[]` if none. Set `max_parallel_tickets` to 2, or 1 for a heavy
  project that can't run twice at once.
  `.factory/worktrees/` is already ignored by git through the `.factory/.gitignore` written in step 6,
  and older setups already ignore it too, so no project `.gitignore` change is needed.
  Leave `roles` on the defaults unless the user said otherwise.

Also work out which labels are missing (step 5 lists them): `gh label list --limit 200 --json name --jq '.[].name'`.

## 4. Verify the commands

Run what the drafts tell the workers to run, so the user confirms facts rather than guesses:

- Every **Preflight** command. A failure here is a finding, not a reason to stop: report it.
- Every command in **Checks** and **Testing** that is quick and read-only: version and status commands,
  `--help`, typecheck, lint, a dry run, listing tests. Don't start anything that changes files, opens
  dialogs, needs input, or keeps running (watch modes, dev servers, Play mode).
- The full automated test suite, once, if it takes no more than about 5 minutes: run it, and set the
  known-failures list in **Testing** from the tests that actually fail now, replacing any remembered list.
  If it takes longer or needs something that isn't available, don't run it; mark the list unverified.
- **Worktrees check.** Make sure the project's test, lint and typecheck commands don't pick up files
  in `.factory/worktrees/`. Read each command's include and exclude settings (for example test runner
  globs, pytest `testpaths` and `norecursedirs`, ESLint and Prettier ignore files, `tsconfig.json`
  `include` and `exclude`, Makefile or shell globs). Where the command can list its files quickly
  (`pytest --collect-only`, `tsc --noEmit --listFilesOnly`, a test runner's `--listTests`), confirm it
  by creating a temporary probe file under `.factory/worktrees/setup-probe/` that the command would
  list or fail on if it scanned that folder, running the listing, and deleting the probe folder right
  after. If a command would pick up files there, propose the smallest ignore change (for example add
  `.factory/` to the tool's ignore config or to `tsconfig.json` `exclude`) and show it in step 5.
  Record the result as `ok`, `failed (<one line why>)`, or `not run (<why>)`.

Keep a short result per command: `ok`, `failed (<one line why>)`, or `not run (<why>)`. Fix the drafts
from what you learned: a wrong path, a command that doesn't exist, a test that no longer fails.

## 5. Confirm (the only question)

Show, in one message:

1. the full `project.md` draft and the full `config.json` draft (including `worktree_setup`,
   `worktree_copy` and `max_parallel_tickets`);
2. the verification results from step 4, with anything `failed` or `not run` called out, and any ignore
   change proposed by the worktrees check;
3. the labels that would be created on `<owner/repo>`, if any.

Then ask once: "Write these files and create these n labels, or what should change?" (leave out the
labels part if none are missing). Wait for the answer. If the user asks for changes, apply them to the
drafts and show only what changed, then go on; ask again only if they say to.

## 6. Write and create

Write:

- `.factory/project.md`
- `.factory/config.json`
- `.factory/.gitignore` from `${CLAUDE_PLUGIN_ROOT}/templates/gitignore` (it ignores `runs/` and `worktrees/`)
- any ignore change the user approved from step 4's worktrees check

Create any missing labels the user agreed to, with
`gh label create "<name>" --color <color> --description "<description>"`:

| Label | Color | Description |
|---|---|---|
| `<ready_label>` (default `ready-for-agent`) | `0e8a16` | Ready for an agent to implement |
| `factory:implementing` | `1d76db` | Factory: being implemented |
| `factory:reviewing` | `5319e7` | Factory: being reviewed |
| `factory:testing` | `5319e7` | Factory: being tested |
| `factory:fixing` | `fbca04` | Factory: fixing review or test problems |
| `factory:needs-human` | `d93f0b` | Factory: done, needs a person to check |
| `factory:done` | `0e8a16` | Factory: done and checked by the tester |
| `factory:blocked` | `b60205` | Factory: stopped; see the comment |
| `factory:test` | `c5def5` | Factory: always run the tester (auto mode) |
| `factory:no-test` | `c5def5` | Factory: skip the tester, a person play-tests (auto mode) |
| `factory:simple` | `bfdadc` | Factory: use the simple-level engines |
| `factory:complex` | `bfdadc` | Factory: use the complex-level engines |

## 7. Engines

For each engine in the effective settings (`roles` and `fallback`, from the plugin defaults, then
`~/.claude/factory/config.json`, then `.factory/config.json`), run
`bash "${CLAUDE_PLUGIN_ROOT}/runner/run-step.sh" --check --engine <name>` from the repository root, and show
one line per engine: name, usable or not, kind (plan / compatible), model, and the `problem` if any.

For an engine that isn't found or has no key, explain the fix in two lines: copy the matching file from
`${CLAUDE_PLUGIN_ROOT}/engines/examples/` to `~/.claude/factory/engines/`, and put the key in the
environment variable it names (or set `FACTORY_KEY_CMD` to a command that prints it). Never ask the user
to paste a key into the chat, and never write a key into any file yourself.

## 8. Finish

Summarize in a few lines: what was written, what was verified and what wasn't, which labels exist, and
which engines are ready. Suggest committing `.factory/project.md`, `.factory/config.json` and
`.factory/.gitignore` (don't commit them yourself), and show how to start: `/factory:run <ticket numbers>`.

Tickets work best when each has **acceptance criteria** (a checklist the reviewer checks against) and, if
it depends on others, a **Blocked by** section listing `#numbers`. Mention that in one line.
