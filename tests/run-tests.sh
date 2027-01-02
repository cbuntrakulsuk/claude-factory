#!/usr/bin/env bash
# Tests for runner/run-step.sh. tests/fake-claude.sh stands in for the claude CLI, so nothing here
# calls a model or spends anything. Run from anywhere: bash tests/run-tests.sh

set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
runner="$here/../runner/run-step.sh"
tmp="$here/.tmp"
rm -rf "$tmp"
mkdir -p "$tmp/repo" "$tmp/out" "$tmp/user/engines"
repo="$tmp/repo"
git -C "$repo" init -q

export FACTORY_CLAUDE_BIN="$here/fake-claude.sh" FACTORY_USER_DIR="$tmp/user" FAKE_OUT="$tmp/out"
chmod +x "$FACTORY_CLAUDE_BIN" 2>/dev/null
printf 'Do the thing for #12.\n' > "$tmp/task.md"

# These have their own scratch folders, so they run beside the tests here. Their output is at the end.
# The scheduler's, the steer and the play-fix tests start many at once, so they wait for the worktree tests, which check how fast things end.
{ bash "$here/worktree-tests.sh" > "$tmp/worktree-tests.txt" 2>&1; echo "$?" > "$tmp/worktree-rc.txt"
  { bash "$here/play-fix-tests.sh" > "$tmp/play-fix-tests.txt" 2>&1; echo "$?" > "$tmp/play-fix-rc.txt"; } &
  bash "$here/steer-tests.sh" > "$tmp/steer-tests.txt" 2>&1; echo "$?" > "$tmp/steer-rc.txt"
  wait
  bash "$here/scheduler-tests.sh" > "$tmp/scheduler-tests.txt" 2>&1; } &
scheduler_pid=$!
bash "$here/ticket-runner-tests.sh" > "$tmp/ticket-runner-tests.txt" 2>&1 &
ticket_pid=$!
bash "$here/judgment-tests.sh" > "$tmp/judgment-tests.txt" 2>&1 &
judgment_pid=$!
bash "$here/recovery-tests.sh" > "$tmp/recovery-tests.txt" 2>&1 &
recovery_pid=$!
bash "$here/merge-tests.sh" > "$tmp/merge-tests.txt" 2>&1 &
merge_pid=$!
bash "$here/worktree-prep-tests.sh" > "$tmp/worktree-prep-tests.txt" 2>&1 &
prep_pid=$!
bash "$here/directions-tests.sh" > "$tmp/directions-tests.txt" 2>&1 &
directions_pid=$!

