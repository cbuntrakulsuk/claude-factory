# Factory spec: conversational runs and hill climb

Dec 31, 2026 · @Chad

## Problem and goals

The factory runs tickets well, but one session does everything: it talks to the user and also walks each ticket through every step. All workers share one folder, so a second ticket has to wait for the first. It must be started with a command, takes no directions, and makes one attempt at work that needs many small tries, such as matching an engine sound to a recording.

When this is done, the user can:

- Talk to one agent, the coordinator, and never start another agent by hand.
- Say “let’s start on #123” and steer the ticket before or during the work.
- Plan the next feature with the coordinator while tickets are running, then start that work beside them.
- See one line when all the tickets from a command are finished, ask for the full report when they want it, and hear sooner only when something needs a decision.
- Say “hill climb the engine sound against this clip” and pick from the best two or three results.

Existing `/factory:run` commands keep working as they do today.

A **command** below is one request to start tickets, typed as `/factory:run` or said in conversation. Its tickets are queued, finished and reported together.

## What lives in which repo

The factory owns the process. Each project owns how its own sounds and visuals are rendered, and can add its own scoring.

| Repo | What changes there |
| --- | --- |
| `claude-factory` | `skills/run/SKILL.md` becomes the coordinator, a new `skills/climb/SKILL.md`, new `scheduler`, `ticket-runner`, `merge-ticket`, `decide` and climb round scripts in `runner/`, a new `roles/climber.md`, `roles/implementer.md`, `roles/reviewer.md`, `runner/run-step.sh`, `skills/config/SKILL.md`, `defaults.json`, `/factory:setup`, tests, README (which says Node is required) |
| The Herdr mod app-dashboard | The factory panel, which reads the factory’s files and calls its `decide` command |
| `ghost-of-akina` | `.factory/config.json` and `.factory/project.md` from `/factory:setup`, area guides, worktree setup, a screenshot command, and the render and score commands for engine sound |

Tickets for the two repos should be opened separately. The Akina scoring ticket is blocked by the factory’s hill climb tickets.

## How it fits together

The coordinator decides and talks. A ticket runner takes one ticket from start to finish and exits. Workers each do one step.

| Role | Runs on | Job |
| --- | --- | --- |
| Coordinator | Claude, in the user’s Herdr session | Talks and plans with the user, opens issues, decides order, queues tickets |
| Scheduler | A script | Starts queued tickets, merges passing ones, keeps the board current, carries out requests, and finishes each command: Docs step, labels, closing issues, combined report, shutdown |
| Ticket runner | A script, with judgment calls on the `runner` engine | Takes one ticket through implement, review, test and fix, then writes a report |
| Workers | The engine set for each role | Do one step: implement, review, test or fix |
| Climb runner | The engine chosen for the climb | Runs one hill climb, then writes a report |
| Factory panel | The user’s Herdr app, beside the coordinator | Shows live progress, pings the user and takes decisions |

A normal session:

1. The user asks the coordinator to start #123.
2. The coordinator queues it and is free again right away. The scheduler starts a runner.
3. The user and coordinator plan another feature with the grilling, spec and ticket skills while #123 runs.
4. The panel shows what each agent is doing. If something needs the user, it pings them, and they answer there without touching the planning chat.
5. The scheduler merges #123 when it passes, and the panel marks it done. As it was the command’s only ticket, the coordinator’s next reply ends with “#123 finished, 2 checks for you”.
6. The user says to start the new tickets. Unblocked ones run side by side, up to the limit.

## Part 1: ticket runners

### The runner

