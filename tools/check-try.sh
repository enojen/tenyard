#!/usr/bin/env bash
# Checks the two templates of Try (docs/reference.md, "Try on the cluster"): the project runtime,
# a pod with no Secret behind a Service and two NetworkPolicies, and the try agent, a Job whose
# script runs against stubs. Run tools/install.sh first for the other checks of the templates.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/run/try-agent.sh"
runtime="$root/run/project-runtime.yaml"
agent="$root/run/try-agent.yaml"
policy="$root/clusters/tenyard/cluster/networkpolicy.yaml"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

failed=0
fail() {
  echo "FAIL $case_name: $1" >&2
  failed=1
}

document_of() {
  awk -v kind="$2" 'BEGIN { RS = "\n---\n" } $0 ~ ("(^|\n)kind: " kind "(\n|$)") { print }' "$1"
}

case_name=project-runtime
pod="$(document_of "$runtime" Pod)"
service="$(document_of "$runtime" Service)"
runtime_policy="$(document_of "$runtime" NetworkPolicy)"
[ -n "$pod" ] && [ -n "$service" ] && [ -n "$runtime_policy" ] || fail "the template lacks a Pod, a Service or a NetworkPolicy"
[ "$(grep -c '^kind: Job$' "$runtime" || true)" = 0 ] || fail "the runtime is a Job, it must be a Pod"
pod_without_pull_secret="$(grep -v 'imagePullSecrets' <<< "$pod")"
grep -qi 'secret' <<< "$pod_without_pull_secret" && fail "the pod reads a Secret: $(grep -i 'secret' <<< "$pod_without_pull_secret" | head -3)"
grep -q 'name: ghcr' <<< "$pod" || fail "the pod has no pull secret for the sidecar image"
[ "$(grep -c 'try-sidecar' <<< "$pod" || true)" -ge 1 ] || fail "the pod has no try-sidecar container"
[ "$(grep -c 'port: 770' <<< "$service" || true)" = 2 ] || fail "the Service has not two ports"
grep -q 'port: 7700, targetPort: try-proxy' <<< "$service" || fail "the Service does not open the proxy port"
grep -q 'port: 7701, targetPort: try-sidecar' <<< "$service" || fail "the Service does not open the sidecar port"
[ "$(grep -c 'targetPort' <<< "$service")" = 2 ] || fail "the Service opens another port"
grep -q 'kind: try-agent, task: "__TASK__", project-id: "__PROJECT_ID__"' <<< "$runtime_policy" || fail "the runtime ingress is not limited to the try agent of its task and project"
[ "$(grep -c 'podSelector' <<< "$(sed -n '/ingress:/,/egress:/p' <<< "$runtime_policy")")" = 1 ] || fail "the runtime ingress has more than one source"
grep -q 'ports: \[{ protocol: TCP, port: 7700 }, { protocol: TCP, port: 7701 }\]' <<< "$(sed -n '/ingress:/,/egress:/p' <<< "$runtime_policy")" || fail "the runtime ingress is not limited to the two sidecar ports"
runtime_egress="$(sed -n '/^  egress:/,$p' <<< "$runtime_policy")"
[ "$(grep -c -- '- to:' <<< "$runtime_egress")" = 1 ] || fail "the runtime egress has more than DNS"
grep -q 'k8s-app: kube-dns' <<< "$runtime_egress" || fail "the runtime egress has no DNS"
grep -q 'activeDeadlineSeconds' <<< "$pod" || fail "the runtime has no deadline"

case_name=try-agent-policy
agent_policy="$(document_of "$agent" NetworkPolicy)"
[ -n "$agent_policy" ] || fail "the template has no NetworkPolicy"
agent_egress="$(sed -n '/^  egress:/,$p' <<< "$agent_policy")"
[ "$(grep -c -- '- to:' <<< "$agent_egress")" = 4 ] || fail "the try agent egress has not four targets"
for target in 'k8s-app: kube-dns' 'app: proxy' 'app: tenport' 'kind: project-runtime, task: "__TASK__", project-id: "__PROJECT_ID__"'; do
  grep -q "$target" <<< "$agent_egress" || fail "the try agent egress has no $target"