pass=0 fail=0
expect() { # expect <description> <command...>
  local name=$1; shift
  if "$@"; then pass=$((pass + 1)); printf '  ok    %s\n' "$name"
  else fail=$((fail + 1)); printf '  FAIL  %s\n        output: %s\n        stderr: %s\n' "$name" "${out-}" "$(head -c 300 "$tmp/stderr.txt" 2>/dev/null)"; fi
}
has()    { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
hasnt()  { ! has "$1" "$2"; }
is()     { [ "$1" = "$2" ]; }
file_has()   { [ -f "$1" ] && grep -qF -- "$2" "$1"; }
file_hasnt() { ! file_has "$1" "$2"; }

run()  { out=$(cd "$repo" && FAKE_MODE=${mode:-success} bash "$runner" "$@" 2>"$tmp/stderr.txt"); rc=$?; }
step() { run --ticket 12 --task "$tmp/task.md" "$@"; }

echo "Successful step on a plan engine"
mode=success step --step implement --role implement --engine sonnet
expect "exits 0"                         is "$rc" 0
expect "reports ok"                      has "$out" '"ok":true,"status":"ok"'
expect "reads the top-level session id"  has "$out" '"session_id":"sess-ok"'
expect "reads cost, turns and duration"  has "$out" '"cost_usd":0.125,"duration_ms":1234'
expect "reads turns"                     has "$out" '"num_turns":7'
expect "points at the result file"       has "$out" '"result_file":".factory/runs/12/implement.result.json"'
expect "writes the result file"          file_has "$repo/.factory/runs/12/implement.result.json" 'VERDICT: PASS'
expect "writes the summary file"         file_has "$repo/.factory/runs/12/implement.summary.json" '"status":"ok"'
expect "passes the model"                file_has "$tmp/out/args.txt" 'sonnet'
expect "uses acceptEdits for implement"  file_has "$tmp/out/args.txt" 'acceptEdits'
expect "default turn limit 200"          file_has "$tmp/out/args.txt" '200'
expect "denies git push"                 file_has "$tmp/out/args.txt" 'Bash(git push:*)'
expect "denies git add -A"               file_has "$tmp/out/args.txt" 'Bash(git add -A:*)'
expect "denies bare git add ."           file_has "$tmp/out/args.txt" 'Bash(git add .),'
expect "a worker can't queue tickets"     file_has "$tmp/out/args.txt" 'Skill(factory:run),Skill(factory:run *)'
expect "sends the role prompt"           file_has "$tmp/out/stdin.txt" '# Factory implementer'
expect "sends the task"                  file_has "$tmp/out/stdin.txt" 'Do the thing for #12.'
expect "notes a missing project file"    file_has "$tmp/out/stdin.txt" 'no .factory/project.md'
expect "run output is git-ignored"       is "$(git -C "$repo" status --short --untracked-files=all)" ""

echo "Which skills Claude can start without a typed command"
typed_only() { # in the frontmatter only
  grep -qx 'disable-model-invocation: true' <<< "$(awk '{ sub(/\r$/, "") } /^---$/ { if (++n == 2) exit } n == 1' "$here/../skills/$1/SKILL.md")"
}
expect "run can start from conversation" eval '! typed_only run'
expect "setup has to be typed"           typed_only setup
expect "config has to be typed"          typed_only config

echo "Inherited Claude Code session variables are cleared"
out=$(cd "$repo" && CLAUDECODE=1 CLAUDE_CODE_ENTRYPOINT=sdk-ts ANTHROPIC_BASE_URL=https://inherited.invalid \
  USE_LOCAL_OAUTH=1 CLAUDE_CONFIG_DIR=/keep/me bash "$runner" --ticket 12 --step implement --role implement \
  --engine sonnet --task "$tmp/task.md" 2>"$tmp/stderr.txt"); rc=$?
expect "CLAUDECODE removed"              file_hasnt "$tmp/out/env.txt" 'CLAUDECODE='
expect "entrypoint removed"              file_hasnt "$tmp/out/env.txt" 'CLAUDE_CODE_ENTRYPOINT='
expect "inherited base URL removed"      file_hasnt "$tmp/out/env.txt" 'inherited.invalid'
expect "USE_LOCAL_OAUTH removed"         file_hasnt "$tmp/out/env.txt" 'USE_LOCAL_OAUTH='
expect "CLAUDE_CONFIG_DIR kept"          file_has "$tmp/out/env.txt" 'CLAUDE_CONFIG_DIR=/keep/me'

echo "Compatible engine from the user folder, with a CRLF file and quoted values"
printf '# test engine\r\nANTHROPIC_BASE_URL=https://example.invalid/anthropic\r\nANTHROPIC_MODEL="m1[1m]"\r\nexport CLAUDE_CODE_SUBAGENT_MODEL=m1\r\nFACTORY_KEY_ENV=FAKE_KEY\r\n' \
  > "$tmp/user/engines/fake.env"
out=$(cd "$repo" && FAKE_KEY=secret123 ANTHROPIC_AUTH_TOKEN=inherited-token bash "$runner" --ticket 12 --step review-1 \
  --role review --engine fake --task "$tmp/task.md" 2>"$tmp/stderr.txt"); rc=$?
expect "exits 0"                         is "$rc" 0
expect "sets the key as the auth token"  file_has "$tmp/out/env.txt" 'ANTHROPIC_AUTH_TOKEN=secret123'
expect "inherited token not used"        file_hasnt "$tmp/out/env.txt" 'inherited-token'
expect "sets the base URL"               file_has "$tmp/out/env.txt" 'ANTHROPIC_BASE_URL=https://example.invalid/anthropic'
expect "strips quotes, keeps brackets"   file_has "$tmp/out/env.txt" 'ANTHROPIC_MODEL=m1[1m]'
expect "accepts export lines"            file_has "$tmp/out/env.txt" 'CLAUDE_CODE_SUBAGENT_MODEL=m1'
expect "no --model for compatible"       file_hasnt "$tmp/out/args.txt" 'sonnet'
expect "review can't edit"               file_has "$tmp/out/args.txt" 'Edit,Write,NotebookEdit'
expect "review can't start agents"       file_has "$tmp/out/args.txt" ',Agent'
expect "review uses default mode"        file_has "$tmp/out/args.txt" 'default'
expect "review turn limit 60"            file_has "$tmp/out/args.txt" '60'
expect "sends the reviewer prompt"       file_has "$tmp/out/stdin.txt" '# Factory reviewer'

echo "Key problems stop the step before anything runs"
rm -f "$tmp/out/args.txt"
mode=success step --step review-2 --role review --engine fake
expect "missing key exits 2"             is "$rc" 2
expect "names the empty variable"        file_has "$tmp/stderr.txt" 'FAKE_KEY'
expect "claude was not started"          [ ! -f "$tmp/out/args.txt" ]
printf 'ANTHROPIC_BASE_URL=https://x.invalid\nANTHROPIC_AUTH_TOKEN=sk-literal\n' > "$tmp/user/engines/leak.env"
mode=success step --step review-2 --role review --engine leak
expect "literal key in file exits 2"     is "$rc" 2
expect "explains where keys go"          file_has "$tmp/stderr.txt" 'FACTORY_KEY_ENV'
printf 'PATH=/evil\n' > "$tmp/user/engines/path.env"
mode=success step --step review-2 --role review --engine path
expect "other variables refused"         is "$rc" 2
printf 'FACTORY_MODEL=x\nFACTORY_KEY_CMD=printf cmd-key\nFACTORY_KEY_TARGET=ANTHROPIC_API_KEY\n' > "$tmp/user/engines/cmd.env"
mode=success step --step test-1 --role test --engine cmd
expect "key command works"               file_has "$tmp/out/env.txt" 'ANTHROPIC_API_KEY=cmd-key'
expect "test can't edit"                 file_has "$tmp/out/args.txt" 'Edit,Write,NotebookEdit'
expect "sends the tester prompt"         file_has "$tmp/out/stdin.txt" '# Factory tester'
expect "test turn limit 80"              grep -qx '80' "$tmp/out/args.txt"
expect "no pretest section without it"   file_hasnt "$tmp/out/stdin.txt" 'The runner already ran the automated tests'

echo "Pretest runs the suite once per commit"
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m one
sha=$(git -C "$repo" rev-parse HEAD)
counter="$tmp/pretest-count"
: > "$counter"
pt="echo run >> '$counter'; echo '3 passed, 1 failed: FooTest'; exit 1"
mode=success step --step test-1 --role test --engine sonnet --pretest "$pt"
expect "step still runs"                 is "$rc" 0
expect "suite ran once"                  is "$(wc -l < "$counter" | tr -d ' ')" 1
expect "output saved for the tester"     file_has "$repo/.factory/runs/12/test-1.automated.txt" 'FooTest'
expect "exit code is the first line"     is "$(head -n 1 "$repo/.factory/runs/12/test-1.automated.txt")" 'exit code: 1'
expect "kept per commit"                 file_has "$repo/.factory/runs/suite/$sha.txt" 'FooTest'
expect "tester told it already ran"      file_has "$tmp/out/stdin.txt" 'The runner already ran the automated tests'
expect "tester gets the file path"       file_has "$tmp/out/stdin.txt" '.factory/runs/12/test-1.automated.txt'
expect "summary has the exit code"       has "$out" '"automated_exit_code":1'
mode=success step --step test-2 --role test --engine sonnet --pretest "$pt"
expect "same commit reuses the result"   is "$(wc -l < "$counter" | tr -d ' ')" 1
expect "reuse is mentioned"              file_has "$tmp/out/stdin.txt" 'reused from an earlier step'
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m two
mode=success step --step test-3 --role test --engine sonnet --pretest "$pt"
expect "new commit runs it again"        is "$(wc -l < "$counter" | tr -d ' ')" 2
mode=success step --step review-3 --role review --engine sonnet --pretest "$pt"
expect "pretest refused off test steps"  is "$rc" 2
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m three
mode=success step --step test-4 --role test --engine sonnet --pretest "sleep 30" --timeout 3s
expect "hung pretest is cut short"       file_has "$repo/.factory/runs/12/test-4.automated.txt" 'exit code: 124'
expect "timed-out pretest not kept"      file_hasnt "$repo/.factory/runs/suite/$(git -C "$repo" rev-parse HEAD).txt" 'exit code: 124'

echo "Suite runs once after an implement or fix step that committed"
: > "$counter"
st="echo run >> '$counter'; echo '4 passed, 0 failed'; exit 0"
mode=success step --step implement --role implement --engine sonnet --suite "$st"
expect "no commit, no suite run"         is "$(wc -l < "$counter" | tr -d ' ')" 0
expect "worker told not to run it"       file_has "$tmp/out/stdin.txt" 'Do not run the full automated suite yourself'
expect "worker gets the command"         file_has "$tmp/out/stdin.txt" "$st"
expect "summary has no suite result"     has "$out" '"automated_exit_code":null,"automated_file":null'
out=$(cd "$repo" && FAKE_MODE=success FAKE_COMMIT=1 bash "$runner" --ticket 12 --task "$tmp/task.md" --step implement \
  --role implement --engine sonnet --suite "$st" 2>"$tmp/stderr.txt"); rc=$?
head1=$(git -C "$repo" rev-parse HEAD)
expect "step exits 0"                    is "$rc" 0
expect "commit made, suite ran once"     is "$(wc -l < "$counter" | tr -d ' ')" 1
expect "summary has the exit code"       has "$out" '"automated_exit_code":0,"automated_file":".factory/runs/12/implement.automated.txt"'
expect "kept for the new commit"         file_has "$repo/.factory/runs/suite/$head1.txt" '4 passed'
expect "no baseline at the old commit"   has "$out" '"suite_baseline_file":null'
printf 'exit code: 1\n3 passed, 1 failed: OldTest\n' > "$repo/.factory/runs/suite/$head1.txt"
out=$(cd "$repo" && FAKE_MODE=success FAKE_COMMIT=1 bash "$runner" --ticket 12 --task "$tmp/task.md" --step fix-1 \
  --role fix --engine sonnet --resume sess-ok --suite "$st" 2>"$tmp/stderr.txt"); rc=$?
expect "fix runs it again"               is "$(wc -l < "$counter" | tr -d ' ')" 2
expect "resumed fix still told"          file_has "$tmp/out/stdin.txt" 'Do not run the full automated suite yourself'
expect "baseline is the start commit"    has "$out" "\"suite_baseline_file\":\".factory/runs/suite/$head1.txt\""
out=$(cd "$repo" && FAKE_MODE=maxturns FAKE_COMMIT=1 bash "$runner" --ticket 12 --task "$tmp/task.md" --step fix-2 \
  --role fix --engine sonnet --suite "$st" 2>"$tmp/stderr.txt"); rc=$?
expect "failed step skips the suite"     is "$(wc -l < "$counter" | tr -d ' ')" 2
mode=success step --step fix-2 --role fix --engine sonnet --suite "$st" --suite-from "$head1"
expect "run again with nothing to add: --suite-from counts the failed try's commit" is "$(wc -l < "$counter" | tr -d ' ')" 3
mode=success step --step fix-2 --role fix --engine sonnet --suite "$st" --suite-from HEAD
expect "...and nothing since it: no suite run" has "$out" '"automated_exit_code":null'
mode=success step --step fix-2 --role fix --engine sonnet --suite-from HEAD
expect "--suite-from needs --suite"      is "$rc" 2
mode=success step --step review-4 --role review --engine sonnet --suite "$st"
expect "suite refused off implement/fix" is "$rc" 2
git -C "$repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m four
out=$(cd "$repo" && FAKE_MODE=success FAKE_COMMIT=1 bash "$runner" --ticket 12 --task "$tmp/task.md" --step fix-3 \
  --role fix --engine sonnet --suite "sleep 30" --suite-timeout 3s 2>"$tmp/stderr.txt"); rc=$?
expect "hung suite is cut short"         file_has "$repo/.factory/runs/12/fix-3.automated.txt" 'exit code: 124'
expect "step itself still ok"            has "$out" '"ok":true,"status":"ok"'

echo "Project engines and project file win"
mkdir -p "$repo/.factory/engines"
printf 'FACTORY_MODEL=opus\n' > "$repo/.factory/engines/sonnet.env"
printf '## Testing\nRun the magic test command.\n' > "$repo/.factory/project.md"
mode=success step --step implement --role implement --engine sonnet --allow 'Bash(npm test:*)' --max-turns 33 --timeout 5m
expect "project engine overrides plugin" file_has "$tmp/out/args.txt" 'opus'
expect "extra allow rule passed"         file_has "$tmp/out/args.txt" 'Bash(npm test:*)'
expect "turn limit override"             file_has "$tmp/out/args.txt" '33'
expect "sends the project file"          file_has "$tmp/out/stdin.txt" 'Run the magic test command.'
rm -rf "$repo/.factory/engines"

echo "Resume skips the role prompt"
mode=success step --step fix-1 --role fix --engine sonnet --resume sess-ok
expect "passes --resume"                 file_has "$tmp/out/args.txt" 'sess-ok'
expect "no role prompt on resume"        file_hasnt "$tmp/out/stdin.txt" '# Factory implementer'
expect "task still sent"                 file_has "$tmp/out/stdin.txt" 'Do the thing for #12.'

echo "Failure kinds"
mode=credit step --step implement --role implement --engine sonnet
expect "402 exits 1"                     is "$rc" 1
expect "402 is out_of_usage"             has "$out" '"status":"out_of_usage"'
mode=ratelimit step --step implement --role implement --engine sonnet
expect "429 is rate_limited"             has "$out" '"status":"rate_limited"'
mode=balance-word step --step implement --role implement --engine sonnet
expect "'balance' text is a plain error" has "$out" '"status":"error"'
mode=maxturns step --step implement --role implement --engine sonnet
expect "turn limit is max_turns"         has "$out" '"status":"max_turns"'
mode=noresult step --step implement --role implement --engine sonnet
expect "crash is no_result"              has "$out" '"status":"no_result"'
expect "crash has no result file"        has "$out" '"result_file":null'
expect "crash keeps the exit code"       has "$out" '"exit_code":3'

echo "Timeout kills a hung step"
started=$SECONDS
mode=hang step --step test-1 --role test --engine sonnet --timeout 3s
expect "hung step is timed_out"          has "$out" '"status":"timed_out"'
expect "stopped within 30 s"             [ $((SECONDS - started)) -lt 30 ]
expect "timeout noted in stderr file"    file_has "$repo/.factory/runs/12/test-1.stderr.txt" 'timed out'
sleep 1
# ps, not pgrep: under Git Bash only `ps -W` lists native Windows processes such as ping.exe.
# shellcheck disable=SC2009
leftovers() { ps -ef 2>/dev/null | grep -E 'sleep 6(00|11)' | grep -v grep; ps -W 2>/dev/null | grep -iE '[\/]ping.exe' ; true; }
left=$(leftovers)
expect "child processes stopped too"     is "$left" ""
[ -n "$left" ] && printf '        left running: %s\n' "$left"

echo "A judgment: a fixed JSON shape, and no tools"
printf '{"type":"object","properties":{"level":{"type":"string"}}}\n' > "$tmp/shape.json"
step --step level-1 --role judge --engine sonnet --schema "$tmp/shape.json"
expect "exits 0"                         is "$rc" 0
args=$(cat "$tmp/out/args.txt")
expect "passes the shape"                has "$args" $'--json-schema\n{"type":"object","properties":{"level":{"type":"string"}}}'
expect "no built-in tools"               has "$args" $'--tools\n\n'
expect "no MCP servers"                  has "$args" '--strict-mcp-config'
expect "no skills"                       has "$args" '--disable-slash-commands'
expect "nothing is allowed"              hasnt "$args" '--allowedTools'
expect "sends the judge prompt"          file_has "$tmp/out/stdin.txt" '# Factory judge'
expect "...and the question"             file_has "$tmp/out/stdin.txt" 'Do the thing for #12.'
step --step level-1 --role judge --engine sonnet
expect "refused without a shape"         is "$rc" 2
step --step level-1 --role judge --engine sonnet --schema "$tmp/shape.json" --allow 'Bash(npm test:*)'
expect "refused with an allow rule"      is "$rc" 2
step --step review-1 --role review --engine sonnet --schema "$tmp/shape.json"
expect "a shape is only for a judgment"  is "$rc" 2

echo "Engine check"
run --check --engine sonnet
expect "plan engine usable"              has "$out" '"usable":true'
run --check --engine fake
expect "missing key not usable"          has "$out" '"usable":false'
expect "missing key exits 1"             is "$rc" 1
out=$(cd "$repo" && FAKE_KEY=k bash "$runner" --check --engine fake 2>"$tmp/stderr.txt")
expect "never prints the key"            hasnt "$out" '"k"'
expect "compatible engine with key ok"   has "$out" '"usable":true,"kind":"compatible"'
run --check --engine nope
expect "unknown engine exits 2"          is "$rc" 2

echo "Plan usage"
usage="$here/../runner/plan-usage.sh"
ulog="$repo/.factory/runs/usage.log"
rm -f "$ulog"
uplan() { out=$(cd "$repo" && FAKE_MODE=success bash "$usage" "$@" 2>"$tmp/stderr.txt"); rc=$?; }
FAKE_RATE="0.40:1000:0.20:9000 0.45:1000:0.21:9000" step --step implement --role implement --engine sonnet
expect "step records its usage samples"  is "$(wc -l < "$ulog" | tr -d ' ')" 2
step --step review-1 --role review --engine sonnet
expect "a step without samples adds none" is "$(wc -l < "$ulog" | tr -d ' ')" 2
FAKE_RATE="0.50:1000:0.22:9000" uplan snapshot
expect "snapshot ok"                     has "$out" '"ok":true'
expect "snapshot reads both windows"     has "$out" '"five_hour_pct":50,"five_hour_resets_at":1000,"seven_day_pct":22'
expect "snapshot asks haiku, one turn"   file_has "$tmp/out/args.txt" 'haiku'
FAKE_RATE="0.03:2000:0.23:9000" step --step test-1 --role test --engine sonnet
uplan report --since 0
expect "report ok"                       has "$out" '"ok":true'
expect "counts across a 5-hour reset"    has "$out" '"five_hour":{"start_pct":40,"end_pct":3,"used_pct":13,"resets":1'
expect "weekly usage"                    has "$out" '"seven_day":{"start_pct":20,"end_pct":23,"used_pct":3,"resets":0'
expect "report has a text line"          has "$out" '5-hour: 40% -> 3%, used 13 points (the window reset once'
uplan report --since 99999999999
expect "nothing since then exits 1"      is "$rc" 1
out=$(cd "$repo" && CLAUDECODE=1 FAKE_MODE=success bash "$usage" snapshot 2>"$tmp/stderr.txt"); rc=$?
expect "no usage reported exits 1"       is "$rc" 1
expect "says why"                        has "$out" '"ok":false'
expect "snapshot clears session vars"    file_hasnt "$tmp/out/env.txt" 'CLAUDECODE='
expect "snapshot can't take a notice"    file_has "$tmp/out/env.txt" 'FACTORY_WORKER=1'
uplan report
expect "report without --since exits 2"  is "$rc" 2

echo "Bad arguments"
run --ticket 12 --step implement --role implement --engine sonnet
expect "missing --task exits 2"          is "$rc" 2
step --step implement --role implement --engine sonnet --timeout soon
expect "bad --timeout exits 2"           is "$rc" 2
step --step 'x;y' --role implement --engine sonnet
expect "bad --step exits 2"              is "$rc" 2
step --step implement --role deploy --engine sonnet
expect "bad --role exits 2"              is "$rc" 2
run --ticket 12 --engine
expect "option without value exits 2"    is "$rc" 2

echo "Watcher story view"
sv="$tmp/story.jsonl"
long="This is a long rambling message that goes on and on about many things, well past what any single line in the view could hold, and then keeps going for a second line as well.
Second line that must not show."
{
  echo '{"type":"system","subtype":"init","model":"m1","session_id":"s"}'
  printf '{"type":"assistant","timestamp":"2026-12-04T10:00:00Z","message":{"content":[{"type":"text","text":"Reading the ticket and the call board."},{"type":"tool_use","id":"a","name":"Read","input":{"file_path":"x"}},{"type":"tool_use","id":"b","name":"Bash","input":{"command":"ls"}}]}}\n'
  echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"b","is_error":true,"content":"boom"}]}}'
  echo '{"type":"system","subtype":"permission_denied","tool_name":"Bash","message":"no"}'
  node -e 'console.log(JSON.stringify({type:"assistant",message:{content:[{type:"text",text:process.argv[1]},{type:"tool_use",id:"c",name:"Edit",input:{}}]}}))' "$long"
  printf '{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"I should plan the first Call during Prep. Then more detail follows here."}'
  for i in 1 2 3 4 5 6 7 8; do printf ',{"type":"tool_use","id":"g%s","name":"Grep","input":{}}' "$i"; done
  printf ']}}\n'
  printf '%s\n' '{"type":"result","subtype":"success","is_error":false,"duration_ms":120000,"num_turns":9,"result":"VERDICT: PASS\nPROBLEMS:\nnone"}'
} > "$sv"
story=$(COLUMNS=100 node "$here/../runner/watch-step.js" "$sv" --no-color 2>&1)
fullv=$(COLUMNS=100 node "$here/../runner/watch-step.js" "$sv" --no-color --full 2>&1)
longest=$(printf '%s\n' "$story" | awk '{ if (length($0) > m) m = length($0) } END { print m }')
expect "note shown with its time"        has "$story" 'Reading the ticket and the call board.'
expect "tools folded into counts"        has "$story" 'read 1 · ran 1 · 1 refused · 1 failed'
expect "long note kept to two lines"     hasnt "$story" 'Second line that must not show'
expect "no line wider than the view"     [ "$longest" -le 100 ]
expect "thought stands in after 8 tools" has "$story" 'I should plan the first Call during Prep.'
expect "only the thought's first sentence" hasnt "$story" 'more detail follows'
expect "short final answer"              has "$story" 'VERDICT: PASS'
expect "no tool lines in the story"      hasnt "$story" 'Grep'
expect "--full shows each tool call"     has "$fullv" 'Grep'
expect "no herdr status when captured"   hasnt "$story" ']7501;'
osc=$(FACTORY_HC_STATUS=1 node "$here/../runner/watch-step.js" "$sv" --no-color 2>&1)
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
expect "herdr status: idle at first"     has "$osc" ']7501;state=idle:app=factory:msg='
expect "herdr status: working on a note" has "$osc" "state=working:app=factory:msg=$(b64 "#$(basename "$(dirname "$sv")") $(basename "$sv" .jsonl): Reading the ticket and the call board.")"
expect "herdr status: done with verdict" has "$osc" "state=done:app=factory:msg=$(b64 "#$(basename "$(dirname "$sv")") $(basename "$sv" .jsonl): VERDICT: PASS")"

