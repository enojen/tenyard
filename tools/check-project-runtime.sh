#!/usr/bin/env bash
# Checks the template of the project runtime (docs/reference.md, "The project runtime"): a pod with no
# Secret behind a Service and a NetworkPolicy. Run tools/install.sh first for the other checks of the templates.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
runtime="$root/run/project-runtime.yaml"
policy="$root/clusters/tenyard/cluster/networkpolicy.yaml"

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
grep -q 'kind: try-agent, task: "__TASK__"' <<< "$runtime_policy" || fail "the runtime ingress is not limited to the try agent of its task"
[ "$(grep -c 'podSelector' <<< "$(sed -n '/ingress:/,/egress:/p' <<< "$runtime_policy")")" = 1 ] || fail "the runtime ingress has more than one source"
grep -q 'ports: \[{ protocol: TCP, port: 7700 }, { protocol: TCP, port: 7701 }\]' <<< "$(sed -n '/ingress:/,/egress:/p' <<< "$runtime_policy")" || fail "the runtime ingress is not limited to the two sidecar ports"
runtime_egress="$(sed -n '/^  egress:/,$p' <<< "$runtime_policy")"
[ "$(grep -c -- '- to:' <<< "$runtime_egress")" = 1 ] || fail "the runtime egress has more than DNS"
grep -q 'k8s-app: kube-dns' <<< "$runtime_egress" || fail "the runtime egress has no DNS"
grep -q 'activeDeadlineSeconds' <<< "$pod" || fail "the runtime has no deadline"

case_name=box-egress
grep -q 'key: kind, operator: NotIn' "$policy" || fail "box-egress still selects the project runtime"

exit "$failed"
