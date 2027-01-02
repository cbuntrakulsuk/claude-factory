#!/usr/bin/env bash
# Tests for preparing each new worktree: worktree_setup, worktree_copy and FACTORY_PORT.
# run-tests.sh runs this too; on its own: bash tests/worktree-prep-tests.sh. No model calls (see fake-claude.sh)
# and no GitHub (see fake-gh.js).

set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && { pwd -W 2>/dev/null || pwd -P; })
runner="$here/../runner/ticket-runner.js"
tmp="$here/.tmp-worktree-prep"
rm -rf "$tmp"
mkdir -p "$tmp/main folder/.factory/engines" "$tmp/out" "$tmp/user" "$tmp/gh" "$tmp/answers"
main="$tmp/main folder" runs="$main/.factory/runs"
export FACTORY_CLAUDE_BIN="$here/fake-claude.sh" FACTORY_GH_BIN="$here/fake-gh.js" FACTORY_USER_DIR="$tmp/user"
export FAKE_OUT="$tmp/out" FAKE_GH="$tmp/gh" FAKE_ANSWERS="$tmp/answers" FAKE_MODE=answer FAKE_MAIN="$main"
unset OPENCODE_API_KEY
chmod +x "$FACTORY_CLAUDE_BIN" 2>/dev/null

pass=0 fail=0
expect() { # expect <description> <command...>
  local name=$1; shift
  if "$@"; then pass=$((pass + 1)); printf '  ok    %s\n' "$name"
  else fail=$((fail + 1)); printf '  FAIL  %s\n        output: %s\n        stderr: %s\n' "$name" "${out-}" "$(head -c 500 "$tmp/stderr.txt" 2>/dev/null)"; fi
}
has()    { case "$1" in *"$2"*) return 0 ;; esac; return 1; }
hasnt()  { ! has "$1" "$2"; }
is()     { [ "$1" = "$2" ]; }
file_has()   { [ -f "$1" ] && grep -qF -- "$2" "$1"; }
file_hasnt() { ! file_has "$1" "$2"; }
start() { out=$(cd "$main" && node "$runner" start "$1" 2>"$tmp/stderr.txt"); }
get() { node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(eval(process.argv[2]))' "$1" "$2" 2>/dev/null; }
state() { get "$runs/$1/state.json" "$2"; }
wait_until() { local i=0; while ! "$@"; do sleep 0.2; i=$((i + 1)); [ "$i" -lt 1500 ] || return 1; done; }
finished() { [ -f "$runs/$1/report.md" ] && [ ! -e "$runs/$1/runner.lock" ]; }
wait_done() { local n; for n in "$@"; do wait_until finished "$n" || printf 'ticket %s did not finish\n' "$n"; done; }
ticket() { printf '{"number":%s,"title":"Ticket %s","body":"Do the thing.","labels":[]}\n' "$1" "$1" > "$tmp/gh/$1.json"; }
git_main() { git -C "$main" "$@"; }
port_ok() { [ -n "$1" ] && [ "$1" -ge 4100 ]; }

git_main init -q
git_main symbolic-ref HEAD refs/heads/work
git_main config core.autocrlf false
git_main config user.name t; git_main config user.email t@t
# As an older /factory:setup left it: the worktrees folder isn't named in .factory/.gitignore.
mkdir -p "$main/.factory"
printf 'runs/\n' > "$main/.factory/.gitignore"
printf 'the project file\n' > "$main/.factory/project.md"
printf '*.local\nsetup.marker\ncopied.ogg\nlocal-assets/\n' > "$main/.gitignore"
git_main add -A; git_main commit -qm one

cat > "$tmp/answers/implementer.sh" <<'S'
case "$ticket" in docs-*) cat .env.local > "$FAKE_OUT/$ticket-copied.txt" ;; esac
printf '%s\n' "$FACTORY_PORT" > "$FAKE_OUT/$ticket-implement-port.txt"
echo "$ticket" > "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Work (#$ticket)"
answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
S
cat > "$tmp/answers/reviewer.sh" <<'S'
printf '%s\n' "$FACTORY_PORT" > "$FAKE_OUT/$ticket-review-port.txt"
answer="VERDICT: PASS"
S
cat > "$tmp/answers/tester.sh" <<'S'
printf '%s\n' "$FACTORY_PORT" > "$FAKE_OUT/$ticket-test-port.txt"
answer="VERDICT: PASS
AUTOMATED: 1/1, new failures: none"
S