echo "herdr panes: one grid tab for the run, one pane per kind of step"
# Paths inside one variable aren't converted for Windows programs by Git Bash, so pass native ones.
native() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1"; else printf '%s' "$1"; fi; }
hs=$(native "$tmp/herdr-state.json")
rm -f "$hs" "$hs.calls"
mkdir -p "$repo/.factory/runs/13" "$repo/.factory/runs/14"
hp() { (cd "$repo" && FACTORY_HERDR_BIN=node FACTORY_HERDR_ARGS="$(native "$here/fake-herdr.js") $hs" \
  node "$here/../runner/herdr-pane.js" "$repo/.factory/runs/$1/$2.jsonl" 2>"$tmp/stderr.txt"); }
p_impl=$(hp 12 implement); rc=$?
expect "opens a pane"                    is "$rc" 0
expect "workspace named for the repo"    file_has "$hs.calls" 'workspace create'
expect "grid tab named steps"            file_has "$hs.calls" 'tab rename w1:t2 steps'
expect "watcher started in the pane"     file_has "$hs.calls" "pane run $p_impl node"
expect "watcher waits for this run"      file_has "$hs.calls" '--fresh'
p_rev=$(hp 12 review-1)
expect "review gets its own pane"        [ -n "$p_rev" ] && [ "$p_rev" != "$p_impl" ]
expect "split to the right"              file_has "$hs.calls" '--direction right'
expect "split without taking focus"      file_has "$hs.calls" '--no-focus'
p_fix=$(hp 12 fix-1)
expect "fix reuses the implement pane"   is "$p_fix" "$p_impl"
p_test=$(hp 12 test-1)
expect "test gets its own pane"          is "$(test -n "$p_test" && test "$p_test" != "$p_rev" && echo yes)" yes
expect "test splits down from review"    file_has "$hs.calls" "pane split --pane $p_rev --direction down"
expect "next ticket reuses the pane"     is "$(hp 13 implement)" "$p_impl"
expect "next ticket's review too"        is "$(hp 13 review-1)" "$p_rev"
expect "no tab per ticket"               file_hasnt "$hs.calls" 'tab create'
expect "one tab in all"                  is "$(node -e 'const s=require(process.argv[1]);console.log(s.tabs.map(t=>t.label).join(","))' "$hs")" 'steps'
out=$(cd "$repo" && FACTORY_HERDR_BIN=false FACTORY_HERDR_ARGS=x node "$here/../runner/herdr-pane.js" "$repo/.factory/runs/12/implement.jsonl" 2>&1); rc=$?
expect "herdr failure exits 1"           is "$rc" 1