done
grep -q 'kind: project-runtime, task: "__TASK__", project-id: "__PROJECT_ID__"' <<< "$(grep -B1 -A3 'kind: project-runtime' <<< "$agent_egress")" || fail "the runtime target is not of its task and project"
grep -q 'ports: \[{ protocol: TCP, port: 7700 }, { protocol: TCP, port: 7701 }\]' <<< "$agent_egress" || fail "the runtime ports are not the two sidecar ports"
grep -q 'ipBlock' <<< "$agent_egress" && fail "the try agent has a way out that is not the proxy"

case_name=try-agent-job
grep -q '^kind: Job$' "$agent" || fail "the try agent is not a Job"
grep -q 'GITHUB_TOKEN' "$agent" && fail "the try agent has the GitHub write placeholder"
grep -q 'secretKeyRef: { name: try-agent-__NAME__-__RUN__-placeholder, key: placeholder }' "$agent" || fail "the try agent does not clone with a run placeholder"
grep -q -- '-clone' "$agent" && fail "the try agent reads a Secret with a real clone token"
grep -q 'try-agent.sh' "$agent" || fail "the Job does not run try-agent.sh"
for field in __ADDRESS__ __SIDECAR__ __PROMPT__ __SHA__ __TASK__; do
  grep -q "$field" "$agent" || fail "the Job has no $field"
done
grep -q 'name: TENPORT_TOKEN' "$agent" || fail "the Job has no run token"
grep -q 'runAsUser: 1000$' "$agent" || fail "the Job does not run as uid 1000"

case_name=box-egress
grep -q 'key: kind, operator: NotIn' "$policy" || fail "box-egress still selects the pods of Try"

stubs="$tmp/stubs"
mkdir -p "$stubs"
for name in git claude tenbox sleep curl; do
  cat > "$stubs/$name" << 'EOF2'
#!/usr/bin/env bash
CASE_DIR="${HOME%/home}"
echo "$(basename "$0") $*" >> "$CASE_DIR/calls"
case "$(basename "$0") $*" in
  "git "*" fetch "*)
    failures="$CASE_DIR/clone-failures"
    remaining="$(cat "$failures" 2> /dev/null || echo 0)"
    [ "$remaining" -le 0 ] || { echo $((remaining - 1)) > "$failures"; echo "fatal: unable to access the repository" >&2; exit 128; }
    env | sort > "$CASE_DIR/fetch-env"
    touch "$HOME/repo/tenbox.yaml"
    ;;
  "claude --agent "*)
    pwd > "$CASE_DIR/claude-directory"
    env | sort > "$CASE_DIR/claude-env"
    [ ! -f "$CASE_DIR/agent-exit" ] || exit "$(cat "$CASE_DIR/agent-exit")"
    ;;
  "tenbox next "*) pwd > "$CASE_DIR/next-directory" ;;
  "curl "*)
    failures="$CASE_DIR/sidecar-failures"
    remaining="$(cat "$failures" 2> /dev/null || echo 0)"
    [ "$remaining" -le 0 ] || { echo $((remaining - 1)) > "$failures"; exit 7; }
    ;;
esac
exit 0
EOF2
  chmod +x "$stubs/$name"
done
printf 'injector ca\n' > "$tmp/injector-ca.crt"

called() { grep -c -- "$1" "$CASE_DIR/calls" || true; }

run_case() {
  case_name="$1"
  shift
  CASE_DIR="$tmp/$case_name"
  mkdir -p "$CASE_DIR/home"
  status=0
  env -i PATH="$stubs:$PATH" HOME="$CASE_DIR/home" \
    TENBOX_INJECTOR_CA="$tmp/injector-ca.crt" TENBOX_TASK=TEN-1 TENBOX_PROJECT_ID=p1 \
    TENBOX_REPO=https://github.com/owner/demo.git TENBOX_SHA=abc123 TENBOX_PROMPT="Try task TEN-1 at http://project.test" \
    TENBOX_ADDRESS=http://project.test:7700 TENBOX_SIDECAR=http://project.test:7701 \
    TENBOX_CLONE_TOKEN=read-token CLAUDE_CREDENTIALS='{"login":true}' TENPORT_URL=http://tenport.test TENPORT_TOKEN=run-token \
    HTTPS_PROXY=http://proxy.test:3128 "$@" bash "$script" > "$CASE_DIR/log" 2>&1 || status=$?
}