- `runner/ticket-runner` is its own detached process. On Windows, a detached process alone isn’t enough: a terminal window can keep its programs in a job object and end them all when it closes. So the runner is started outside that job, with the session’s environment and no window. If Windows doesn’t allow that, it still starts, and the start output, `state.json` and `report.md` warn that closing the session may end it. It keeps going while the coordinator is busy, after `/clear`, and if the coordinator’s window closes.
- It is a Node script, so Node is now required to run the factory. `run-step.sh` stays bash.
- A script runs the loop, not a model. The per-ticket rules in today’s `run` skill move into it: retries, the suite check, fix rounds, escalation, fallbacks and blocking.
- Three judgments go to a short call on the `roles.runner` engine: the ticket’s level, whether to test it, and which suite failures are new.
- `roles.runner` is `sonnet` in the plugin’s defaults, like every other role. A user who wants DeepSeek sets it in their own config.
- Those calls must return a fixed JSON shape. After two bad answers the runner uses the careful choice: complex, tested, and the failure is new.
- A runner never asks the user anything. When it can’t go on, it marks the ticket blocked and reports why.
- When an engine is out of usage, the runner switches to its fallback. Only when no fallback is left does it save and exit with the status `out_of_usage`, and the scheduler asks the user (see **Needs you**). The ticket isn’t blocked and can resume.
- A runner never merges, closes issues or touches another ticket.

### Worktrees

- Each ticket gets a git worktree at `.factory/worktrees/<ticket>` on a branch `factory/<ticket>`, made from the user’s current work branch. The folder is git-ignored.
- `worktree_setup` in the project’s config is a command run once in each new worktree, such as `npm ci`.
- `worktree_copy` lists git-ignored files a ticket needs, such as local secrets or test music.
- Each worktree gets its own `FACTORY_PORT`, so two dev servers don’t collide.
- Settings, `project.md` and engines in `.factory/` are always read from the main folder, committed or not. The one exception is the Docs step, which edits the tracked `project.md` in its own worktree and merges it.
- A merged ticket’s worktree is removed. A blocked ticket’s worktree is kept until the user decides.
- `max_parallel_tickets` sets the limit, default 2. A project that can’t run twice at once, such as a heavy Unity project, sets it to 1.

### Files and state

Run files are always read and written in the main folder at `.factory/runs/<ticket>/`, never in the worktree, so they survive its removal. Worker prompts and permissions point there. `run-step.sh` gets a `--runs-dir` option for this.

| File | Written by | Holds |
| --- | --- | --- |
| `state.json` | Runner | Current step, commits, fix rounds, sessions |
| `directions.md` | Coordinator | The user’s directions, read before every step |
| `runner.lock` | Runner | Process id and that process’s start time, so a ticket never gets two runners and a reused id doesn’t count as a live one |
| `report.md` | Runner | The result, under one screen long |

The scheduler keeps `.factory/runs/status/board.json`: every ticket, its command, what blocks it, and whether it is waiting, running, merging, merged, blocked, skipped or out of usage. Only the scheduler writes it. Files are replaced whole, so a reader never sees half of one.

To ask for something (queue, pause, stop, resume, or an answer from `decide`), the coordinator writes one small file per request to `.factory/runs/requests/`. The scheduler picks them up in order and removes each one once it is carried out. Writing a request starts the scheduler if it isn’t running.

### Reporting back

- The report gives the status, what now works, the commit, checks for a person, and any problems left.
- The scheduler reads each report, updates the board and takes the next step. It is a detached process, started like a runner, with its own lock, holding its process id and start time like `runner.lock`, and exits when nothing is queued or running.
- A finished ticket never wakes the coordinator, and there is no message per ticket.
- When all the tickets from a command are finished (merged, blocked or skipped), the scheduler writes one combined report for it, holding what today’s final message holds. The coordinator doesn’t print it. It adds one line, once, at the end of its next reply, such as “#123 finished, 2 checks for you”, and shows the full report when the user asks. If the session was closed, the next one adds the line.
- The coordinator also adds one line at the end of a reply when something needs the user. It is told on its own only when all work has stopped and can’t go on, such as when every engine is out of usage.
- When the user asks about a ticket, the coordinator reads its report, never the logs, so its context stays small.

### Finishing a command

When all of a command’s tickets are finished, the scheduler does this, in order:

1. **Docs.** If the project’s **Docs** section isn’t “none”, a small worker step does it for the merged tickets, in its own worktree, and it merges like a ticket. If it fails, the report says so and the rest goes on.
2. **Labels and issues.** It sets each ticket’s final label, comments on blocked ones, and closes issues when `close_done` is on. Until then an issue keeps its progress label, which the scheduler updates from the board. A runner never changes labels.
3. **Report.** It writes the combined report.
4. **Shutdown**, when the command asked for it and no other work is running.