echo "worktree_setup runs once in the new worktree, before implement"
ticket 1
cat > "$tmp/answers/1-implementer.sh" <<'S'
test -f setup.marker && cat setup.marker > "$FAKE_OUT/seen.marker"
printf '%s\n' "$FACTORY_PORT" > "$FAKE_OUT/$ticket-implement-port.txt"
echo "$ticket" > "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Work (#$ticket)"
answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
S
cat > "$main/.factory/config.json" <<'JSON'
{"mode":"light","max_fix_rounds":0,"worktree_setup":"echo setup >> \"$FAKE_OUT/setup.txt\"; echo ready > setup.marker"}
JSON
start 1
expect "starts"                          has "$out" '"ok":true'
wait_done 1
expect "the ticket is done"              is "$(state 1 's.status')" 'done'
expect "setup ran once"                  is "$(wc -l < "$tmp/out/setup.txt" | tr -d ' ')" 1
expect "setup ran before implement"      file_has "$tmp/out/seen.marker" ready

echo "worktree_setup fails: the ticket is blocked with its output"
ticket 2
cat > "$main/.factory/config.json" <<'JSON'
{"mode":"light","max_fix_rounds":0,"worktree_copy":["missing-setup.local"],"worktree_setup":"echo {1..10} | tr ' ' '\\n'; echo 'npm ERR! cannot install local-dev' >&2; exit 3"}
JSON
start 2
expect "starts"                          has "$out" '"ok":true'
wait_done 2
expect "blocked"                         is "$(state 2 's.status')" blocked
expect "says the setup failed"           is "$(state 2 's.reason')" 'worktree setup failed (exit code 3)'
expect "report has the output"           file_has "$runs/2/report.md" 'npm ERR! cannot install local-dev'
expect "report keeps the output path"    file_has "$runs/2/report.md" 'worktree-setup.automated.txt'
expect "report keeps missing file"       file_has "$runs/2/report.md" 'missing-setup.local'
expect "implement never ran"             [ ! -e "$tmp/out/2-implementer.stdin.txt" ]
expect "the worktree is kept"            [ -d "$main/.factory/worktrees/2" ]

echo "worktree_setup hangs: the ticket is blocked with its output"
ticket 3
cat > "$main/.factory/config.json" <<'JSON'
{"mode":"light","max_fix_rounds":0,"timeout_minutes":{"setup":0.25},"worktree_setup":"echo 'still waiting for setup'; sleep 90"}
JSON
t0=$SECONDS # the 15 s it gets leave a slow machine time to start it and print
start 3
expect "starts"                          has "$out" '"ok":true'
wait_done 3
expect "blocked"                         is "$(state 3 's.status')" blocked
expect "says it timed out"               has "$(state 3 's.reason')" 'worktree setup timed out'
expect "report has the output so far"    file_has "$runs/3/report.md" 'still waiting for setup'
expect "it did not wait 90 seconds"      [ $((SECONDS - t0)) -lt 80 ]

echo "worktree_copy copies git-ignored files in, not into a commit, and names missing ones"
printf 'SECRET=alpha\n' > "$main/.env.local"
printf 'private\n' > "$main/unlisted.local"
printf 'leading\n' > "$main/ space.local"
printf 'glob\n' > "$main/glob-one.local"
printf 'ignored only in main\n' > "$main/main-only.txt"
printf 'main-only.txt\n' >> "$main/.gitignore"
node -e 'const fs=require("fs"),p=require("path"),m=process.argv[1];
  try {
    for (const [name,target] of [["external", "../outside"], ["internal", ".env.local"], ["dangling", "missing"]])
      fs.symlinkSync(target,p.join(m,name+".local"));
  } catch(e) { if (e.code!=="EPERM") throw e; }' "$main"
