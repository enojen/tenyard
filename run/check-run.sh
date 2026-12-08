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

send_event() {
  local ok="$1" summary="$2"
  jq -n --arg id "$event_id" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg project "$TENBOX_PROJECT_ID" \
    --arg task "$TENBOX_TASK" --arg sha "$TENBOX_SHA" --argjson ok "$ok" --arg summary "$summary" \
    '[{ id: $id, at: $at, type: "check.finished", project: $project, task: $task, sha: $sha, tier: "full", ok: $ok, summary: $summary }]' \
    | curl -fsS --retry 5 --retry-all-errors --retry-delay 2 -X POST "$TENPORT_URL/events" \
      -H "Authorization: Bearer $TENPORT_TOKEN" -H 'Content-Type: application/json' --data-binary @-
}

start_next_run() {
  if [ ! -f "$repo_dir/tenbox.yaml" ]; then
    echo "tenbox next cannot run: no clone with tenbox.yaml in $repo_dir"
    return 0
  fi
  (cd "$repo_dir" && tenbox next "$TENBOX_TASK")
}

finish() {
  echo "check run: ok=$1 $2"
  send_event "$1" "$2" || exit 1
  start_next_run
  exit 0
}

trust_injector_ca() {
  local bundle="$HOME/ca-bundle.crt"
  cat /etc/ssl/certs/ca-certificates.crt "$TENBOX_INJECTOR_CA" > "$bundle"
  export SSL_CERT_FILE="$bundle" GIT_SSL_CAINFO="$bundle" NODE_EXTRA_CA_CERTS="$bundle"
}

fetch_sha() {
  git -C "$repo_dir" init --quiet \
    && git -C "$repo_dir" fetch --quiet --depth 1 "${TENBOX_REPO/https:\/\//https://x-access-token:$GITHUB_TOKEN@}" "$TENBOX_SHA" \
    && git -C "$repo_dir" checkout --quiet FETCH_HEAD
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
  (cd "$repo_dir" && bash -c "$TENBOX_SETUP" < /dev/null)
}

run_check() {
  local name="$1" command="$2" started="$SECONDS" exit_code
  (cd "$repo_dir" && bash -c "$command" < /dev/null)
  exit_code=$?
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
    --output "type=image,name=$image,push=true,registry.insecure=true"
}

trust_injector_ca
clone_repo || finish false "clone of $TENBOX_REPO at $TENBOX_SHA failed"
run_setup || finish false "setup failed with exit $?"
run_checks
if [ "${#failed_checks[@]}" -gt 0 ]; then
  finish false "$(IFS=,; echo "${failed_checks[*]}") failed"
fi
summary="all $checks_run check(s) pass"
if [ "$TENBOX_BUILD_IMAGE" = yes ]; then
  build_image || finish false "image build failed"
  summary="$summary, image $image pushed"
fi
finish true "$summary"
