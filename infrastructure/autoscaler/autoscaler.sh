#!/usr/bin/env bash
# Writes the Secret `tenyard-autoscaler` of the cluster autoscaler: the pool config
# (cluster-config.json: the image and the worker cloud-init, with the registries.yaml of the
# registry and its node password) and a bootstrap token that joins
# workers only. A second run keeps the token and replaces the config. Then it deletes the pod of
# the Deployment, which Flux applies (layer infrastructure), as the autoscaler reads the Secret at
# start. Not `rollout restart`: Flux removes the annotation it writes and restarts it once more. Needs KUBECONFIG, kubectl, jq and ssh to the server as root (the token is made with
# `k3s token create`).
#
# Usage: autoscaler.sh <server ssh host> <server ip on tenyard-net>
# How long a worker stays unneeded before it goes is `--scale-down-unneeded-time` in
# autoscaler.yaml.
set -euo pipefail
host="$1"
server_ip="$2"
dir="$(cd "$(dirname "$0")" && pwd)"
ns=kube-system

token="$(kubectl -n "$ns" get secret tenyard-autoscaler -o jsonpath='{.data.token}' 2> /dev/null | base64 -d || true)"
if [ -z "$token" ]; then
  token="$(ssh "root@$host" k3s token create --ttl 0 --description tenyard-autoscaler)"
fi

umask 077
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
kubectl -n registry get secret node -o jsonpath='{.data.password}' | base64 -d > "$tmp/registry-password"
sed -e "s|__REGISTRY_NODE_PASSWORD__|$(cat "$tmp/registry-password")|" -e 's/^/      /' "$dir/../../apps/registry/registries.yaml" > "$tmp/registries.yaml"
sed -e "s|__SERVER_IP__|$server_ip|" -e "s|__TOKEN__|$token|" \
  -e "/__REGISTRIES_YAML__/{r $tmp/registries.yaml" -e 'd;}' "$dir/worker-cloud-init.yaml" > "$tmp/cloud-init.yaml"
jq -n --rawfile init "$tmp/cloud-init.yaml" \
  '{ imagesForArch: { amd64: "ubuntu-24.04" },
     nodeConfigs: ([ "box-cx43", "box-cpx32", "box-cpx42" ] | map({ key: ., value: { cloudInit: $init } }) | from_entries) }' \
  > "$tmp/cluster-config.json"
printf %s "$token" > "$tmp/token"
kubectl -n "$ns" create secret generic tenyard-autoscaler \
  --from-file=cluster-config.json="$tmp/cluster-config.json" --from-file=token="$tmp/token" \
  --dry-run=client -o yaml | kubectl -n "$ns" apply -f -
kubectl -n "$ns" delete pod -l app=cluster-autoscaler
kubectl -n "$ns" rollout status deployment/cluster-autoscaler --timeout=120s
