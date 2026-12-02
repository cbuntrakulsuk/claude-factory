# Factory project file

<!--
Every factory step reads this file, so keep it short and concrete: commands that work, not intentions.
/factory:setup drafts it; edit it freely. Sections the factory reads are the ## headings below.
-->

## About

<!-- One or two sentences: what this project is and who uses it. -->

## Where things live

<!-- One line per area of the code: what it holds -> folder. Folders only, no function lists;
     5 to 15 lines. The implementer searches these folders for existing code before writing new code.
     e.g. "Shared UI components -> src/components/", "Date and money helpers -> src/lib/format/" -->

## Preflight

<!-- Commands that must succeed before a run starts, one per line, each with what it proves.
     Leave "none" if there is nothing beyond git and gh. -->

none

## Checks

<!-- Commands the implementer runs while working: typecheck, lint, one test file, the full suite.
     Every command here must also be allowed in .factory/config.json under allow.implement. -->

## Testing

<!-- How the tester runs the automated tests, starts the program, and looks at what it does
     (CLI output, HTTP calls, a browser, screenshots). Known test failures to ignore.
     Anything that can hang or block (dialogs, prompts, watch modes) and how to avoid it.
     Every command here must also be allowed under allow.test. -->

## Review

Standards:
<!-- Extra documents that define how code should be written, beyond CLAUDE.md / CONTRIBUTING.md. -->

Leave out of the diff:
<!-- Generated or binary paths the reviewer should skip, as git pathspecs, e.g. *.lock, dist/** -->

## Who checks

<!-- The tags NEEDS HUMAN lines use to group the final checklist, e.g. "solo", "admin + customer",
     "phone". Leave "manual" if there's only one kind of person checking. -->

manual

## Docs

<!-- What the orchestrator updates after a run, for the tickets that finished, e.g.
     "Add an 'as built' line per ticket to docs/CHANGELOG.md". Leave "none" to skip. -->

Update **Where things live** in .factory/project.md from the `new shared:` lines in the implementers' NOTES.

## Orchestrator-owned files

<!-- Files the implementer must not edit (the orchestrator updates them, or they are hand-maintained). -->

none