echo "herdr app: the same grid, in a background space, each pane running watch-lane.js"
as=$(native "$tmp/herdr-app-state.json")
rm -rf "$as" "$as.calls" "$repo/.factory/runs/herdr-app.json" "$repo/.factory/runs/herdr-lanes"
lanes="$repo/.factory/runs/herdr-lanes"
# HC_TERMINAL_ID is the orchestrator's terminal: none here, so nothing is moved.
ap() { (cd "$repo" && HC_TERMINAL_ID="${orch-}" FACTORY_HERDR_APP_BIN=node FACTORY_HC_BIN=node FACTORY_HERDR_APP_ARGS="$(native "$here/fake-herdr-app.js") $as" \
  node "$here/../runner/herdr-pane.js" "$repo/.factory/runs/$1/$2.jsonl" 2>"$tmp/stderr.txt"); }
orch=""
a_impl=$(ap 12 implement); rc=$?
expect "opens a pane"                    is "$rc" 0
expect "space named for the repo"        file_has "$as.calls" 'do space.new --name factory · repo'
expect "space opened without focus"      file_has "$as.calls" '--focus false'
expect "grid tab named steps"            file_has "$as.calls" '--tab steps'
expect "pane runs watch-lane.js, no shell" file_has "$as.calls" 'watch-lane.js'
expect "nothing typed into the pane"     file_hasnt "$as.calls" 'send '
expect "step handed to the pane"         file_has "$lanes/implement.json" 'implement.jsonl'
expect "panes remembered"                file_has "$repo/.factory/runs/herdr-app.json" "\"pane\": \"$a_impl\""
a_rev=$(ap 12 review-1)
expect "review splits to the right"      file_has "$as.calls" "do pane.split --direction right --pane $a_impl"
expect "review's pane runs its lane"     file_has "$as.calls" "herdr-lanes"
a_test=$(ap 12 test-1)
expect "test splits down from review"    file_has "$as.calls" "do pane.split --direction down --pane $a_rev"
expect "test gets its own pane"          is "$(test -n "$a_test" && test "$a_test" != "$a_rev" && echo yes)" yes
expect "fix reuses the implement pane"   is "$(ap 12 fix-1)" "$a_impl"
expect "fix handed over as the next step" file_has "$lanes/implement.json" '"seq":2'
expect "...the fix's log"                file_has "$lanes/implement.json" 'fix-1.jsonl'
expect "next ticket reuses the pane"     is "$(ap 13 review-1)" "$a_rev"
expect "one space in all"                is "$(grep -c 'space.new' "$as.calls")" 1
node "$here/fake-herdr-app.js" "$as" "do" pane.close --pane "$a_test" >/dev/null
a_test2=$(ap 13 test-1)
expect "a closed pane is made again"     is "$(test -n "$a_test2" && test "$a_test2" != "$a_test" && echo yes)" yes
expect "the orchestrator isn't moved without one" file_hasnt "$as.calls" 'terminal.park'
# A memo from before the panes ran watch-lane.js: its shell panes are replaced.
node -e 'const f=process.argv[1],m=require(f);delete m.version;require("fs").writeFileSync(f,JSON.stringify(m))' "$(native "$repo/.factory/runs/herdr-app.json")"
a_impl2=$(ap 14 implement)
expect "an old shell pane is closed"     file_has "$as.calls" "do pane.close --pane $a_impl"
expect "...and a lane pane made for it"  is "$(test -n "$a_impl2" && test "$a_impl2" != "$a_impl" && echo yes)" yes

