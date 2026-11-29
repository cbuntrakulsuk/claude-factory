# Changelog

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
