#!/usr/bin/env bash
# Checks the Kubernetes manifests: the build of clusters/tenyard (every object of the cluster
# that lives in git) and the templates of a task Job and of a check run Job in run/. kubeconform checks them against
# the API schemas of the cluster's version (strict: an unknown field fails), then kube-linter
# with its default checks. An object that breaks a kube-linter check on purpose says why in an
# `ignore-check.kube-linter.io/<check>` annotation. Run tools/install.sh first.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
bin="$root/.tools/bin"
cd "$root"

# The Kubernetes version of the cluster (docs/operations.md, "Versions").
kubernetes_version=1.36.5

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# The four layers of Flux (clusters/tenyard/layers.yaml), each built as Flux builds it, and
# Flux itself. The objects of Flux's own kinds (GitRepository, Kustomization, Provider, Alert) have no schema
# here, nor do its CRDs, which `flux install --export` writes, nor do Tetragon's CRDs and
# policies; Flux checks its objects with a dry run when it applies them.
for layer in clusters/tenyard/cluster clusters/tenyard/infrastructure clusters/tenyard/apps; do
  "$bin/kustomize" build "$layer"
  echo ---
done > "$tmp/cluster.yaml"
"$bin/kustomize" build clusters/tenyard > "$tmp/flux.yaml"
# The services of a task are strategic merge patches of the Job, not objects of their own.
templates=(run/job.yaml run/check-run.yaml)

"$bin/kubeconform" -kubernetes-version "$kubernetes_version" -strict -summary \
  -skip CustomResourceDefinition,TracingPolicyNamespaced "$tmp/cluster.yaml" "${templates[@]}"
"$bin/kubeconform" -kubernetes-version "$kubernetes_version" -strict -summary \
  -skip GitRepository,Kustomization,Provider,Alert,CustomResourceDefinition "$tmp/flux.yaml"
"$bin/kube-linter" lint "$tmp/cluster.yaml" "$tmp/flux.yaml" "${templates[@]}"