echo "herdr app: the orchestrator moves into the grid"
rm -rf "$as" "$as.calls" "$repo/.factory/runs/herdr-app.json" "$lanes"
mkdir -p "$repo/.factory/runs/15" "$repo/.factory/runs/16"
orch=$(node "$here/fake-herdr-app.js" "$as" "do" space.new --name main --folder x --argv '["claude"]' | node -pe 'JSON.parse(require("fs").readFileSync(0)).terminal')
o_impl=$(ap 15 implement); rc=$?
expect "opens a pane"                    is "$rc" 0
expect "a shell kept in its old place"   file_has "$as.calls" 'do pane.split --direction down --pane p'
expect "its pane taken away"             file_has "$as.calls" "do terminal.park --terminal $orch"
expect "labelled into the grid"          file_has "$as.calls" "label $orch herdr.space="
expect "put left of implement"           file_has "$as.calls" "do pane.swap --pane adopt:p:$orch --target $o_impl"
expect "the grid shown"                  file_has "$as.calls" 'do space.select'
expect "the main space stays open"       is "$(node -e 'console.log(require(process.argv[1]).spaces.some(s=>s.name==="main"))' "$as")" true
expect "orchestrator first in the grid"  is "$(node -e 'const s=require(process.argv[1]).spaces.find(s=>s.name.startsWith("factory"));console.log(s.tabs[0].terminals[0].terminal)' "$as")" "$orch"
o_impl_t=$(node -e 'const m=require(process.argv[1]);console.log(m.lanes.implement.terminal)' "$(native "$repo/.factory/runs/herdr-app.json")")
o_rev=$(ap 15 review-1)
expect "review under implement"          file_has "$as.calls" "do pane.split --direction down --pane $o_impl"
ap 15 test-1 >/dev/null
expect "test right of review"            file_has "$as.calls" "do pane.split --direction right --pane $o_rev"
expect "moved only once"                 is "$(grep -c 'terminal.park' "$as.calls")" 1
# A later run's orchestrator moves in and sends this one back to where it came from.
main=$(node -e 'const s=require(process.argv[1]).spaces.find(s=>s.name==="main");console.log(s.id+" "+s.tabs[0].id)' "$as")
orch1=$orch
orch=$(node "$here/fake-herdr-app.js" "$as" "do" space.new --name main2 --folder x --argv '["claude"]' | node -pe 'JSON.parse(require("fs").readFileSync(0)).terminal')
ap 16 implement >/dev/null
expect "the earlier one sent back"       file_has "$as.calls" "label $orch1 herdr.space=${main% *} herdr.tab=${main#* }"
expect "the new one in the grid"         is "$(node -e 'const s=require(process.argv[1]).spaces.find(s=>s.name.startsWith("factory"));console.log(s.tabs[0].terminals.map(t=>t.terminal).join(","))' "$as")" "$orch,$o_impl_t"
# The person takes it back to their space: it stays there.
main2=$(node -e 'const s=require(process.argv[1]).spaces.find(s=>s.name==="main2");console.log(s.id+" "+s.tabs[0].id)' "$as")
node "$here/fake-herdr-app.js" "$as" "do" terminal.park --terminal "$orch" >/dev/null
node "$here/fake-herdr-app.js" "$as" label "$orch" "herdr.space=${main2% *}" "herdr.tab=${main2#* }" >/dev/null
n=$(grep -c 'terminal.park' "$as.calls")
ap 16 review-1 >/dev/null
expect "not moved again once taken back" is "$(grep -c 'terminal.park' "$as.calls")" "$n"
orch=""

