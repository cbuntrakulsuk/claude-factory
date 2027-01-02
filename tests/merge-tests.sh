#!/usr/bin/env bash
# Tests for what merging a ticket asks of run-step.sh (--role suite) and of ticket-runner.js (start
# --branch, check-merge). The scheduler itself is in scheduler-tests.sh. run-tests.sh runs this too; on its
# own: bash tests/merge-tests.sh. No model calls (see fake-claude.sh) and no GitHub (see fake-gh.js).

set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && { pwd -W 2>/dev/null || pwd -P; })
runner="$here/../runner/ticket-runner.js" stepper="$here/../runner/run-step.sh"
tmp="$here/.tmp-merge"
rm -rf "$tmp"
mkdir -p "$tmp/main folder/.factory" "$tmp/out" "$tmp/user" "$tmp/gh" "$tmp/answers"
main="$tmp/main folder" runs="$tmp/main folder/.factory/runs"

export FACTORY_CLAUDE_BIN="$here/fake-claude.sh" FACTORY_GH_BIN="$here/fake-gh.js" FACTORY_USER_DIR="$tmp/user"
export FAKE_OUT="$tmp/out" FAKE_GH="$tmp/gh" FAKE_ANSWERS="$tmp/answers" FAKE_MODE=answer
chmod +x "$FACTORY_CLAUDE_BIN" 2>/dev/null

