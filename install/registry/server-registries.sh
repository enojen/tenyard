#!/usr/bin/env bash
# Writes the registries.yaml of the registry (with the node password) on the control-plane server,
# as the autoscaler does for a worker, and restarts k3s there when the file changed: k3s reads it
# at start. A second run changes nothing and restarts nothing. Needs KUBECONFIG, kubectl and ssh
# to the server as root.
#
# Usage: server-registries.sh <server ssh host>
set -euo pipefail
host="$1"
dir="$(cd "$(dirname "$0")" && pwd)"

umask 077
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
kubectl -n registry get secret node -o jsonpath='{.data.password}' | base64 -d > "$tmp/password"
sed "s|__REGISTRY_NODE_PASSWORD__|$(cat "$tmp/password")|" "$dir/registries.yaml" > "$tmp/registries.yaml"
ssh "root@$host" 'umask 077; cat > /etc/rancher/k3s/registries.yaml.new
  if cmp -s /etc/rancher/k3s/registries.yaml.new /etc/rancher/k3s/registries.yaml; then
    rm /etc/rancher/k3s/registries.yaml.new
  else
    mv /etc/rancher/k3s/registries.yaml.new /etc/rancher/k3s/registries.yaml
    systemctl restart k3s
  fi' < "$tmp/registries.yaml"
