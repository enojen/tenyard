#!/usr/bin/env bash
set -uo pipefail

idle_minutes=5
session_check_seconds=30
outbox_wait_seconds=600
outbox_check_seconds=5
clone_attempts=5
claude_home="$HOME/.claude"
main_dir="$HOME/wt/$TENBOX_PROJECT/main"
worktree_dir="$HOME/wt/$TENBOX_PROJECT/$TENBOX_TASK"
tenbox_home="$HOME/.tenbox"
outbox_dir="$tenbox_home/$TENBOX_PROJECT_ID/outbox"
box_env=(HOME="$HOME" PATH="$PATH" USER=tenbox LOGNAME=tenbox SHELL=/bin/bash)

log() { echo "worker agent: $*"; }

clean_env() { env -i "${box_env[@]}" "$@"; }

trust_injector_ca() {
  local bundle="$HOME/ca-bundle.crt"
  cat /etc/ssl/certs/ca-certificates.crt "$TENBOX_INJECTOR_CA" > "$bundle"
  box_env+=(SSL_CERT_FILE="$bundle" GIT_SSL_CAINFO="$bundle" NODE_EXTRA_CA_CERTS="$bundle")
}

pass_through_env() {
  local name
  for name in HTTPS_PROXY HTTP_PROXY NO_PROXY; do
    [ -z "${!name:-}" ] || box_env+=("$name=${!name}" "${name,,}=${!name}")
  done
  for name in NODE_USE_ENV_PROXY DISABLE_TELEMETRY DISABLE_ERROR_REPORTING DISABLE_AUTOUPDATER TENPORT_URL TENPORT_TOKEN; do
    [ -z "${!name:-}" ] || box_env+=("$name=${!name}")
  done
}

write_claude_login() {
  install -d "$claude_home"
  install -m 600 /dev/null "$claude_home/.credentials.json"
  printf '%s' "$CLAUDE_CREDENTIALS" > "$claude_home/.credentials.json"
  jq -n --arg main "$main_dir" --arg worktree "$worktree_dir" --arg plugin /opt/tenbox --arg tenbox_home "$tenbox_home" \
    '{ hasCompletedOnboarding: true, theme: "dark",
       projects: ([$main, $worktree, $plugin, $tenbox_home] | map({ (.): { hasTrustDialogAccepted: true } }) | add) }' \
    > "$HOME/.claude.json"
}

install_tenbox_plugin() {
  clean_env claude plugin marketplace add /opt/tenbox > /dev/null \
    && clean_env claude plugin install tenbox@tenbox > /dev/null
}

setup_git() {
  clean_env git config --global user.name "$TENBOX_GIT_NAME"
  clean_env git config --global user.email "$TENBOX_GIT_EMAIL"
  clean_env git config --global "url.https://x-access-token:$GITHUB_TOKEN@github.com/.insteadOf" https://github.com/
}

clone_repo() {
  local attempt
  for attempt in $(seq 1 "$clone_attempts"); do
    rm -rf "$main_dir"
    mkdir -p "$(dirname "$main_dir")"
    clean_env git clone --quiet ${TENBOX_BASE:+--branch "$TENBOX_BASE"} "$TENBOX_REPO" "$main_dir" && return 0
    [ "$attempt" -eq "$clone_attempts" ] || sleep 3
  done
  return 1
}

main_checkout_has_manifest() {
  clean_env git -C "$main_dir" ls-files --error-unmatch tenbox.yaml > /dev/null 2>&1
}

project_env=()
read_project_env() {
  mapfile -d '' -t project_env < <(
    jq -j '(. // {}) | to_entries[] | "\(.key)=\(.value)\u0000"' <<< "${TENBOX_ENV:-null}"
  )
}

sessions_json() { clean_env claude agents --json 2> /dev/null || echo "[]"; }

session_keys() { jq -c '[.[] | "\(.id):\(.pid)"]' <<< "$1"; }

