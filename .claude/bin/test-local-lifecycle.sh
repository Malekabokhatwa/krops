#!/usr/bin/env bash
# Test for .claude/bin/local-lifecycle. It runs the wrapper in a throwaway
# git repository whose scripts/toolbox-run.sh is a stub that prints its
# arguments and the names of its environment variables, so nothing real runs.
set -uo pipefail

LL="$(cd "$(dirname "$0")" && pwd)/local-lifecycle"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
pass=0 fail=0

git init -q "$TMP/main"
mkdir -p "$TMP/main/scripts"
cat > "$TMP/main/scripts/toolbox-run.sh" <<'EOF'
#!/usr/bin/env bash
echo "ARGS:$*"
[ -z "${STUB_SLEEP:-}" ] || exec sleep "$STUB_SLEEP"   # like the exec of docker run
env | cut -d= -f1 | grep -E '^(AWS_|AZURE_|ARM_|GOOGLE_|CLOUDSDK_|KROPS_PROFILE$|KEEP_ME$)' | sed 's/^/ENV:/'
EOF
chmod +x "$TMP/main/scripts/toolbox-run.sh"
git -C "$TMP/main" add -A
git -C "$TMP/main" -c user.name=t -c user.email=t@example.invalid commit -qm init
git -C "$TMP/main" worktree add -q --detach "$TMP/wt"

ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); printf 'FAIL %s\n%s\n' "$1" "$2"; }

# run <name> <dir> <want-exit> <args...>: sets $out and $rc
run() {
  local name="$1" dir="$2" want="$3"; shift 3
  out=$(cd "$dir" && AWS_PROFILE=prod AWS_SECRET_ACCESS_KEY=s AZURE_CLIENT_SECRET=s \
    ARM_CLIENT_SECRET=s GOOGLE_APPLICATION_CREDENTIALS=/k.json CLOUDSDK_CONFIG=/g \
    KROPS_PROFILE=aws KEEP_ME=1 "$LL" "$@" 2>&1)
  rc=$?
  if [ "$rc" -eq "$want" ]; then ok; else bad "$name: want exit $want, got $rc" "$out"; fi
}
has()    { if grep -qx -- "$2" <<<"$out"; then ok; else bad "$1: missing '$2'" "$out"; fi; }
hasnt()  { if grep -qE -- "$2" <<<"$out"; then bad "$1: unexpected '$2'" "$out"; else ok; fi; }

# Allowed forms reach the toolbox with every cloud variable removed.
run "bootstrap local-host" "$TMP/wt" 0 bootstrap local-host
has   "bootstrap local-host" "ARGS:bootstrap local-host"
hasnt "bootstrap local-host" '^ENV:(AWS_|AZURE_|ARM_|GOOGLE_|CLOUDSDK_|KROPS_PROFILE$)'
has   "bootstrap local-host" "ENV:KEEP_ME"

run "teardown local-host" "$TMP/wt" 0 teardown local-host
has   "teardown local-host" "ARGS:teardown local-host"

run "teardown --no-profile" "$TMP/wt" 0 teardown --no-profile
has   "teardown --no-profile" "ARGS:teardown"
hasnt "teardown --no-profile" '^ENV:(AWS_|AZURE_|ARM_|GOOGLE_|CLOUDSDK_|KROPS_PROFILE$)'

# Refusals never reach the toolbox.
run "bootstrap --no-profile" "$TMP/wt" 2 bootstrap --no-profile
hasnt "bootstrap --no-profile" '^ARGS:'
run "bootstrap aws"          "$TMP/wt" 2 bootstrap aws
hasnt "bootstrap aws" '^ARGS:'
run "pivot local-host"       "$TMP/wt" 2 pivot local-host
run "one argument"           "$TMP/wt" 2 bootstrap
run "main checkout"          "$TMP/main" 2 bootstrap local-host
hasnt "main checkout" '^ARGS:'

# The PID in LOCAL_LIFECYCLE_PIDFILE is the run itself: started the way
# lifecycle-verifier starts it, a TERM to that PID ends the toolbox process,
# and the shell around it still logs the exit code.
(cd "$TMP/wt" && STUB_SLEEP=60 LOCAL_LIFECYCLE_PIDFILE="$TMP/run.pid" \
  nohup sh -c "$LL bootstrap local-host; echo exit=\$?" > "$TMP/run.log" 2>&1 &)
for _ in $(seq 50); do
  pid=$(cat "$TMP/run.pid" 2>/dev/null) && [ "$(ps -o comm= -p "${pid:-0}" 2>/dev/null)" = sleep ] && break
  sleep 0.1
done
out="pid=${pid:-none} is '$(ps -o comm= -p "${pid:-0}" 2>/dev/null)', not the toolbox process"
case "$out" in *"'sleep'"*) ok ;; *) bad "pidfile" "$out" ;; esac
[ -n "${pid:-}" ] && kill "$pid"
for _ in $(seq 50); do grep -q '^exit=' "$TMP/run.log" && break; sleep 0.1; done
out=$(cat "$TMP/run.log")
has "stopped by pidfile" "exit=143"
if kill -0 "${pid:-0}" 2>/dev/null; then bad "stopped by pidfile" "still running"; else ok; fi

touch "$TMP/wt/.env"
run ".env present"           "$TMP/wt" 2 bootstrap local-host
hasnt ".env present" '^ARGS:'

echo "passed=$pass failed=$fail"; [ "$fail" -eq 0 ]