printf 'outside\n' > "$tmp/outside"
printf 'sound\n' > "$main/copied.ogg"
mkdir -p "$main/local-assets/sub"
printf 'a\n' > "$main/local-assets/a.txt"; printf 'b\n' > "$main/local-assets/sub/b.txt"
printf 'plain\n' > "$main/not-ignored.txt"
ticket 4
cat > "$tmp/answers/4-implementer.sh" <<'S'
{ cat .env.local; cat copied.ogg; cat local-assets/a.txt; cat local-assets/sub/b.txt; } > "$FAKE_OUT/4-seen.txt" 2>/dev/null
if [ -e not-ignored.txt ]; then echo present; else echo absent; fi > "$FAKE_OUT/4-not-ignored.txt"
echo "$ticket" > "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Work (#$ticket)"
answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
S
cat > "$main/.factory/config.json" <<'JSON'
{"mode":"light","max_fix_rounds":0,"worktree_copy":[".env.local","copied.ogg","local-assets","missing.secret","not-ignored.txt"," space.local","glob-*.local",":!bogus","main-only.txt","external.local","internal.local","dangling.local","../outside",".factory/runs"]}
JSON
start 4
expect "starts"                          has "$out" '"ok":true'
wait_done 4
expect "the ticket is done"              is "$(state 4 's.status')" 'done'
expect "an ignored file was copied"      file_has "$tmp/out/4-seen.txt" 'SECRET=alpha'
expect "a listed ignored file too"       file_has "$tmp/out/4-seen.txt" 'sound'
expect "ignored folders are copied"      file_has "$tmp/out/4-seen.txt" 'b'
expect "a file that isn't ignored stays out" is "$(cat "$tmp/out/4-not-ignored.txt" 2>/dev/null)" absent
committed=$(git -C "$main/.factory/worktrees/4" ls-tree -r --name-only HEAD)
expect "copied files are not committed"  is "$(printf '%s\n' "$committed" | grep -E '(\.env\.local|copied\.ogg|local-assets)' || true)" ""
expect "the worktree stays clean"        is "$(git -C "$main/.factory/worktrees/4" status --porcelain --untracked-files=all)" ""
expect "a missing file is named in the report" file_has "$runs/4/report.md" 'missing.secret'
expect "a non-ignored file is named too" file_has "$runs/4/report.md" 'not-ignored.txt'
tree="$main/.factory/worktrees/4"
expect "leading whitespace survives" file_has "$tree/ space.local" leading
expect "glob matches" file_has "$tree/glob-one.local" glob
expect "pathspec magic rejected" file_has "$runs/4/report.md" ':!bogus is not a supported path'
expect "unrelated ignored files stay out" [ ! -e "$tree/unlisted.local" ]
expect "runtime files stay out" [ ! -e "$tree/.factory/runs" ]
expect "worktree ignore rules checked" file_has "$runs/4/report.md" 'main-only.txt is not git-ignored in the worktree'
expect "parent path rejected" file_has "$runs/4/report.md" '../outside must be a relative path'
for link in external internal dangling; do
  if [ -L "$main/$link.local" ]; then
    expect "$link link rejected" file_has "$runs/4/report.md" "$link.local is missing, linked"
    expect "$link target not copied" [ ! -e "$tree/$link.local" ]
  fi
done
git_main restore .gitignore

echo "Every step and suite in a worktree gets the same FACTORY_PORT"
ticket 5
cat > "$main/.factory/config.json" <<'JSON'
{"mode":"full","max_fix_rounds":0,"test_command":"echo suite-port=$FACTORY_PORT"}
JSON
start 5
expect "starts"                          has "$out" '"ok":true'
wait_done 5
port=$(state 5 's.port')
expect "the ticket is done"              is "$(state 5 's.status')" 'done'
expect "a port is recorded"              port_ok "$port"
expect "implement gets it"               is "$(cat "$tmp/out/5-implement-port.txt" 2>/dev/null)" "$port"
expect "review gets it"                  is "$(cat "$tmp/out/5-review-port.txt" 2>/dev/null)" "$port"
expect "test gets it"                    is "$(cat "$tmp/out/5-test-port.txt" 2>/dev/null)" "$port"
expect "the suite after implement gets it" file_has "$runs/5/implement.automated.txt" "suite-port=$port"
expect "the suite before test gets it"   file_has "$runs/5/test-1.automated.txt" "suite-port=$port"

echo "Two live worktrees get different ports"
ticket 6; ticket 7
cat > "$main/.factory/config.json" <<'JSON'
{"mode":"light","max_fix_rounds":0}
JSON
cat > "$tmp/answers/6-implementer.sh" <<'S'
printf '%s\n' "$FACTORY_PORT" > "$FAKE_OUT/$ticket-implement-port.txt"
i=0; while [ ! -f "$FAKE_ANSWERS/$ticket.go" ] && [ "$i" -lt 1500 ]; do sleep 0.2; i=$((i + 1)); done
echo "$ticket" > "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Work (#$ticket)"
answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
S
(cd "$main" && node "$runner" start 6) > "$tmp/start6.txt" 2>"$tmp/stderr6.txt" < /dev/null &
pid6=$!
start 7
wait "$pid6"
expect "ticket 6 starts"                 file_has "$tmp/start6.txt" '"ok":true'
expect "ticket 7 starts beside it"       has "$out" '"ok":true'
wait_done 7
port7=$(state 7 's.port')
expect "ticket 7 has its own port"       port_ok "$port7"
expect "the two live worktrees differ"   [ "$(state 6 's.port')" != "$port7" ]
touch "$tmp/answers/6.go"
wait_done 6
expect "both finished"                   is "$(state 6 's.status') $(state 7 's.status')" 'done done'
expect "each step kept its ticket's port" is "$(cat "$tmp/out/6-implement-port.txt") $(cat "$tmp/out/7-implement-port.txt")" "$(state 6 's.port') $(state 7 's.port')"