A merged ticket keeps its ready label until step 2, so `queue` skips tickets already on the board.

### Merging

1. The scheduler merges one finished ticket at a time.
2. `merge-ticket` brings the current work branch into the ticket’s branch, inside its worktree, and runs the test suite there.
3. If it passes, the work branch moves forward to include the ticket.
4. The scheduler doesn’t judge failures. On a conflict or a failing suite it starts that ticket’s runner again in the ticket’s worktree, with the output. The runner decides whether any failure is new. If none is, the merge goes on. Otherwise it fixes the problem, followed by a fix review. After two failed tries the ticket is blocked.
   The review covers only the fix’s own commits, and for a conflict how it was resolved. It leaves out other tickets’ work that the merge brought in.
5. The work branch only ever receives work that has passed. A blocked ticket has nothing to revert, so `on_blocked` is ignored and marked deprecated.

Nothing is pushed. The user pushes the work branch and opens any pull request.

### Order

- A ticket starts only when everything that blocks it has been merged, not just finished.
- When it queues tickets, the coordinator compares the files each is likely to change. If both clearly change the same part of a file, the second waits.

### Acceptance criteria

- [ ] Two unblocked tickets run at the same time without seeing each other’s changes.
- [ ] A ticket blocked by #123 starts only after #123 is merged.
- [ ] A runner finishes its ticket after the coordinator’s session is closed.
- [ ] Starting a ticket that already has a live runner is refused.
- [ ] Two tickets that conflict end with both merged and the suite passing, or with the second one blocked and the work branch unchanged.
- [ ] With `max_parallel_tickets` set to 1, tickets run one after another.
- [ ] A command with three tickets gives one combined report, after the last one finishes.
- [ ] A lock whose process id now belongs to another program doesn’t count as live, for a runner or the scheduler.
- [ ] Two requests written at the same moment are both carried out.

## Part 2: the coordinator

### Starting from conversation

- Remove `disable-model-invocation: true` from the `run` skill. Leave it on `setup` and `config`.
- Reword the skill’s description so it triggers when the user asks to start, work on or continue an issue. Talking about an issue, or asking what it says, must not start one.
- Plain words map to the existing options: “start 123 and 124, skip testing” means `123 124 light`.
- If the user asks for a small change with no ticket, the coordinator opens a short issue with acceptance criteria, then starts it. For anything bigger, it suggests planning first.

### The ticket read

When a ticket starts from conversation, the coordinator replies before starting it with:

1. What the ticket will change, in one or two sentences.
2. Anything unclear, or any part that looks like a hill climb candidate.
3. One question: anything to steer, or go?

It skips the question when the user typed `/factory:run`, asked for `queue`, or already said to just go.

### Directions

- Each direction is saved in the ticket’s `directions.md`, in the user’s own words.
- The runner adds them to every implement, fix, review and test task under **Directions from the user**.
- A direction wins over the ticket where the two disagree. The reviewer must not report followed directions as **scope** problems, and reports an ignored one as a **spec** problem.

### Directions during a run

- A new direction applies from the ticket’s next step, and the coordinator says which step that is.
- If the implement step has already finished, the direction becomes a fix step. It doesn’t count toward `max_fix_rounds`.
- If the ticket is already merged, it starts again as a play-test fix: a new runner in a new worktree made from the current work branch. Its review covers only the fix’s own commits.

### Planning while tickets run

- Queuing tickets never ties up the coordinator. The user types `/grill-with-docs`, `/to-spec` or `/to-tickets`, and the coordinator works through them while runners work. Those skills can’t be started by a model, and their settings stay as they are.
- Pings and decisions go to the panel, not the planning chat. When a command finishes, the chat gets one line at the end of a reply, never the full report.
- With no panel open, the coordinator adds one line at the end of a reply only when something needs the user.
- Documents that planning writes are committed to the work branch before their tickets start. A new worktree can’t see uncommitted files.

### Pause, stop and clear

- **“Pause”** lets each runner finish its current step, save and exit. **“Stop #123”** ends that runner’s step right away, with the worker and everything it started, and keeps its worktree.
- **`/clear` and closing the window** don’t stop the scheduler or the runners. A new coordinator session reads `board.json` and says where things stand.
- **Resume** starts the scheduler again if it isn’t running. It starts a runner only for tickets with no live one, and an interrupted step runs again in the same worktree.
- The coordinator suggests `/compact` after a long planning session. Everything it needs to carry on is on disk.