echo "watch-lane: runs each step handed to it"
lf="$tmp/lane.json" lv="$tmp/lane-a.jsonl"
cp "$sv" "$lv"
printf '{"seq":1,"log":"%s","at":%s}\n' "$(native "$lv")" "$(node -p 'Date.now()')" > "$lf"
touch "$lv"
FACTORY_LANE_POLL_MS=100 node "$here/../runner/watch-lane.js" "$(native "$lf")" > "$tmp/lane.out" 2>&1 &
lane_pid=$!
cp "$sv" "$tmp/lane-b.jsonl"
for _ in $(seq 1 150); do grep -q 'VERDICT' "$tmp/lane.out" && break; sleep 0.2; done
printf '{"seq":2,"log":"%s","at":%s}\n' "$(native "$tmp/lane-b.jsonl")" "$(node -p 'Date.now()')" > "$lf"
touch "$tmp/lane-b.jsonl"
for _ in $(seq 1 150); do grep -q 'lane-b' "$tmp/lane.out" && grep -q 2 <<< "$(grep -c VERDICT "$tmp/lane.out")" && break; sleep 0.2; done
kill "$lane_pid" 2>/dev/null; wait "$lane_pid" 2>/dev/null
lane_out=$(cat "$tmp/lane.out")
expect "first step shown"                has "$lane_out" "lane-a"
expect "second step shown below it"      has "$lane_out" "lane-b"
expect "both to their verdict"           is "$(grep -c 'VERDICT: PASS' "$tmp/lane.out")" 2
old=$(( $(node -p 'Date.now()') - 60000 ))
printf '{"seq":7,"log":"%s","at":%s}\n' "$(native "$lv")" "$old" > "$lf"
# macOS has no timeout(1): run it in the background and stop it.
FACTORY_LANE_POLL_MS=100 node "$here/../runner/watch-lane.js" "$(native "$lf")" > "$tmp/lane2.out" 2>&1 &
lane_pid=$!
sleep 2; kill "$lane_pid" 2>/dev/null; wait "$lane_pid" 2>/dev/null
out=$(cat "$tmp/lane2.out")
expect "a step left from an earlier run is skipped" hasnt "$out" "lane-a"
out=$(cd "$repo" && FACTORY_HERDR_APP_BIN=false FACTORY_HC_BIN=false FACTORY_HERDR_APP_ARGS=x node "$here/../runner/herdr-pane.js" "$repo/.factory/runs/12/implement.jsonl" 2>&1); rc=$?
expect "herdr app failure exits 1"       is "$rc" 1