sessions_of_run() {
  jq -c --argjson before "$1" '[.[] | select(.status == "busy" or (("\(.id):\(.pid)") as $key | $before | any(. == $key) | not))]' <<< "$2"
}

current_step() {
  # shellcheck disable=SC2016
  clean_env TASK="$TENBOX_TASK" PROJECT="$TENBOX_PROJECT_ID" bash -c \
    'curl -sf --max-time 20 -H "Authorization: Bearer $TENPORT_TOKEN" "$TENPORT_URL/tasks/$TASK/state?project=$PROJECT&full_checks=true"' \
    | jq -r '.step // empty' 2> /dev/null
}

next_step_waits() {
  local step
  step="$(current_step)"
  case "$step" in
    "" | none | "$step_at_start") return 1 ;;
  esac
  log "the step $step_at_start is done and the step $step waits for this run to end"
}

wait_for_sessions() {
  local idle_checks=0 sessions working
  while :; do
    sessions="$(sessions_of_run "$keys_before" "$(sessions_json)")"
    if [ "$(jq length <<< "$sessions")" -eq 0 ]; then
      log "no session of this run"
      return
    fi
    working="$(jq '[.[] | select(.status == "busy")] | length' <<< "$sessions")"
    if [ "$working" -gt 0 ]; then idle_checks=0; else idle_checks=$((idle_checks + 1)); fi
    if [ "$working" -eq 0 ] && next_step_waits; then return; fi
    if [ $(((idle_checks - 1) * session_check_seconds)) -ge $((idle_minutes * 60)) ]; then
      log "sessions idle for $idle_minutes min, last status: $(jq -r 'map(.status // "none") | join(", ")' <<< "$sessions")"
      return
    fi
    sleep "$session_check_seconds"
  done
}

outbox_events() { find "$outbox_dir" -maxdepth 1 -name '*.json' -printf '%f\n' 2> /dev/null | sort; }

wait_for_empty_outbox() {
  local waited=0 left
  while :; do
    left="$(outbox_events)"
    if [ -z "$left" ]; then
      log "outbox is empty"
      return
    fi
    if [ "$waited" -ge "$outbox_wait_seconds" ]; then
      log "outbox still holds $(wc -l <<< "$left") event(s) after $waited s: $(tr '\n' ' ' <<< "$left")"
      return
    fi
    sleep "$outbox_check_seconds"
    waited=$((waited + outbox_check_seconds))
  done
}

# shellcheck disable=SC2329
remove_logins() {
  rm -f "$claude_home/.credentials.json" "$HOME/.gitconfig"
}

: "${TENBOX_TASK:?}" "${TENBOX_PROJECT:?}" "${TENBOX_PROJECT_ID:?}" "${TENBOX_REPO:?}" "${TENBOX_CMD:?}"
: "${CLAUDE_CREDENTIALS:?}" "${GITHUB_TOKEN:?no GitHub token: the App is not installed on the repository}"

trap remove_logins EXIT
trap 'exit 143' TERM INT
trust_injector_ca
pass_through_env
write_claude_login
install_tenbox_plugin || { log "the Tenbox plugin could not be installed"; exit 1; }
setup_git
clone_repo || { log "clone of $TENBOX_REPO failed"; exit 1; }
main_checkout_has_manifest || { log "tenbox.yaml is not tracked in the main checkout on base ${TENBOX_BASE:-the default branch}"; exit 1; }
read_project_env
unset GITHUB_TOKEN CLAUDE_CREDENTIALS TENPORT_TOKEN

step_at_start="$(current_step)"
keys_before="$(session_keys "$(sessions_json)")"
env -i "${project_env[@]}" "${box_env[@]}" bash -c "cd '$main_dir' && $TENBOX_CMD" < /dev/null
command_status=$?
log "command ended with exit code $command_status"
wait_for_sessions
wait_for_empty_outbox
exit "$command_status"