### Status

Asked how things are going, the coordinator answers from the board: what’s running and on which step, what’s waiting and why, and what needs the user. Workers run in the background and open no panes or windows. The `watch` setting is off by default (it was `auto`) and stays as an option for looking into a problem.

### Acceptance criteria

- [ ] “Let’s start on #123” starts #123 only, and the coordinator can answer the next message right away.
- [ ] “What does #123 say?” doesn’t start anything.
- [ ] With #123 running, “also start #130” starts it beside #123 when nothing blocks it.
- [ ] A ticket that passes during a grilling session is merged, and the next one starts, without a message in the chat. When the whole command is finished, the next reply ends with one line about it.
- [ ] “Stop #123” leaves no process of that ticket running, on Windows too.
- [ ] A direction given before the start appears in the implement and review tasks.
- [ ] A direction given during the implement step is applied in a fix step, and `fix_rounds` doesn’t go up.
- [ ] After `/clear`, “where are we?” gives the right status and starts no second runner.
- [ ] `/factory:run 412-418` still works without asking the new question.

* [ ] With default settings, running a ticket opens no worker panes or windows.

## Part 3: the factory panel

The panel sits beside the coordinator in the user’s Herdr app. It reads files the factory writes, so it costs no model usage, and the factory works the same without it.

### What the dashboard already does

The panel extends the existing mod at `~/.config/herdr-app/mods/app-dashboard`. `main.js` draws it, and `collect.mjs` reads the data every 3 seconds.

| Needed | Already there | To add |
| --- | --- | --- |
| Needs you | “Waiting on you”, with questions, finished agents, pull requests and labelled issues | Factory items with choices and a note box |
| Agents at work | Cards with status, latest note, steps, time and actions | Cards for background workers |
| Screenshots | A gallery and a full-size viewer | Pictures from workers |
| Feed | “Latest updates” | Review problems, test failures and step changes |
| Pings | Nothing in the mod. Herdr offers `notify` and `playSound` | A ping for each new item, also while the panel is hidden |

Two facts shape the work:

- **Background workers are invisible to it today.** It lists only agents running in a terminal of the current space, then reads their Claude Code transcripts. Factory workers have no terminal, so the panel must read the factory’s own files.
- **It stops reading while hidden.** Pings must keep working then.

### How it finds factory work

- `collect.mjs` gets a `factory` mode that takes the project folder and returns the board, open items and running tickets.
- Its `reduce` function already turns a transcript into notes, steps and pictures. Workers’ step logs hold similar lines, so reuse it on them. Step logs may have no times on their lines, so the feed’s own times are used.
- The mod watches the small `.factory/runs/status/` folder with Herdr’s `watchFolder`, even while hidden. It doesn’t watch all of `.factory/runs/`, because the logs change constantly.
- Clicking a worker’s card opens its feed, since there is no terminal to go to.
- A question from the agent the user is typing to isn’t listed under “Waiting on you”. Otherwise every grilling question would show up there.

### Needs you

This section is on top and pings the user when an item arrives. Each item shows enough to decide without opening anything else.

| Item | What it shows | What the user can do |
| --- | --- | --- |
| Hill climb pick | The best two or three results: sounds to play, images side by side, animations playing | Pick one, ask for more rounds, keep the original |
| Check for a person | What to do and what should happen | Pass, or fail with a note |
| Blocked ticket | What failed and what was tried | Try again with a note, skip it, open it with the coordinator |
| Out of usage, with no fallback left | Which engine, and when it resets | Wait, or switch to another engine |

- An item leaves the list when it’s answered, here or through the coordinator.
- A failed check starts a play-test fix with the user’s note.
- An unanswered item holds up only its own ticket and the tickets waiting on it.

Herdr’s `playSound` plays MP3 files only. The climb saves its best results as MP3 beside the WAV when `ffmpeg` is installed. Without it, the panel plays the WAV through a system command.

### Agents at work

One card for each running ticket or climb shows its step, engine, time so far, latest note and latest screenshot. Opening a card shows its feed, newest first:

