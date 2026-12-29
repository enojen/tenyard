#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/run/worker-agent.sh"
template="$root/run/job.yaml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

stubs="$tmp/stubs"
mkdir -p "$stubs"
for name in git claude sleep tenbox curl; do
  cat > "$stubs/$name" << 'EOF2'
#!/usr/bin/env bash
CASE_DIR="${HOME%/home}"
# shellcheck disable=SC1091
[ ! -f "$CASE_DIR/stub.env" ] || . "$CASE_DIR/stub.env"
echo "$(basename "$0") $*" >> "$CASE_DIR/calls"
case "$(basename "$0") $*" in
  "git clone "*)
    [ -z "${STUB_CLONE_FAILS:-}" ] || exit 128
    mkdir -p "${@: -1}"
    ;;
  "git "*" ls-files "*) [ -z "${STUB_UNTRACKED:-}" ] || exit 1 ;;
  "claude agents --json")
    count="$(cat "$CASE_DIR/agents-calls" 2> /dev/null || echo 0)"
    echo $((count + 1)) > "$CASE_DIR/agents-calls"
    status=idle
    [ "$count" -ge "${STUB_BUSY_CHECKS:-0}" ] || status=busy
    if [ "$count" -eq 0 ]; then
      echo '[{"id":"old","pid":1,"status":"idle"}]'
    elif [ -n "${STUB_NEW_SESSION:-}" ]; then
      echo "[{\"id\":\"old\",\"pid\":1,\"status\":\"idle\"},{\"id\":\"new\",\"pid\":2,\"status\":\"$status\"}]"
    else
      echo '[{"id":"old","pid":1,"status":"idle"}]'
    fi
    ;;
  "curl "*)
    count="$(cat "$CASE_DIR/curl-calls" 2> /dev/null || echo 0)"
    echo $((count + 1)) > "$CASE_DIR/curl-calls"
    [ -z "${STUB_STATE_FAILS:-}" ] || exit 22
    step=worker
    [ "$count" -eq 0 ] || step="${STUB_STEP_LATER:-worker}"
    echo "{\"step\":\"$step\"}"
    ;;
  "sleep "*)
    [ -n "${STUB_DRAIN:-}" ] || exit 0
    rm -f "$HOME"/.tenbox/p1/outbox/*.json
    ;;
esac
exit 0
EOF2
  chmod +x "$stubs/$name"
done
printf 'injector ca\n' > "$tmp/injector-ca.crt"

failed=0
fail() {
  echo "FAIL $case_name: $1" >&2
  failed=1
}

called() { grep -c -- "$1" "$CASE_DIR/calls" || true; }
command_env() { grep -c -- "^$1" "$CASE_DIR/command-env" || true; }

# shellcheck disable=SC2016
run_case() {
  case_name="$1"
  shift
  CASE_DIR="$tmp/$case_name"
  mkdir -p "$CASE_DIR/home/.claude"
  export CASE_DIR
  status=0
  : > "$CASE_DIR/stub.env"
  local args=() arg
  for arg in "$@"; do
    if [[ "$arg" == STUB_* ]]; then echo "${arg%%=*}='${arg#*=}'" >> "$CASE_DIR/stub.env"; else args+=("$arg"); fi
  done
  env -i PATH="$stubs:$PATH" HOME="$CASE_DIR/home" \
    GITHUB_TOKEN=tbxph_test CLAUDE_CREDENTIALS='{"login":"x"}' TENBOX_INJECTOR_CA="$tmp/injector-ca.crt" \
    TENBOX_TASK=TEN-1 TENBOX_PROJECT=demo TENBOX_PROJECT_ID=p1 TENBOX_REPO=https://github.com/owner/demo.git TENBOX_BASE=main \
    TENBOX_GIT_NAME=Runner TENBOX_GIT_EMAIL=runner@example.test \
    TENBOX_CMD='env > "${HOME%/home}/command-env"; pwd > "${HOME%/home}/command-dir"; stat -c %a "$HOME/.claude/.credentials.json" > "${HOME%/home}/login-mode"; [ -z "$WRITE_OUTBOX" ] || { mkdir -p "$HOME/.tenbox/p1/outbox"; echo "{}" > "$HOME/.tenbox/p1/outbox/e1.json"; }; exit "$COMMAND_EXIT"' \
    TENBOX_ENV='{"DATABASE_URL":"postgres://x","COMMAND_EXIT":"0","WRITE_OUTBOX":""}' \
    TENPORT_URL=http://tenport.test TENPORT_TOKEN=run-token HTTPS_PROXY=http://proxy.test:3128 \
    "${args[@]}" bash "$script" > "$CASE_DIR/log" 2>&1 || status=$?
}

run_case green
[ "$status" = 0 ] || fail "exit $status: $(tail -5 "$CASE_DIR/log")"
[ "$(jq -r '.projects | keys | sort | join(" ")' "$CASE_DIR/home/.claude.json")" = "/opt/tenbox $CASE_DIR/home/.tenbox $CASE_DIR/home/wt/demo/TEN-1 $CASE_DIR/home/wt/demo/main" ] || fail "trust: $(jq -c . "$CASE_DIR/home/.claude.json")"
[ "$(jq -r .hasCompletedOnboarding "$CASE_DIR/home/.claude.json")" = true ] || fail "onboarding is not done"
[ "$(cat "$CASE_DIR/login-mode")" = 600 ] || fail "the claude login has mode $(cat "$CASE_DIR/login-mode")"
grep -q "plugin marketplace add /opt/tenbox" "$CASE_DIR/calls" || fail "the plugin marketplace is not added"
grep -q "plugin install tenbox@tenbox" "$CASE_DIR/calls" || fail "the plugin is not installed"
grep -q "config --global user.name Runner" "$CASE_DIR/calls" || fail "no git name"
grep -q "config --global user.email runner@example.test" "$CASE_DIR/calls" || fail "no git email"
grep -q "x-access-token:tbxph_test@github.com" "$CASE_DIR/calls" || fail "the placeholder is not the token for github.com"
grep -q "clone --quiet --branch main https://github.com/owner/demo.git $CASE_DIR/home/wt/demo/main" "$CASE_DIR/calls" || fail "no clone at the base: $(cat "$CASE_DIR/calls")"
[ "$(cat "$CASE_DIR/command-dir")" = "$CASE_DIR/home/wt/demo/main" ] || fail "the command did not run in the main checkout"
[ "$(command_env DATABASE_URL=postgres://x)" = 1 ] || fail "no project env in the command"
[ "$(command_env TENPORT_TOKEN=run-token)" = 1 ] || fail "no run token in the command"
[ "$(command_env TENPORT_URL=http://tenport.test)" = 1 ] || fail "no Tenport URL in the command"
[ "$(command_env HTTPS_PROXY=http://proxy.test:3128)" = 1 ] || fail "no proxy in the command"
[ "$(command_env CLAUDE_CREDENTIALS)" = 0 ] || fail "the claude login is in the command env"
[ "$(command_env GITHUB_TOKEN)" = 0 ] || fail "the GitHub token is in the command env"
[ "$(called '^sleep')" = 0 ] || fail "the script slept with no session and an empty outbox"
[ ! -e "$CASE_DIR/home/.claude/.credentials.json" ] || fail "the claude login stays after the run"

run_case command-exit TENBOX_ENV='{"COMMAND_EXIT":"7","WRITE_OUTBOX":""}'
[ "$status" = 7 ] || fail "the exit code is $status, want 7"

run_case untracked STUB_UNTRACKED=1
[ "$status" = 1 ] || fail "exit $status, want 1"
grep -q "tenbox.yaml is not tracked in the main checkout on base main" "$CASE_DIR/log" || fail "no log line: $(tail -3 "$CASE_DIR/log")"
[ ! -e "$CASE_DIR/command-env" ] || fail "the command ran with no tenbox.yaml"
[ ! -e "$CASE_DIR/home/.claude/.credentials.json" ] || fail "the claude login stays after a stop"

run_case clone-never-works STUB_CLONE_FAILS=1
[ "$status" = 1 ] || fail "exit $status, want 1"
grep -q "clone of https://github.com/owner/demo.git failed" "$CASE_DIR/log" || fail "no log line: $(tail -3 "$CASE_DIR/log")"
[ "$(called '^sleep')" -ge 4 ] || fail "the clone did not retry"
[ ! -e "$CASE_DIR/command-env" ] || fail "the command ran with no clone"

run_case old-session-only STUB_NEW_SESSION=
[ "$(called 'claude agents')" = 2 ] || fail "an old idle session was waited for"

run_case new-session STUB_NEW_SESSION=1 STUB_BUSY_CHECKS=3
[ "$status" = 0 ] || fail "exit $status"
[ "$(called '^sleep')" -ge 3 ] || fail "the script did not wait for a busy session"
grep -q "sessions idle" "$CASE_DIR/log" || fail "no idle log line: $(tail -3 "$CASE_DIR/log")"

run_case idle-session STUB_NEW_SESSION=1 STUB_BUSY_CHECKS=1
[ "$(called '^sleep 30$')" = 10 ] || fail "an idle session was waited for $(called '^sleep 30$') times 30 s, want 5 minutes"
grep -q "sessions idle for 5 min, last status: idle" "$CASE_DIR/log" || fail "no last status in the log: $(tail -3 "$CASE_DIR/log")"

run_case step-done STUB_NEW_SESSION=1 STUB_BUSY_CHECKS=1 STUB_STEP_LATER=check
[ "$status" = 0 ] || fail "exit $status"
[ "$(called '^sleep 30$')" = 0 ] || fail "the run waited $(called '^sleep 30$') times 30 s after its step was done"
grep -q "the step worker is done and the step check waits" "$CASE_DIR/log" || fail "no log line: $(tail -3 "$CASE_DIR/log")"
grep -q "curl .*Bearer run-token http://tenport.test/tasks/TEN-1/state?project=p1&full_checks=true" "$CASE_DIR/calls" || fail "the state was not asked: $(cat "$CASE_DIR/calls")"

run_case step-done-while-busy STUB_NEW_SESSION=1 STUB_BUSY_CHECKS=4 STUB_STEP_LATER=check
[ "$(called '^sleep 30$')" = 3 ] || fail "a busy session was not waited for: $(called '^sleep 30$') times 30 s, want 3"

run_case open-card STUB_NEW_SESSION=1 STUB_BUSY_CHECKS=1 STUB_STEP_LATER=none
[ "$(called '^sleep 30$')" = 10 ] || fail "a session with an open card was waited for $(called '^sleep 30$') times 30 s, want 5 minutes"

run_case state-fails STUB_NEW_SESSION=1 STUB_BUSY_CHECKS=1 STUB_STATE_FAILS=1
[ "$(called '^sleep 30$')" = 10 ] || fail "with no state the session was waited for $(called '^sleep 30$') times 30 s, want 5 minutes"

run_case outbox-drains TENBOX_ENV='{"COMMAND_EXIT":"0","WRITE_OUTBOX":"1"}' STUB_DRAIN=1
[ "$status" = 0 ] || fail "exit $status"
[ "$(called '^sleep')" -ge 1 ] || fail "the script did not wait for the outbox"
grep -q "outbox is empty" "$CASE_DIR/log" || fail "no empty log line: $(tail -3 "$CASE_DIR/log")"

run_case outbox-stays TENBOX_ENV='{"COMMAND_EXIT":"3","WRITE_OUTBOX":"1"}'
[ "$status" = 3 ] || fail "exit $status, want the command's 3"
grep -q "outbox still holds 1 event(s) after .* s: e1.json" "$CASE_DIR/log" || fail "no limit log line: $(tail -3 "$CASE_DIR/log")"
[ ! -e "$CASE_DIR/home/.claude/.credentials.json" ] || fail "the claude login stays after the limit"

run_case no-next-after-session STUB_NEW_SESSION=1 STUB_BUSY_CHECKS=1
[ "$(called '^tenbox ')" = 0 ] || fail "the script called tenbox: $(grep '^tenbox ' "$CASE_DIR/calls")"

run_case no-next-after-outbox TENBOX_ENV='{"COMMAND_EXIT":"0","WRITE_OUTBOX":"1"}' STUB_DRAIN=1
[ "$(called '^tenbox ')" = 0 ] || fail "the script called tenbox after the outbox"

run_case command-exit-is-exit TENBOX_ENV='{"COMMAND_EXIT":"7","WRITE_OUTBOX":""}'
[ "$status" = 7 ] || fail "exit $status, want the command's 7"

run_case twice
first="$(cat "$CASE_DIR/command-dir")"
run_case twice
[ "$status" = 0 ] && [ "$(cat "$CASE_DIR/command-dir")" = "$first" ] || fail "a second run in the same home gave another result"

grep -q 'runAsUser: 1000$' "$template" || fail "the worker agent does not run as uid 1000, the user tenbox of the box image"
grep -q 'runAsGroup: 1000$' "$template" || fail "the worker agent does not run as gid 1000"
grep -q 'fsGroup: 1000,' "$template" || fail "the home of the worker agent is not given to gid 1000"
grep -q 'command: \[bash, /etc/tenyard/worker-agent/worker-agent.sh\]' "$template" || fail "the worker agent does not run the script"
grep -q 'name: worker-agent-script' "$template" || fail "the template does not mount the ConfigMap worker-agent-script"
grep -q 'name: worker-agent-script' "$root/run/kustomization.yaml" || fail "no ConfigMap worker-agent-script in the kustomization"
grep -q 'name: TENPORT_TOKEN' "$template" || fail "no run token in the template"
grep -q 'name: task-__NAME__-__RUN__-token, key: token' "$template" || fail "the run token is not the Secret task-__NAME__-__RUN__-token"
grep -q 'name: TENPORT_URL' "$template" || fail "no Tenport URL in the template"
grep -q 'name: TENBOX_PROJECT_ID' "$template" || fail "no project id in the template"
for gone in ARCHIVE TRACKER_API_KEY NTFY_URL; do
  ! grep -q "$gone" "$template" || fail "the template still has $gone"
done
job_name="$(sed -n 's/^  name: \(task-__NAME__-__RUN__\)$/\1/p' "$template")"
[ -n "$job_name" ] || fail "the Job of the worker agent has no name"
secret_names="$(grep -oE 'secretKeyRef: \{ name: [^,} ]+' "$template" | sed 's/.*: //' | grep -E '__NAME__' || true)"
for secret_name in $secret_names; do
  [[ "$secret_name" == "$job_name"-* ]] || fail "the Secret $secret_name does not start with the Job name $job_name"
done

[ "$failed" = 0 ] || tail -n +1 "$tmp"/*/log >&2
exit "$failed"