pass=0 fail=0
expect() { # expect <description> <command...>
  local name=$1; shift
  if "$@"; then pass=$((pass + 1)); printf '  ok    %s\n' "$name"
  else fail=$((fail + 1)); printf '  FAIL  %s\n        output: %s\n        stderr: %s\n' "$name" "${out-}" "$(head -c 400 "$tmp/stderr.txt" 2>/dev/null)"; fi
}
has()    { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
is()     { out=$1; [ "$1" = "$2" ]; }
file_has()   { [ -f "$1" ] && grep -qF -- "$2" "$1"; }
git_main() { git -C "$main" "$@"; }
tree() { git -C "$main/.factory/worktrees/$1" "${@:2}"; }
state() { node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(eval(process.argv[2]))' "$runs/$1/state.json" "$2" 2>&1; }
run() { out=$(cd "$main" && node "$runner" "$@" 2>"$tmp/stderr.txt"); rc=$?; }
ended() { local i=0; while [ -e "$runs/$1/runner.lock" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done; [ ! -e "$runs/$1/runner.lock" ]; }
calls() { grep -c "^$1 $2\$" "$tmp/out/calls.txt"; }
# suite_step <ticket> <step> <command...>: the suite role, in that ticket's worktree
suite_step() {
  out=$(cd "$main/.factory/worktrees/$1" && bash "$stepper" --ticket "$1" --step "$2" --role suite --runs-dir "$runs" --suite "${@:3}" 2>"$tmp/stderr.txt"); rc=$?
}

git_main init -q
git_main symbolic-ref HEAD refs/heads/work
git_main config core.autocrlf false
git_main config user.name t; git_main config user.email t@t
printf 'the project file\n' > "$main/.factory/project.md"
# The suite fails on what is in fails.txt.
printf '{"roles":{"runner":"sonnet"},"mode":"light","test_command":"cat fails.txt; test ! -s fails.txt"}\n' > "$main/.factory/config.json"
printf 'OldTest\n' > "$main/fails.txt"
git_main add -A; git_main commit -qm one
base=$(git_main rev-parse HEAD)
for n in 31 32; do printf '{"number":%s,"title":"Ticket %s","body":"Do the thing.","labels":[]}\n' "$n" "$n" > "$tmp/gh/$n.json"; done
cat > "$tmp/answers/implementer.sh" <<'S'
echo "$ticket" > "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Work (#$ticket)"
answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
S
printf 'answer="VERDICT: PASS"\n' > "$tmp/answers/reviewer.sh"
judge() { printf 'structured="{\\"new_failures\\":[%s],\\"old_failures\\":[%s],\\"reason\\":\\"compared\\"}"\n' "$1" "$2" > "$tmp/answers/judge-failures.sh"; }

echo "A ticket can start from a branch that isn't checked out"
judge '' '\"OldTest\"'
git_main branch side; git_main checkout -q side; git_main commit -q --allow-empty -m side
run start 31 --branch work
expect "it starts"                       has "$out" '"ok":true'
ended 31; printf '{"roles":{"runner":"sonnet"},"mode":"light","test_command":null}\n' > "$main/.factory/config.json"
expect "...from that branch"             is "$(state 31 's.work_branch+" "+s.base+" "+s.status')" "work $base done"
run start 32 --branch nowhere
expect "a branch that isn't there is refused" has "$out" 'there is no branch nowhere'
git_main checkout -q -f work

echo "Running only the suite"
sha=$(tree 31 rev-parse HEAD)
suite_step 31 merge-1 "exit 7"
expect "a result kept for the commit is reused" has "$out" '"automated_exit_code":1,"automated_reused":true'
expect "...and failing is exit code 1"   is "$rc" 1
tree 31 commit -q --allow-empty -m two
suite_step 31 merge-2 "echo 'all fine'; pwd"
expect "a passing suite: exit code 0"    is "$rc" 0
suite_step 31 merge-2 "false"
expect "the summary names the commit"    has "$out" "\"ok\":true,\"ticket\":31,\"step\":\"merge-2\",\"role\":\"suite\",\"commit\":\"$(tree 31 rev-parse HEAD)\""
expect "...and is kept in a file"        file_has "$runs/31/merge-2.summary.json" '"role":"suite"'
expect "it runs in the worktree"         file_has "$runs/31/merge-2.automated.txt" 'worktrees/31'
tree 31 commit -q --allow-empty -m three
suite_step 31 merge-3 "sleep 60" --suite-timeout 2s
expect "a hung suite is ended"           has "$out" '"ok":false,"ticket":31,"step":"merge-3"'
expect "...as timed out"                 has "$out" '"automated_exit_code":124'
suite_step 31 merge-4 "true" --engine sonnet
expect "an engine is refused"            is "$rc" 2
expect "no worker ran"                   is "$(calls 31 implementer)" 1
tree 31 reset -q --hard "$sha"

echo "The runner judges the suite after a merge, and fixes a new failure"
asked=$(calls 31 judge-failures)
run merge-fix 31 failures merge-1 "$base"; ended 31
expect "the commit it judged already: nothing new" is "$(state 31 's.merge.status+" "+s.merge.commit+" "+s.merge.suite_old_failures')" "clean $sha OldTest"
expect "...without asking again"         is "$(calls 31 judge-failures)" "$asked"
echo more > "$main/more.txt"; git_main add more.txt; git_main commit -qm more
work=$(git_main rev-parse HEAD)
printf 'exit code: 1\nOldTest as it fails on the work branch\n' > "$runs/suite/$work.txt"
tree 31 merge -q --no-edit work
suite_step 31 merge-5 "cat fails.txt; exit 1"
judge '\"NewTest\"' '\"OldTest\"'
cat > "$tmp/answers/31-implementer.sh" <<'S'
echo "fixed $call" > fix-merge-fixed.txt; git add fix-merge-fixed.txt; git commit -qm "Fix the new failure (#$ticket)"
answer="SUMMARY: Fixed the new failure.
COMMIT: $(git rev-parse HEAD)"
S
run merge-fix 31 failures merge-5 "$work"
expect "it answers as start does"        has "$out" '"ok":true,"ticket":31'
ended 31
expect "a new failure becomes a fix step" is "$(state 31 's.merge.status+" "+s.merge.suite_failures+" "+s.merge.step')" "fixed NewTest merge-5"
expect "...that does not count as a fix round" is "$(state 31 's.merge_tries+" "+s.fix_rounds')" "1 0"
expect "...and the ticket stays done"    is "$(state 31 's.status')" "done"
expect "...its fix task names the failure" file_has "$runs/31/fix-merge-1.task.md" 'NewTest'
expect "...its review is a fix review"   file_has "$tmp/out/31-reviewer-2.stdin.txt" 'This is a fix review'
expect "...judged from the merge's output" file_has "$tmp/out/31-judge-failures.stdin.txt" 'OldTest'
expect "...against the work branch's"    file_has "$tmp/out/31-judge-failures.stdin.txt" 'as it fails on the work branch'
judge '' '\"OldTest\"'
run merge-fix 31 failures merge-5 "$work"; ended 31
expect "only old ones: nothing new"      is "$(state 31 's.merge.status')" clean
printf 'FAKE_MODE=credit\n' > "$tmp/answers/judge-failures.sh"
run merge-fix 31 failures merge-5 "$work"; ended 31
expect "no engine left: says so"         is "$(state 31 's.merge.status+" "+s.merge.out_of_usage.engine')" "out_of_usage sonnet"
rm -rf "$runs/engines-out" # the project's other runners would switch too; the next tickets here are fresh
run merge-fix 32 failures merge-1 "$work"
expect "a ticket that isn't done is refused" has "$out" 'ticket #32 is not done'

echo "A conflict is left in progress for the runner to resolve and review"
printf '{"roles":{"runner":"sonnet"},"mode":"light","test_command":null}\n' > "$main/.factory/config.json"
printf '{"number":33,"title":"Ticket 33","body":"Do the thing.","labels":[]}\n' > "$tmp/gh/33.json"
run start 33 --branch work
ended 33
expect "ticket 33 is done"               is "$(state 33 's.status')" 'done'
echo theirs > "$main/work-33.txt"; git_main add work-33.txt; git_main commit -qm "Another ticket"
w33=$(git_main rev-parse HEAD)
tree 33 merge -q --no-edit work > /dev/null 2>&1
expect "the merge stopped on a conflict" is "$(git -C "$main/.factory/worktrees/33" rev-parse --verify --quiet MERGE_HEAD)" "$w33"
cat > "$tmp/answers/33-implementer.sh" <<'S'
echo resolved > "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -q --no-edit
answer="SUMMARY: Resolved the conflict in work-$ticket.txt.
COMMIT: $(git rev-parse HEAD)"
S
run merge-fix 33 conflict "$w33"; ended 33
expect "it answers as start does"        has "$out" '"ok":true,"ticket":33'
expect "the conflict is fixed and reviewed" is "$(state 33 's.merge.status+" "+s.merge.kind+" "+s.merge.files.join()+" "+s.merge_tries+" "+s.fix_rounds')" 'fixed conflict work-33.txt 1 0'
expect "...with no judgment needed"      is "$(calls 33 judge-failures)" 0
expect "...the ticket stays done"        is "$(state 33 's.status')" 'done'
expect "...the fix task names the file"  file_has "$runs/33/fix-merge-1.task.md" 'work-33.txt'
expect "...and how to finish the merge"  file_has "$runs/33/fix-merge-1.task.md" 'git commit --no-edit'
expect "...the merge commit was recorded" is "$(state 33 's.merge.merge_commit')" "$(tree 33 rev-parse HEAD)"
expect "...and the conflict base too"    is "$(state 33 's.merge.conflict_base')" "$(tree 33 rev-parse HEAD^1)"
expect "...the review is a conflict review" file_has "$tmp/out/33-reviewer-2.stdin.txt" 'conflict fix review'
expect "...naming the merge commit"      file_has "$tmp/out/33-reviewer-2.stdin.txt" "MERGE: $(tree 33 rev-parse HEAD)"
expect "...and the fix resolved the file" is "$(tree 33 show HEAD:work-33.txt)" resolved

echo "A fix review can say the ticket itself is wrong"
printf '{"number":34,"title":"Ticket 34","body":"Do the thing.","labels":[]}\n' > "$tmp/gh/34.json"
run start 34 --branch work
ended 34
echo theirs > "$main/work-34.txt"; git_main add work-34.txt; git_main commit -qm "Another ticket 34"
w34=$(git_main rev-parse HEAD)
tree 34 merge -q --no-edit work > /dev/null 2>&1
cp "$tmp/answers/33-implementer.sh" "$tmp/answers/34-implementer.sh"
cat > "$tmp/answers/34-reviewer.sh" <<'S'
if [ "$call" = 1 ]; then answer="VERDICT: PASS"; else answer="VERDICT: FAIL
PROBLEMS:
- [ticket] the ticket asks for both versions -> a person has to correct it"; fi
S
run merge-fix 34 conflict "$w34"; ended 34
expect "the fix review blocks the merge at once" is "$(state 34 's.merge.status+" "+s.merge.reason+" "+s.merge_tries')" \
  'blocked the ticket is wrong: the ticket asks for both versions -> a person has to correct it 1'
expect "...with its problem listed"       is "$(state 34 's.merge.problems.join()')" \
  '[ticket] the ticket asks for both versions -> a person has to correct it'
expect "...and no second fix starts"      is "$(calls 34 implementer)" 2

printf '\n%s merge tests passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