- Progress notes, which workers already write as they go.
- Screenshots and rendered sounds.
- Each problem the reviewer or tester found, in one line, and when it was fixed.
- Step changes, such as “review failed, fixing 2 problems”.

Each card has a box for sending a direction to that ticket. It goes through the same `directions.md` as one given in conversation.

### Waiting, done and usage

Below the cards are the waiting tickets with what blocks them, the finished tickets, and how much of each plan is used.

### What the factory writes

| File in `.factory/runs/` | Holds |
| --- | --- |
| `status/board.json` | Every ticket’s state and current step, the usage figures and a format version number |
| `status/needs-you.json` | Open items, each with an id, its choices and any files to show |
| `<ticket>/events.jsonl` | Review problems, test failures, step changes and notes, each with a time and an optional file |
| `<ticket>/media/` | Screenshots and sounds |

- The runner writes the feed. It takes the notes from the worker’s output and the problems from the review and test results, so workers don’t do extra work for it.
- The dashboard finds pictures today when an agent opens one. A worker on a model that can’t read images never opens any, so the factory can’t rely on that.
- For tickets with something to see, the implementer runs the project’s screenshot command after a visible change and saves the image to `media/`. Projects without that command have no screenshots.

### How the panel answers

- Every answer goes through one command, `decide <item id> <choice> [--note "..."]`. The coordinator uses the same command, so there is one path.
- It refuses an item that is already answered or a choice that isn’t offered.
- It writes the answer to the requests folder, like any other request, and starts the scheduler if it isn’t running, so an answer is never left unread. Only one answer file can exist for an item, so the first one wins.

### Acceptance criteria

- [ ] A finished ticket shows up in the panel and adds nothing to the coordinator’s chat, except one line at the end of a reply once its whole command is finished.
- [ ] Picking a sound in the panel applies it to the ticket, with no message to the coordinator.
- [ ] Failing a check with a note starts a fix that includes the note.
- [ ] A reviewer’s problem appears in the ticket’s feed when the review ends.
- [ ] A screenshot taken during a UI ticket appears on its card while the ticket is running.
- [ ] Answering the same item in the panel and the chat applies only the first answer.
- [ ] With the panel closed, every item can still be answered through the coordinator.

* [ ] A worker with no terminal has a card in its project’s space.
* [ ] A new item pings while the panel is hidden or another tab is shown.
* [ ] Agents in ordinary terminals still show as they do today, and `collect.test.mjs` still passes.

## Part 4: hill climb

A climb tunes one part of a ticket, on any project. It is another kind of runner: a detached process with its own worktree, made from the ticket’s starting commit, so the ticket’s workers can’t change what it renders. It never commits. A missing renderer is built first, as its own step.

### What a project provides

Each thing that can be climbed is a named entry under `climbs` in `.factory/config.json`:

| Setting | Meaning |
| --- | --- |
| `start` | Command that writes the current values to a JSON candidate file |
| `render` | Command that turns a candidate file into a WAV, a PNG or a strip of animation frames |
| `judge` | `script`, `vision` or `user` (see **Who judges**) |
| `score` | For `script`: a command that compares the output with the reference and prints one number, higher is better. Leave it out for WAV files to use the built-in sound scorer |
| `engine` | Optional: the engine for this climb |
| `limits` | Optional: any of the limits under **Limits** |

### When there is no renderer

- The coordinator offers to build one, such as a test page that takes screenshots or a script that saves a WAV.
- The build is a normal implement step on the ticket. It adds the commands and the `climbs` entry, and gets reviewed. The climb starts after it.
- The renderer stays in the project, so the next climb of that kind starts right away.
- If a renderer can’t be built, the coordinator says why and offers to run the ticket normally.
- When the thing itself doesn’t exist yet, such as a new animation, a worker makes a rough first version before the climb. A climb improves something; it doesn’t invent it.

### Who judges

The coordinator picks the first judge that fits, unless the user names one:

1. **`script`**, when the result can be measured, such as sound, lap times or a number a test prints.
2. **`vision`**, when the result is visual and there is a reference or a clear description. With no reference, the description becomes a short checklist the user sees before the climb.
3. **`user`**, when neither would be reliable, such as whether a motion feels right. The climber makes three or four versions, the user picks one, and it varies that one. Other work continues while it waits.

