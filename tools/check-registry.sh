#!/usr/bin/env bash
# Checks the registry of apps/registry against a real zot: the config of the ConfigMap runs
# in a throwaway container with two test users, and the access rules are called over HTTP. The
# buildkit user pushes, the node user only reads, an anonymous request is refused. Then the
# retention times of the config and the registries.yaml that each node gets. Needs docker, curl and jq.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/apps/registry"
tmp="$(mktemp -d)"
name="check-registry-$$"
# shellcheck disable=SC2329
cleanup() {
  docker rm -f "$name" > /dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

failed=0
expect() {
  if [ "$2" != "$3" ]; then
    echo "$1: HTTP $2, expected $3" >&2
    failed=1
  fi
}

# shellcheck disable=SC2016
buildkit_hash='$2y$05$E9tQN13.m.AGlNYt3KXUfu1trbzM8EUCmhcQzF5IFLDYc4hy1q5sC'
# shellcheck disable=SC2016
node_hash='$2y$05$O4DSBRjHM7QHPRER9zlI/O49ahZYg6qZYEZ3UvN2Nwk0oH0R60ZFq'
printf 'buildkit:%s\nnode:%s\n' "$buildkit_hash" "$node_hash" > "$tmp/htpasswd"
chmod 644 "$tmp/htpasswd"

image="$(sed -n 's/^ *image: \(ghcr.io\/project-zot\/zot:.*\)$/\1/p' "$dir/registry.yaml")"
docker run -d --name "$name" -p 127.0.0.1::5000 \
  -v "$dir/config.json:/etc/zot/config.json:ro" -v "$tmp/htpasswd:/auth/htpasswd:ro" \
  "$image" > /dev/null
port="$(docker port "$name" 5000/tcp | head -1 | sed 's/.*://')"
base="http://127.0.0.1:$port/v2"

for _ in $(seq 1 30); do
  if [ "$(curl -s -o /dev/null -w '%{http_code}' -u buildkit:test-buildkit-password "$base/")" = 200 ]; then break; fi
  sleep 1
done

status() { curl -s -o /dev/null -w '%{http_code}' "$@"; }

printf '{}' > "$tmp/blob"
digest="sha256:$(sha256sum "$tmp/blob" | cut -d' ' -f1)"
size="$(wc -c < "$tmp/blob")"
cat > "$tmp/manifest.json" << MANIFEST
{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json",
 "config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"$digest","size":$size},
 "layers":[]}
MANIFEST

buildkit=(-u buildkit:test-buildkit-password)
node=(-u node:test-node-password)

expect "anonymous ping" "$(status "$base/")" 401
expect "wrong password" "$(status -u buildkit:wrong "$base/")" 401
expect "buildkit starts an upload" "$(status -X POST "${buildkit[@]}" "$base/check/blobs/uploads/")" 202
expect "node starts an upload" "$(status -X POST "${node[@]}" "$base/check/blobs/uploads/")" 403

location="$(curl -s -D - -o /dev/null -X POST "${buildkit[@]}" "$base/check/blobs/uploads/" | tr -d '\r' | sed -n 's/^[Ll]ocation: //p')"
case "$location" in http*) ;; *) location="http://127.0.0.1:$port$location" ;; esac
expect "buildkit pushes a blob" "$(status -X PUT "${buildkit[@]}" --data-binary @"$tmp/blob" -H 'Content-Type: application/octet-stream' "$location?digest=$digest")" 201
expect "buildkit pushes a manifest" "$(status -X PUT "${buildkit[@]}" -H 'Content-Type: application/vnd.oci.image.manifest.v1+json' --data-binary @"$tmp/manifest.json" "$base/check/manifests/one")" 201
expect "buildkit overwrites a tag" "$(status -X PUT "${buildkit[@]}" -H 'Content-Type: application/vnd.oci.image.manifest.v1+json' --data-binary @"$tmp/manifest.json" "$base/check/manifests/one")" 201
expect "node pushes a manifest" "$(status -X PUT "${node[@]}" -H 'Content-Type: application/vnd.oci.image.manifest.v1+json' --data-binary @"$tmp/manifest.json" "$base/check/manifests/two")" 403
expect "node pulls a manifest" "$(status "${node[@]}" -H 'Accept: application/vnd.oci.image.manifest.v1+json' "$base/check/manifests/one")" 200
expect "node pulls a blob" "$(status "${node[@]}" "$base/check/blobs/$digest")" 200
expect "buildkit deletes a manifest" "$(status -X DELETE "${buildkit[@]}" "$base/check/manifests/one")" 403
expect "anonymous pulls a manifest" "$(status "$base/check/manifests/one")" 401

retention="$(jq -c '.storage.retention' "$dir/config.json")"
test "$(jq -r '.delay' <<< "$retention")" = 24h || { echo "retention: untagged manifests must go after 24h" >&2; failed=1; }
test "$(jq -r '.policies[0].keepTags[0] | "\(.pulledWithin) \(.pushedWithin)"' <<< "$retention")" = "168h 168h" \
  || { echo "retention: a tag stays 168h after its last push or pull" >&2; failed=1; }

address="$(sed -n 's/^ *clusterIP: //p' "$dir/registry.yaml"):5000"
name_in_images=registry.registry.svc.cluster.local:5000
grep -q "^  \"$name_in_images\":" "$dir/registries.yaml" || { echo "registries.yaml: no mirror of $name_in_images" >&2; failed=1; }
grep -q "endpoint: \[\"http://$address\"\]" "$dir/registries.yaml" || { echo "registries.yaml: the endpoint is not $address" >&2; failed=1; }
grep -q "^  \"$address\":" "$dir/registries.yaml" || { echo "registries.yaml: no login for $address" >&2; failed=1; }
if grep -rq "$address" "$root/install" "$root/docs" --include='*.md' --include='*.yaml' --exclude=registries.yaml --exclude=registry.yaml; then
  echo "the address $address stays in registries.yaml and registry.yaml only" >&2
  failed=1
fi
grep -q 'username: node' "$dir/registries.yaml" || { echo "registries.yaml: no registry user node" >&2; failed=1; }
grep -q 'registries.yaml' "$root/infrastructure/autoscaler/worker-cloud-init.yaml" || { echo "worker-cloud-init.yaml: no registries.yaml" >&2; failed=1; }
grep -q 'registries.yaml' "$dir/server-registries.sh" || { echo "server-registries.sh: no registries.yaml" >&2; failed=1; }

policy="$(awk '/^kind: NetworkPolicy$/ { found = 1 } found' "$dir/registry.yaml")"
for rule in 'policyTypes: \[Ingress\]' 'app: buildkit' 'cidr: 10.1.0.0/24' 'cidr: 10.42.0.0/16'; do
  grep -q "$rule" <<< "$policy" || { echo "registry.yaml: the network policy has no $rule" >&2; failed=1; }
done

exit "$failed"
