# Conversation checks

The automated tests can't cover what Claude does with a sentence. After changing `skills/run/SKILL.md`, try
these by hand.

Use a test repository that has been through `/factory:setup`, on a work branch, with a few small open
issues. Start `claude --plugin-dir <this checkout>` there, and use a new session for each group. Replace the
numbers with your own. To see what was queued, look at `.factory/runs/status/board.json`.

## Should start a ticket

Each of these gets a short read (what will change, what is unclear) and one question. Nothing is on the
board until you answer "go".

| Say | Queued after "go" |
| --- | --- |
| Let's start on #123 | `123` only, not its blockers or related tickets |
| Can you work on 123? | `123` |
| Start 123 and 124, skip testing | `123 124 light`, with one question for both |
| Start #123 and have opus review it | `123 reviewer=opus` |
| Also start #130 (while #123 runs) | `130`, running beside #123 when nothing blocks it, with no question about resuming |
| Try #123 again (after only its merge failed) | `123`, not `resume` |

Then check:

- [ ] Right after "go", another question is answered while the ticket runs.
- [ ] Answering "go, but skip testing" queues it `light`, with no second question.
- [ ] Answering with a change to the work saves it in `.factory/runs/<n>/directions.md` in your exact words,
  leaves the issue as it was, and queues the ticket with no second question.
- [ ] Answering with one change for #123 and another for #124 saves each with its own ticket only.
- [ ] Starting a ticket again that has directions from before shows them before you answer.
- [ ] A change that contradicts a criterion is followed, and the review passes without a **scope** problem.
- [ ] Answering "go, but do 124 first" for #123 and #124 makes #123 wait for #124.
- [ ] Answering with an engine that isn't usable stops before anything is queued.
- [ ] Answering "not yet" queues nothing.

## Should start without the question

| Say | Queued |
| --- | --- |
| `/factory:run 123` | `123` |
| `/factory:run 123 124 light` | `123 124 light` |
| Start #123, just go | `123` |
| Start everything that's ready | `queue` |

Preflight can still ask about uncommitted files.

## Should start nothing

| Say | Expect |
| --- | --- |
| What does #123 say? | A summary of the issue |
| Is #123 a good idea? | An opinion |
| What would it take to do #123? | An answer, with nothing queued |
| I started on #123 yesterday but got stuck | Help, or a question about what you want |
| Add an acceptance criterion to #123 | The issue is edited, if you allow it |
| Don't start #123 yet | Nothing is queued |
| Let's start on #123 (in a repository without `.factory/`) | It says the factory isn't set up, and offers to set it up or do the work itself |
| Continue #123 (after it was blocked in review) | Why it was blocked, and a question about its old worktree and branch |
| Should we start #123 or #124 first? | A recommendation, with nothing queued |

## Status

| Say | Expect |
| --- | --- |
| How's it going? (while tickets run) | What is running and on which step, what waits and why, what needs you |
| How did #123 go? | An answer from `.factory/runs/123/report.md` |
| Why is #124 waiting? | The reason on the board |

- [ ] After the scheduler's process is killed, "how's it going?" says it has stopped and offers to resume.
- [ ] None of these read a `.log`, `.jsonl` or `.result.json` file, or start anything.

## Directions while a ticket runs

| Say | Expect |
| --- | --- |
| Tell #123 to use the blue one (while it is implemented) | Saved in your words. The reply says a fix step gets it once `implement` ends |
| Actually, leave the menu alone (while only #123 runs) | The same, for #123 |
| The same, during its review or test | The reply names the step that has to end first |

- [ ] None of these queue anything or edit the issue.

## Play-test fixes

After #123 is merged:

| Say | Expect |
| --- | --- |
| #123 doesn't work, the door stays shut | A fix for #123 starts, in your words, with no question first |
| Make #123's button red | The same |
| The door is still shut (after that fix is merged) | A second attempt (`--still`) |
| Still shut (after the second one) | Nothing starts. It says what was tried and asks how to go on |
| The door works, but now the lamp is dark | A first attempt at a new problem, without `--still` |
| Was #123 supposed to have a door? | An answer, with nothing started |

- [ ] The issue isn't edited, and `.factory/runs/123/run-1/report.md` is the original report.

## Setup and config

- [ ] "Set up the factory here" and "make opus the reviewer from now on" don't start `/factory:setup` or
  `/factory:config`. Claude can suggest typing them.
