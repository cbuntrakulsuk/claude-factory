# Changelog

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