echo "The scheduler's merge suite gets the worktree's FACTORY_PORT"
export FAKE_BOARD=1
ticket 8
cat > "$tmp/answers/8-implementer.sh" <<'S'
echo a > "$FAKE_MAIN/a.txt"; printf '\n## Docs\n\nKeep the notes.\n' >> "$FAKE_MAIN/.factory/project.md"
git -C "$FAKE_MAIN" add a.txt .factory/project.md; git -C "$FAKE_MAIN" commit -qm a
printf '%s\n' "$FACTORY_PORT" > "$FAKE_OUT/$ticket-implement-port.txt"
echo "$ticket" > "work-$ticket.txt"; git add "work-$ticket.txt"; git commit -qm "Work (#$ticket)"
answer="SUMMARY: Ticket $ticket works.
COMMIT: $(git rev-parse HEAD)"
S
cat > "$main/.factory/config.json" <<'JSON'
{"mode":"light","max_fix_rounds":0,"test_command":"echo merge-suite-port=$FACTORY_PORT","worktree_setup":"echo prep >> \"$FAKE_OUT/prep8.txt\"","worktree_copy":[".env.local"]}
JSON
out=$(cd "$main" && node "$here/../runner/scheduler.js" queue 8 2>"$tmp/stderr.txt")
expect "queued"                          has "$out" '"ok":true'
board="$runs/status/board.json"
merged8() { [ "$(get "$board" 's.tickets.find(t=>t.ticket==8).state' 2>/dev/null)" = merged ]; }
expect "ticket 8 merges"                 wait_until merged8
expect "the scheduler ends"              wait_until [ ! -e "$runs/scheduler.lock" ]
expect "the merge suite ran, not reused" is "$(get "$runs/8/merge-1.summary.json" 's.automated_reused')" false
expect "the merge suite ran in its worktree" file_has "$runs/8/merge-1.automated.txt" "merge-suite-port=$(state 8 's.port')"
for _ in $(seq 1 1500); do docsdir=$(cd "$runs" && find . -maxdepth 1 -name 'docs-*' 2>/dev/null | head -n 1); docsdir=${docsdir#./}; [ -n "$docsdir" ] && ls "$runs/commands/"*/report.md >/dev/null 2>&1 && break; sleep 0.2; done
expect "the docs worktree was prepared too" is "$(wc -l < "$tmp/out/prep8.txt" 2>/dev/null | tr -d ' ')" 2
expect "docs received the copied file" file_has "$tmp/out/$docsdir-copied.txt" 'SECRET=alpha'
expect "the docs worker got its worktree's port" file_has "$tmp/out/$docsdir-implement-port.txt" "$(get "$runs/$docsdir/state.json" 's.port')"
expect "docs did not commit the copied file" is "$(git_main ls-tree -r --name-only work | grep -F .env.local || true)" ""

expect "Docs recovers completed setup without replaying it" node "$here/docs-prep-recovery.js" "$main"

echo "Backslashes in worktree_setup are kept as written"
ticket 9
cat > "$main/.factory/config.json" <<'JSON'
{"mode":"light","max_fix_rounds":0,"worktree_setup":"printf '%s\\n' 'a\\b' > \"$FAKE_OUT/backslash.txt\""}
JSON
start 9
expect "starts"                          has "$out" '"ok":true'
wait_done 9
expect "the ticket is done"              is "$(state 9 's.status')" 'done'
expect "the command kept its backslash"  is "$(cat "$tmp/out/backslash.txt" 2>/dev/null)" 'a\b'

echo "A damaged port registry cannot release a live port"
ticket 11
cp "$runs/ports.json" "$tmp/ports.saved"
printf 'junk' > "$runs/ports.json"
start 11
wait_done 11
expect "bad registry blocks" is "$(state 11 's.status')" blocked
expect "registry named" has "$(state 11 's.reason')" 'ports.json'
expect "bad registry preserved" is "$(cat "$runs/ports.json")" junk
cp "$tmp/ports.saved" "$runs/ports.json"

echo "A ports lock that isn't readable blocks with a clear reason"
ticket 10
printf 'junk' > "$runs/ports.lock"
cat > "$main/.factory/config.json" <<'JSON'
{"mode":"light","max_fix_rounds":0}
JSON
start 10
expect "starts"                          has "$out" '"ok":true'
wait_done 10
expect "blocked, not hung"               is "$(state 10 's.status')" blocked
expect "...saying what to check"          has "$(state 10 's.reason')" 'ports.lock'

printf '\n%s worktree prep tests passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
