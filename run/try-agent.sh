#!/usr/bin/env bash
set -uo pipefail

claude_home="$HOME/.claude"
repo_dir="$HOME/repo"
empty_dir="$HOME/try"
plugin_dir=/opt/tenbox
clone_attempts=5
sidecar_attempts=20
sidecar_pause=1
sidecar_call_timeout=2
box_env=(HOME="$HOME" PATH="$PATH" USER=tenbox LOGNAME=tenbox SHELL=/bin/bash)

log() { echo "try agent: $*"; }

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
  for name in NODE_USE_ENV_PROXY DISABLE_TELEMETRY DISABLE_ERROR_REPORTING TENPORT_URL TENPORT_TOKEN \
    TENBOX_ADDRESS TENBOX_SIDECAR; do
    [ -z "${!name:-}" ] || box_env+=("$name=${!name}")
  done
}

write_claude_login() {
  install -d "$claude_home"
  install -m 600 /dev/null "$claude_home/.credentials.json"
  printf '%s' "$CLAUDE_CREDENTIALS" > "$claude_home/.credentials.json"
  jq -n --arg empty "$empty_dir" --arg repo "$repo_dir" --arg plugin "$plugin_dir" \
    '{ hasCompletedOnboarding: true, theme: "dark",
       projects: ([$empty, $repo, $plugin] | map({ (.): { hasTrustDialogAccepted: true } }) | add) }' \
    > "$HOME/.claude.json"
}

install_tenbox_plugin() {
  clean_env claude plugin marketplace add "$plugin_dir" > /dev/null \
    && clean_env claude plugin install tenbox@tenbox > /dev/null
}

fetch_sha() {
  { clean_env git -C "$repo_dir" init --quiet \
    && clean_env git -C "$repo_dir" fetch --quiet --depth 1 "${TENBOX_REPO/https:\/\//https://x-access-token:$TENBOX_CLONE_TOKEN@}" "$TENBOX_SHA" \
    && clean_env git -C "$repo_dir" checkout --quiet FETCH_HEAD; } 2>&1
}

clone_repo() {
  local attempt
  for attempt in $(seq 1 "$clone_attempts"); do
    rm -rf "$repo_dir"
    mkdir -p "$repo_dir"
    fetch_sha && return 0
    [ "$attempt" -eq "$clone_attempts" ] || sleep 3
  done
  return 1
}

set_git_identity() {
  if [ -z "${TENBOX_GIT_NAME:-}" ] || [ -z "${TENBOX_GIT_EMAIL:-}" ]; then
    log "tenbox next has no git identity: the request has no author"
    return 0
  fi
  git config --global user.name "$TENBOX_GIT_NAME"
  git config --global user.email "$TENBOX_GIT_EMAIL"
}

wait_for_sidecar() {
  local attempt
  for attempt in $(seq 1 "$sidecar_attempts"); do
    clean_env curl --silent --output /dev/null --max-time "$sidecar_call_timeout" "$TENBOX_SIDECAR/records" && return 0
    [ "$attempt" -eq "$sidecar_attempts" ] || sleep "$sidecar_pause"
  done
  return 1
}

run_try_agent() {
  mkdir -p "$empty_dir"
  (cd "$empty_dir" && clean_env claude --agent tenbox:try --permission-mode bypassPermissions -p "$TENBOX_PROMPT" < /dev/null)
}

start_next_run() {
  if [ ! -f "$repo_dir/tenbox.yaml" ]; then
    log "tenbox next cannot run: no clone with tenbox.yaml in $repo_dir"
    return 0
  fi
  set_git_identity
  (cd "$repo_dir" && clean_env tenbox next "$TENBOX_TASK") || log "tenbox next failed"
}

# shellcheck disable=SC2329
remove_logins() {
  rm -f "$claude_home/.credentials.json" "$HOME/.gitconfig"
}

: "${TENBOX_TASK:?}" "${TENBOX_PROJECT_ID:?}" "${TENBOX_REPO:?}" "${TENBOX_SHA:?}" "${TENBOX_PROMPT:?}"
: "${TENBOX_ADDRESS:?}" "${TENBOX_SIDECAR:?}" "${CLAUDE_CREDENTIALS:?}" "${TENBOX_CLONE_TOKEN:?}"

trap remove_logins EXIT
trap 'exit 143' TERM INT
trust_injector_ca
pass_through_env
write_claude_login
install_tenbox_plugin || { log "the Tenbox plugin could not be installed"; exit 1; }
clone_repo || { log "clone of $TENBOX_REPO at $TENBOX_SHA failed"; exit 1; }
unset CLAUDE_CREDENTIALS TENBOX_CLONE_TOKEN

if wait_for_sidecar; then
  run_try_agent
  agent_status=$?
  log "try agent ended with exit code $agent_status"
else
  agent_status=1
  log "the sidecar at $TENBOX_SIDECAR did not answer in $((sidecar_attempts * (sidecar_pause + sidecar_call_timeout))) s: the try agent does not start"
fi
start_next_run
exit "$agent_status"