echo "Shutdown guard: shuts down when told, when the run goes quiet, and not when cancelled"
guard="$here/../runner/shutdown-guard.js"
gruns="$tmp/guard-runs"
gstate() { node -e 'const s=require(process.argv[1]);console.log(s.status+"|"+(s.reason||""))' "$(native "$gruns/shutdown.json")"; }
gwait() { # gwait <seconds>: until the fake shutdown ran, or the time is up
  local i=0; while [ ! -f "$gruns/shut.txt" ] && [ "$i" -lt "$(($1 * 5))" ]; do sleep 0.2; i=$((i + 1)); done
  # The guard saves its state just after that.
  while has "$(gstate)" 'shutting_down' && [ "$i" -lt "$(($1 * 5))" ]; do sleep 0.2; i=$((i + 1)); done; }
g() { (cd "$repo" && FACTORY_SHUTDOWN_POLL=0.2 FACTORY_SHUTDOWN_CMD="echo shut > \"$(native "$gruns/shut.txt")\"" \
  node "$guard" "$@" --runs "$(native "$gruns")" 2>"$tmp/stderr.txt"); }
rm -rf "$gruns"
out=$(g arm --idle 1h --grace 0s); rc=$?
expect "arms"                            has "$out" '"ok":true,"status":"armed"'
expect "keeps its folder out of git"     file_has "$gruns/.gitignore" '*'
out=$(g now --reason "run finished"); gwait 10
expect "now shuts down"                  [ -f "$gruns/shut.txt" ]
expect "records why"                     is "$(gstate)" 'shut_down|run finished'
expect "logs it"                         file_has "$gruns/shutdown.log" 'run finished'
rm -f "$gruns/shut.txt"
out=$(g arm --idle 2s --grace 0s); gwait 15
expect "a quiet run shuts down"          [ -f "$gruns/shut.txt" ]
expect "says the run looks stuck"        has "$(gstate)" 'looks stuck'
rm -f "$gruns/shut.txt"
out=$(g arm --idle 3s --grace 0s)
for _ in 1 2 3 4 5 6; do sleep 1; touch "$gruns/state.json"; done
expect "activity keeps it armed"         [ ! -f "$gruns/shut.txt" ]
out=$(g cancel)
expect "cancel reports it"               has "$out" '"status":"cancelled","was":"armed"'
sleep 4
expect "cancelled: no shutdown"          [ ! -f "$gruns/shut.txt" ]
out=$(g arm --idle 1h --grace 3s); out=$(g now); sleep 1; out=$(g cancel); sleep 3
expect "cancel during the grace period"  [ ! -f "$gruns/shut.txt" ]
expect "state says cancelled"            has "$(gstate)" 'cancelled|'
if [ -r "/proc/$$/winpid" ]; then
  # The cancel comes while the guard is scheduling the shutdown, before it has saved that it did.
  cat > "$tmp/fake-shutdown.js" <<'S'
