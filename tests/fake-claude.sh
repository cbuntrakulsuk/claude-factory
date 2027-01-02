#!/usr/bin/env bash
# Stand-in for the claude CLI in the runner tests. FAKE_MODE picks the behaviour; FAKE_OUT is a
# folder where it records what it was given, so the tests can check arguments, env and stdin.

if [ "${1-}" = --version ]; then echo "9.9.9 (Fake Claude)"; exit 0; fi

out=${FAKE_OUT:?FAKE_OUT not set}
if [ -n "${FAKE_ANSWERS-}" ]; then out="$out/step-$$"; mkdir -p "$out"; fi # steps run side by side
printf '%s\n' "$@" > "$out/args.txt"
env | grep -E '^(ANTHROPIC|CLAUDE|USE_|FACTORY_WORKER=)' | sort > "$out/env.txt"
cat > "$out/stdin.txt"

# FAKE_ANSWERS: a folder with an answer per step, for the ticket runner's tests. <ticket>-<role>.sh, or else
# <role>.sh, is sourced for it (role: implementer, reviewer or tester, from the prompt's first line). It
# can do work, and sets $answer (the final message) or FAKE_MODE. What the step was given is kept in
# $FAKE_OUT/<ticket>-<role>.{args,env,stdin}.txt, and each call adds "<ticket> <role>" to $FAKE_OUT/calls.txt.
# A judgment's role is judge-<question>, and its script sets $structured, the answer's JSON, instead. Left
# empty, the call ends as the real CLI does when the model never gives the shape asked for.
# A script can also use $call, this call's number for that ticket and role (what it was sent is kept in
# <ticket>-<role>-<call>.stdin.txt too), and $resumed, the session it continues. A resumed step's prompt
# doesn't name its role; its session does.
if [ -n "${FAKE_ANSWERS-}" ]; then
  resumed=$(sed -n '/^--resume$/{n;p;}' "$out/args.txt")
  role=$(sed -n '1s/^# Factory //p' "$out/stdin.txt")
  [ -z "$resumed" ] || role=${resumed#sess-}
  if [ "$role" = judge ]; then role="judge-$(sed -n 's/^QUESTION: //p' "$out/stdin.txt" | head -n 1)"; fi
  ticket=$(git symbolic-ref --short HEAD); ticket=${ticket#factory/}
  for f in args env stdin; do mv "$out/$f.txt" "$FAKE_OUT/$ticket-$role.$f.txt"; done
  echo "$ticket $role" >> "$FAKE_OUT/calls.txt"
  call=$(grep -c "^$ticket $role\$" "$FAKE_OUT/calls.txt")
  cp "$FAKE_OUT/$ticket-$role.stdin.txt" "$FAKE_OUT/$ticket-$role-$call.stdin.txt"
  answer="" structured="" script="$FAKE_ANSWERS/$ticket-$role.sh"
  [ -f "$script" ] || script="$FAKE_ANSWERS/$role.sh"
  # shellcheck disable=SC1090
  [ ! -f "$script" ] || . "$script"
  case "$role" in judge-*) [ "$FAKE_MODE" != answer ] || FAKE_MODE=judge ;; esac
  answer=${answer//\\/\\\\}; answer=${answer//\"/\\\"}; answer=${answer//$'\n'/\\n}
fi

result() { printf '{"type":"result",%s}\n' "$1"; }

echo '{"type":"system","subtype":"init","session_id":"sess-init"}'
# FAKE_COMMIT=1: commit like an implementer would, so the runner sees HEAD move.
if [ "${FAKE_COMMIT:-0}" = 1 ]; then
  git -c user.name=fake -c user.email=fake@fake commit -q --allow-empty -m "fake work (#12)" >/dev/null
fi
# FAKE_RATE: plan usage events to emit, space-separated <5h util>:<5h reset>:<7d util>:<7d reset>.
read -ra rates <<< "${FAKE_RATE-}"
for r in ${rates[@]+"${rates[@]}"}; do
  IFS=: read -r u5 r5 u7 r7 <<< "$r"
  printf '{"type":"rate_limit_event","rate_limit_info":{"status":"allowed","unifiedWindows":{"five_hour":{"utilization":%s,"resetsAt":%s,"status":"allowed"},"seven_day":{"utilization":%s,"resetsAt":%s,"status":"allowed"}}}}
' "$u5" "$r5" "$u7" "$r7"
done
case "${FAKE_MODE:-success}" in
  answer)
    result "\"subtype\":\"success\",\"is_error\":false,\"duration_ms\":10,\"num_turns\":2,\"result\":\"$answer\",\"session_id\":\"sess-$role\",\"total_cost_usd\":0.01" ;;
  judge)
    if [ -n "$structured" ]; then
      text=${structured//\\/\\\\}; text=${text//\"/\\\"}
      result "\"subtype\":\"success\",\"is_error\":false,\"duration_ms\":10,\"num_turns\":2,\"result\":\"$text\",\"structured_output\":$structured,\"session_id\":\"sess-$role\",\"total_cost_usd\":0.001"
    else
      result "\"subtype\":\"error_max_structured_output_retries\",\"is_error\":true,\"duration_ms\":10,\"num_turns\":5,\"session_id\":\"sess-$role\",\"total_cost_usd\":0.001"
    fi ;;
  success)
    result '"subtype":"success","is_error":false,"duration_ms":1234,"num_turns":7,"result":"VERDICT: PASS\nsaid \"session_id\":\"bogus\" here","session_id":"sess-ok","total_cost_usd":0.125' ;;
  credit)
    result '"subtype":"success","is_error":true,"api_error_status":402,"duration_ms":50,"num_turns":1,"result":"API Error: 402 Insufficient Balance","session_id":"sess-402","total_cost_usd":0' ;;
  ratelimit)
    result '"subtype":"success","is_error":true,"api_error_status":429,"duration_ms":50,"num_turns":1,"result":"API Error: 429 Too Many Requests","session_id":"sess-429","total_cost_usd":0' ;;
  balance-word)
    # An ordinary failure whose text mentions game balance and credits must not look like an engine problem.
    result '"subtype":"success","is_error":true,"api_error_status":500,"duration_ms":50,"num_turns":3,"result":"API Error: 500 while tuning the weapon balance and credits screen","session_id":"sess-500","total_cost_usd":0.01' ;;
  maxturns)
    result '"subtype":"error_max_turns","is_error":true,"duration_ms":9000,"num_turns":60,"session_id":"sess-max","total_cost_usd":0.5' ;;
  nosession)
    echo "No conversation found with session ID: $resumed" >&2
    result "\"subtype\":\"error_during_execution\",\"is_error\":true,\"duration_ms\":0,\"num_turns\":0,\"session_id\":\"$resumed\",\"total_cost_usd\":0,\"errors\":[\"No conversation found with session ID: $resumed\"]"
    exit 1 ;;
  noresult)
    echo "something broke" >&2; exit 3 ;;
  hang)
    # A child process like the ones a real run starts (a test runner, a dev server), plus a native
    # Windows one under Git Bash, so the tests can check that a timeout stops all of them.
    sleep 611 &
    if command -v cmd.exe >/dev/null 2>&1; then ping -n 611 127.0.0.1 >/dev/null 2>&1 & fi
    sleep 600 ;;
  tree|busy)
    # Native programs (node) at each place a worker's can be: its own child, behind a script, and
    # behind a script that a native program's shell runs, as `npm run dev` is under claude.exe.
    if [ -r "/proc/$$/winpid" ]; then cat "/proc/$$/winpid" > "$out/worker.pid"; else echo $$ > "$out/worker.pid"; fi
    here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
    # shellcheck disable=SC2016
    printf 'node "$1" "$2"\ntrue\n' > "$out/script.sh"
    node "$here/fake-tree.js" "$out/beat-child" &
    bash "$out/script.sh" "$here/fake-tree.js" "$out/beat-script" &
    # busy: that last one is started again and again, so some are always just starting.
    again=(); [ "$FAKE_MODE" = tree ] || again=(--again)
    # shellcheck disable=SC2016
    node "$here/fake-tree.js" ${again[@]+"${again[@]}"} "$out/beat-native" bash -c 'bash "$1" "$2" "$3"; true' _ \
      "$out/script.sh" "$here/fake-tree.js" "$out/beat-nested" &
    # The worker itself, so a test can see whether it still runs too.
    for _ in $(seq 1 3000); do printf . >> "$out/beat-worker"; sleep 0.2; done
    : > "$out/expired" ;; # as in fake-tree.js
esac
exit 0