run_case green
[ "$status" = 0 ] || fail "the script exited with $status: $(tail -5 "$CASE_DIR/log")"
grep -q "fetch --quiet --depth 1 https://x-access-token:read-token@github.com/owner/demo.git abc123" "$CASE_DIR/calls" || fail "no read-only fetch of the sha"
grep -q 'claude --agent tenbox:try --permission-mode bypassPermissions -p Try task TEN-1 at http://project.test' "$CASE_DIR/calls" || fail "claude did not run the try agent with the prompt: $(grep claude "$CASE_DIR/calls")"
[ "$(cat "$CASE_DIR/claude-directory")" = "$CASE_DIR/home/try" ] || fail "claude ran in $(cat "$CASE_DIR/claude-directory"), want an empty directory"
[ -z "$(ls -A "$CASE_DIR/home/try")" ] || fail "the directory of the try agent is not empty"
[ "$(cat "$CASE_DIR/next-directory")" = "$CASE_DIR/home/repo" ] || fail "tenbox next ran in $(cat "$CASE_DIR/next-directory"), want the clone"
fetch_bundle="$(sed -n 's/^GIT_SSL_CAINFO=//p' "$CASE_DIR/fetch-env")"
[ -n "$fetch_bundle" ] || fail "the fetch has no GIT_SSL_CAINFO"
grep -q 'injector ca' "$fetch_bundle" 2> /dev/null || fail "the bundle of the fetch does not hold the injector CA"
grep -q '^TENBOX_CLONE_TOKEN=' "$CASE_DIR/fetch-env" && fail "the fetch has the clone token in its env"
for name in CLAUDE_CREDENTIALS TENBOX_CLONE_TOKEN GITHUB_TOKEN; do
  grep -q "^$name=" "$CASE_DIR/claude-env" && fail "the try agent sees $name"
done
grep -q '^TENPORT_TOKEN=run-token$' "$CASE_DIR/claude-env" || fail "the try agent has no run token"
grep -q '^TENBOX_ADDRESS=http://project.test:7700$' "$CASE_DIR/claude-env" || fail "the try agent has no project address"
grep -q '^TENBOX_SIDECAR=http://project.test:7701$' "$CASE_DIR/claude-env" || fail "the try agent has no sidecar address"
[ ! -e "$CASE_DIR/home/.claude/.credentials.json" ] || fail "the login stays after the run"
[ "$(called 'tenbox next TEN-1')" = 1 ] || fail "tenbox next did not run once"
first_calls="$(sed "s|$CASE_DIR||g" "$CASE_DIR/calls")"
run_case green-again
[ "$status" = 0 ] || fail "a second run exited with $status"
[ "$(sed "s|$CASE_DIR||g" "$CASE_DIR/calls")" = "$first_calls" ] || fail "a second run made other calls"

mkdir -p "$tmp/red-agent"
echo 3 > "$tmp/red-agent/agent-exit"
run_case red-agent
[ "$status" = 3 ] || fail "exit is $status, want 3 from the try agent"
[ "$(called 'tenbox next TEN-1')" = 1 ] || fail "tenbox next did not run after a failed try agent"

mkdir -p "$tmp/clone-never-works"
echo 100 > "$tmp/clone-never-works/clone-failures"
run_case clone-never-works
[ "$status" = 1 ] || fail "exit is $status, want 1 when the clone fails"
[ "$(called 'claude --agent')" = 0 ] || fail "the try agent ran without a clone"
[ "$(called 'sleep')" -ge 4 ] || fail "the clone did not retry"
[ ! -e "$CASE_DIR/home/.claude/.credentials.json" ] || fail "the login stays after a failed clone"

mkdir -p "$tmp/sidecar-late"
echo 2 > "$tmp/sidecar-late/sidecar-failures"
run_case sidecar-late
[ "$status" = 0 ] || fail "the script exited with $status when the sidecar answers late"
[ "$(called 'curl .*http://project.test:7701/records')" = 3 ] || fail "the sidecar was not called until it answered: $(grep curl "$CASE_DIR/calls")"
[ "$(called 'claude --agent')" = 1 ] || fail "the try agent did not start once"

mkdir -p "$tmp/sidecar-never"
echo 1000 > "$tmp/sidecar-never/sidecar-failures"
run_case sidecar-never
[ "$status" != 0 ] || fail "exit is 0 when the sidecar never answers"
[ "$(called 'claude --agent')" = 0 ] || fail "the try agent started without a sidecar"
[ "$(called 'tenbox next TEN-1')" = 1 ] || fail "tenbox next did not run when the sidecar never answers"
grep -q 'http://project.test:7701.*60' "$CASE_DIR/log" || fail "the log names no sidecar address and time: $(cat "$CASE_DIR/log")"

exit "$failed"