The factory includes a sound scorer that compares any two WAV files on loudness and frequency content. A project can replace it with its own `score` command.

### Choosing the model

- The user can name the engine in conversation: “hill climb the sound on DeepSeek” or “use Sonnet for this one”. It applies to that climb only.
- Otherwise the order is the climb’s own `engine`, then `roles.climber`, then the implementer’s engine.
- The vision judge has its own setting, `roles.climb_judge`, so a cheap model can make the changes while another model compares the images.
- If the climb’s engine runs out of usage, the climb stops and keeps its best result. It never switches to a fallback engine on its own, so a long climb can’t move onto the Claude plan.

### Limits

A climb stops at whichever limit it reaches first. The user can change any of them in conversation, such as “let it run for three hours” or “stop at 50 rounds”.

| Limit | Default | Stops when |
| --- | --- | --- |
| `max_rounds` | 10 | This many rounds are done |
| `max_minutes` | 60 | This much time has passed |
| `stop_after_flat` | 4 | This many rounds in a row brought no improvement |
| `max_usage_percent` | 80 | Any of the engine’s plan meters reaches this level |
| `target` | none | The score reaches this value |

- `max_usage_percent` leaves room for the ticket workers, which share the same plan. OpenCode Go reports its 5-hour, weekly and monthly use as percentages through its [usage endpoint](https://opencode.ai/docs/go/). The Claude plan is read with the existing `plan-usage.sh`.
- An engine with no usage meter skips that limit, and the coordinator says so at the start.
- With `judge: user`, waiting for a pick doesn’t count toward `max_minutes`.
- Halfway to the flat limit, the climber tries one larger change, in case it is stuck near a poor result.

### What the user hears first

Before a climb starts, the coordinator gives one or two lines naming the renderer, judge, engine and limits. For example: “Climbing the engine sound on DeepSeek, scored by script, for up to 3 hours or 80% of your Go usage.” The user can change any of it there.

### The loop

1. The coordinator saves the reference and the request, then starts a `climb-1` step in the background on the chosen engine.
2. The ticket’s implementer is told which part is being climbed. It builds everything else and leaves the current values in place.
3. The climber renders and scores the starting values, so there is a baseline.
4. Each round, the climber changes one thing or one small group of related things, with a one-line reason.
5. The round script renders the candidate and gets the judge’s answer, and keeps it only if it beats the best so far. The script makes that decision, not the climber.
6. After every 10 rounds, a fresh session takes over. It reads the best candidate and a short log of what was tried, so a long climb doesn’t fill up one session’s context.
7. The climb stops at the first limit it reaches.

Everything is kept in `.factory/runs/<ticket>/climb-1/`: each candidate, its output, its score and the reason for it.

### Scoring images and animation

- With `judge: vision`, the model sees the reference or checklist, the current best and the new candidate, and picks the closer of the two. Comparing two images is steadier than asking for a score out of ten.
- The candidate order is swapped at random, so the judge can’t favor a position.
- The judge’s engine must accept images. Preflight sends it a small test image, and offers another engine if it fails.
- Every render uses the same camera, lighting and size.
- Animation is rendered as 8 to 12 frames at fixed times, joined into one strip. Strips show poses and spacing but can miss how smooth a motion feels, so the final results are also saved in a form the user can play.

### Picking the winner

- The panel shows the best two or three results with their scores and what changed. The coordinator can show them too, with file paths.
- The user picks one, asks for more rounds with new directions, or keeps the original.
- A pick is applied by a normal fix step, then reviewed and tested like any other change.
- An unanswered pick never holds up the run. The ticket is labelled `factory:needs-human`, the choice goes in the final list, and other tickets continue.

### Runner changes

- Add a `climb` role to `run-step.sh` with its own turn limit and timeout, applied to each 10-round session.
- The role can write only in its climb folder and can’t run `git add` or `git commit`.
- Add `climber` and `climb_judge` to `roles`, and `climb_limits` for the saved defaults.
- Add a usage check for OpenCode Go beside the Claude one in `plan-usage.sh`, read between rounds.
- Only one climb runs at a time, and it doesn’t count toward `max_parallel_tickets`. Later ones wait.
- The climb runs in the background and shows up in the panel.

### First climb: Akina engine sound

`npm run car-sounds` already renders each car’s synthesized engine to WAV and measures loudness, brightness and noisiness. Akina needs three additions:

- Let the renderer take sound values from a candidate file, not only from `CARS`.
- Write the current values out as the starting candidate.
- Score a render against a reference WAV by comparing loudness and frequency content at matching engine speeds.

The reference must be a clean recording at a known engine speed, or the score will reward matching wind and road noise.

### Acceptance criteria

- [ ] “Start #123 but hill climb the engine sound against this clip” starts a climb and the implement step together when a renderer exists.
- [ ] With no renderer, the factory offers to build one, and the climb starts after that step passes review.
- [ ] During a climb, `git status` shows no changes from it.
- [ ] A candidate the judge ranks lower never replaces the best one.
- [ ] Naming an engine uses it for that climb only, and the saved settings don’t change.
- [ ] The climb stops at each limit under **Limits**.
- [ ] A climb that runs out of usage keeps its best result and doesn’t switch engines.
- [ ] A 30-round climb runs as three sessions, and each one starts from the best result so far.
- [ ] A climb that fails or times out doesn’t block its ticket, and its best result so far can still be picked.
- [ ] A picked result is applied, reviewed and tested before the ticket is done.

## Tests

- `tests/run-tests.sh` covers the ticket runner with the existing fake `claude`: the full loop, fix rounds, blocking, the lock, two runners at once, reports, and merges with and without a conflict. No model calls.
- It also covers the `climb` role’s permissions, the keep-the-best rule and the stop limits, with fake render and score commands.
- All of it runs on Windows, macOS and Linux in CI, as today. Detached processes and worktree removal behave differently on Windows, so test those there first. That includes stopping a ticket: the worker and everything it started must end.
- Conversation can’t be covered by those tests. Check it by hand with a short list of phrases that should and shouldn’t start a ticket.

* The panel’s file formats have sample files in the factory’s tests. The Herdr app can be built and tested against those samples without running a ticket.

## Out of scope

- Splitting one ticket between UI, sound and code workers.
- Pushing branches or opening pull requests.
- Reshaping `.glb` car models.
- Setup of the area guides, which needs no factory change.

## Suggested ticket order

1. Run one ticket with the detached runner in its own worktree, ending in a report.
2. Add the scheduler: merge the finished ticket and keep the board current.
3. Run two tickets at once, with blockers and shared-file ordering.
4. Start tickets from conversation, with the ticket read and directions.
5. Take directions during a ticket, and add pause, stop and recovery after `/clear`.
6. Add `needs-you.json` and the `decide` command, used from the coordinator.
7. Commit planning documents before their tickets, and open small issues from conversation.
8. Write each ticket’s feed, with notes, problems and screenshots.
9. Dashboard mod: read the factory’s files, show workers’ cards, feeds and items, and ping.
10. Dashboard mod: answer items, play sounds and send directions.
11. Add the climb runner and round script with the script judge, and the round, time, flat and target limits.
12. Add the built-in sound scorer.
13. Start climbs from conversation with a chosen engine and limits, then pick a winner and apply it.
14. Add the usage limit for OpenCode Go and the Claude plan.
15. Akina: render and score commands for engine sound.
16. Offer to build a missing renderer.
17. Add the vision judge for images and animation.
18. Add the user as judge.

Tickets 1 to 7 give the full coordinator workflow, 8 to 10 add the panel, and 11 to 18 add hill climbs. Tickets 9 and 10 change the dashboard mod and need tickets 6 and 8 first.

## Open decisions

- **Should directions also be posted as a comment on the issue?** Suggested: no, keep them in the run files, so the issue stays clean.
- **Should passing tickets merge without asking?** Suggested: yes, into the work branch only. Checks for a person still appear in the panel, and a failed one becomes a play-test fix. The other choice is an approve button for each merge.
- **Where should the dashboard mod be kept?** Suggested: its own private repository before tickets 9 and 10, so changes can be undone. Build those two in an ordinary Claude Code session in the mod’s folder.
