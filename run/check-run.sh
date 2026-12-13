#!/usr/bin/env bash
set -uo pipefail

registry=registry.registry.svc.cluster.local:5000
buildkit_address=tcp://buildkitd.buildkit.svc.cluster.local:1234
build_proxy=http://proxy.egress.svc.cluster.local:3130
repo_dir="$HOME/repo"
image="$registry/$TENBOX_PROJECT:$TENBOX_SHA"
event_id="$(cat /proc/sys/kernel/random/uuid)"
checks_run=0
failed_checks=()
output_dir="$(mktemp -d)"
output_lines=200
output_bytes=32768

send_event() {
  local ok="$1" summary="$2" output="$3"
  jq -n --arg id "$event_id" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg project "$TENBOX_PROJECT_ID" \
    --arg task "$TENBOX_TASK" --arg sha "$TENBOX_SHA" --argjson ok "$ok" --arg summary "$summary" --arg output "$output" \
    '[{ id: $id, at: $at, type: "check.finished", project: $project, task: $task, sha: $sha, tier: "full", ok: $ok, summary: $summary }
      + (if $output == "" then {} else { output: $output } end)]' \
    | curl -fsS --retry 5 --retry-all-errors --retry-delay 2 -X POST "$TENPORT_URL/events" \
      -H "Authorization: Bearer $TENPORT_TOKEN" -H 'Content-Type: application/json' --data-binary @-
}

set_git_identity() {
  if [ -z "${TENBOX_GIT_NAME:-}" ] || [ -z "${TENBOX_GIT_EMAIL:-}" ]; then
    echo "tenbox next has no git identity: the request has no author"
    return 0
  fi
  git config --global user.name "$TENBOX_GIT_NAME"
  git config --global user.email "$TENBOX_GIT_EMAIL"
}

start_next_run() {
  if [ ! -f "$repo_dir/tenbox.yaml" ]; then
    echo "tenbox next cannot run: no clone with tenbox.yaml in $repo_dir"
    return 0
  fi
  set_git_identity
  (cd "$repo_dir" && tenbox next "$TENBOX_TASK")
}

finish() {
  echo "check run: ok=$1 $2"
  send_event "$1" "$2" "${3:-}" || exit 1
  start_next_run
  exit 0
}

run_in_repo_logged() {
  local log_name="$1" command="$2"
  (cd "$repo_dir" && bash -c "$command" < /dev/null) 2>&1 | tee "$output_dir/$log_name.log"
  return "${PIPESTATUS[0]}"
}

end_of_output() {
  tail -n "$output_lines" "$1" | tail -c "$output_bytes"
}

failed_checks_output() {
  local name
  for name in "${failed_checks[@]}"; do
    echo "check $name: exit $(cat "$output_dir/$name.exit")"
    tail -n "$output_lines" "$output_dir/$name.log"
  done | tail -c "$output_bytes"
}

trust_injector_ca() {
  local bundle="$HOME/ca-bundle.crt"
  cat /etc/ssl/certs/ca-certificates.crt "$TENBOX_INJECTOR_CA" > "$bundle"
  export SSL_CERT_FILE="$bundle" GIT_SSL_CAINFO="$bundle" NODE_EXTRA_CA_CERTS="$bundle"
}

fetch_sha() {
  { git -C "$repo_dir" init --quiet \
    && git -C "$repo_dir" fetch --quiet --depth 1 "${TENBOX_REPO/https:\/\//https://x-access-token:$TENBOX_CLONE_TOKEN@}" "$TENBOX_SHA" \
    && git -C "$repo_dir" checkout --quiet FETCH_HEAD; } 2>&1 | tee "$output_dir/clone.log"
  return "${PIPESTATUS[0]}"
}

clone_repo() {
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    rm -rf "$repo_dir"
    mkdir -p "$repo_dir"
    fetch_sha && return 0
    sleep 3
  done
  return 1
}

run_setup() {
  run_in_repo_logged setup "$TENBOX_SETUP"
}

run_check() {
  local name="$1" command="$2" started="$SECONDS" exit_code
  run_in_repo_logged "$name" "$command"
  exit_code=$?
  echo "$exit_code" > "$output_dir/$name.exit"
  echo "check $name: exit $exit_code, $((SECONDS - started)) s"
  checks_run=$((checks_run + 1))
  [ "$exit_code" -eq 0 ] || failed_checks+=("$name")
}

run_checks() {
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    run_check "${line%%=*}" "${line#*=}"
  done <<< "$TENBOX_CHECKS"
}

buildctl_client() {
  buildctl --addr "$buildkit_address" --tlscacert /tls/ca.pem --tlscert /tls/cert.pem --tlskey /tls/key.pem "$@"
}

wait_for_daemon() {
  for _ in $(seq 1 150); do
    buildctl_client debug workers > /dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

build_image() {
  wait_for_daemon || return 1
  buildctl_client build --frontend dockerfile.v0 --local context="$repo_dir" --local dockerfile="$repo_dir" \
    --opt "build-arg:HTTPS_PROXY=$build_proxy" --opt "build-arg:HTTP_PROXY=$build_proxy" \
    --opt "build-arg:https_proxy=$build_proxy" --opt "build-arg:http_proxy=$build_proxy" \
    --output "type=image,name=$image,push=true,registry.insecure=true" 2>&1 | tee "$output_dir/build.log"
  return "${PIPESTATUS[0]}"
}

trust_injector_ca
clone_repo || finish false "clone of $TENBOX_REPO at $TENBOX_SHA failed" "$(end_of_output "$output_dir/clone.log")"
unset TENBOX_CLONE_TOKEN
run_setup || finish false "setup failed with exit $?" "$(end_of_output "$output_dir/setup.log")"
run_checks
if [ "${#failed_checks[@]}" -gt 0 ]; then
  finish false "$(IFS=,; echo "${failed_checks[*]}") failed" "$(failed_checks_output)"
fi
summary="all $checks_run check(s) pass"
if [ "$TENBOX_BUILD_IMAGE" = yes ]; then
  build_image || finish false "image build failed" "$(end_of_output "$output_dir/build.log")"
  summary="$summary, image $image pushed"
fi
finish true "$summary"