const fs = require('fs'), path = require('path');
fs.appendFileSync(path.join(process.env.FAKE_RUNS, 'exe.txt'), process.argv[2] + '\n');
if (process.argv[2] === '/s') fs.writeFileSync(path.join(process.env.FAKE_RUNS, 'shutdown.cancel'), 'cancel\n');
S
  w() { (cd "$repo" && unset FACTORY_SHUTDOWN_CMD && FAKE_RUNS="$(native "$gruns")" FACTORY_SHUTDOWN_POLL=0.2 \
    FACTORY_SHUTDOWN_EXE="$(native "$tmp/fake-shutdown.js")" node "$guard" "$@" --runs "$(native "$gruns")" 2>"$tmp/stderr.txt"); }
  out=$(w arm --idle 1h --grace 300s); out=$(w now)
  i=0; until has "$(gstate)" 'cancelled|' || [ "$i" -ge 300 ]; do sleep 0.2; i=$((i + 1)); done
  expect "a cancel while it is scheduled"  is "$(tr '\n' ' ' < "$gruns/exe.txt")" '/s /a '
  expect "...leaves it cancelled"          has "$(gstate)" 'cancelled|'
fi

wait "$scheduler_pid"; scheduler_rc=$?
rc=$(cat "$tmp/worktree-rc.txt")
printf '\n'
cat "$tmp/worktree-tests.txt"
printf '\n'
out=$(tail -n 1 "$tmp/worktree-tests.txt")
expect "the worktree tests all pass"     is "$rc" 0

wait "$ticket_pid"; rc=$?
printf '\n'
cat "$tmp/ticket-runner-tests.txt"
printf '\n'
out=$(tail -n 1 "$tmp/ticket-runner-tests.txt")
expect "the ticket runner tests all pass" is "$rc" 0

wait "$judgment_pid"; rc=$?
printf '\n'
cat "$tmp/judgment-tests.txt"
printf '\n'
out=$(tail -n 1 "$tmp/judgment-tests.txt")
expect "the judgment tests all pass"     is "$rc" 0

wait "$recovery_pid"; rc=$?
printf '\n'
cat "$tmp/recovery-tests.txt"
printf '\n'
out=$(tail -n 1 "$tmp/recovery-tests.txt")
expect "the recovery tests all pass"     is "$rc" 0

wait "$merge_pid"; rc=$?
printf '\n'
cat "$tmp/merge-tests.txt"
printf '\n'
out=$(tail -n 1 "$tmp/merge-tests.txt")
expect "the merge tests all pass"        is "$rc" 0

wait "$prep_pid"; rc=$?
printf '\n'
cat "$tmp/worktree-prep-tests.txt"
printf '\n'
out=$(tail -n 1 "$tmp/worktree-prep-tests.txt")
expect "the worktree prep tests all pass" is "$rc" 0

wait "$directions_pid"; rc=$?
printf '\n'
cat "$tmp/directions-tests.txt"
printf '\n'
out=$(tail -n 1 "$tmp/directions-tests.txt")
expect "the directions tests all pass"   is "$rc" 0

rc=$(cat "$tmp/steer-rc.txt")
printf '\n'
cat "$tmp/steer-tests.txt"
printf '\n'
out=$(grep 'tests passed' "$tmp/steer-tests.txt")
expect "the steer tests all pass"        is "$rc" 0

rc=$(cat "$tmp/play-fix-rc.txt")
printf '\n'
cat "$tmp/play-fix-tests.txt"
printf '\n'
out=$(grep 'tests passed' "$tmp/play-fix-tests.txt")
expect "the play-fix tests all pass"     is "$rc" 0

rc=$scheduler_rc
printf '\n'
cat "$tmp/scheduler-tests.txt"
printf '\n'
out=$(grep 'tests passed' "$tmp/scheduler-tests.txt")
expect "the scheduler tests all pass"    is "$rc" 0

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
