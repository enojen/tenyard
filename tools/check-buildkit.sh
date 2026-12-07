#!/usr/bin/env bash
# Checks the BuildKit daemon of install/buildkit against real containers: zot with the config of
# install/registry, the registry proxy and buildkitd in one network namespace (as the two
# containers of the pod are), and buildctl as the client of a Job. buildctl has the client
# certificate and no registry password; it builds a one-line image and pushes it, so the proxy adds
# the login. A client without a certificate and one with a certificate of another CA are refused.
# The daemon runs as root here: rootless mode needs the host to allow user namespaces, and some
# hosts refuse that to a container. The cluster runs the same image rootless (buildkit.yaml).
# Then the manifests: no replicas field, the volume, the garbage collection and the network policies.
# Needs docker, curl, jq, openssl and the tools of tools/install.sh.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/install/buildkit"
bin="$root/.tools/bin"
tmp="$(mktemp -d)"
suffix="$$"
network="check-buildkit-$suffix"
containers=("check-buildkit-registry-$suffix" "check-buildkit-proxy-$suffix" "check-buildkit-daemon-$suffix")
# shellcheck disable=SC2329
cleanup() {
  docker rm -f "${containers[@]}" > /dev/null 2>&1 || true
  docker network rm "$network" > /dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT

failed=0
fail() {
  echo "$1" >&2
  failed=1
}

registry_name=registry.registry.svc.cluster.local
server_name=buildkitd.buildkit.svc.cluster.local
registry_image="$(sed -n 's/^ *image: \(ghcr.io\/project-zot\/zot:.*\)$/\1/p' "$root/install/registry/registry.yaml")"
proxy_image="$(sed -n 's/^ *image: \(nginxinc\/nginx-unprivileged:.*\)$/\1/p' "$dir/buildkit.yaml")"
daemon_image="$(sed -n 's/^ *image: \(moby\/buildkit:.*\)$/\1/p' "$dir/buildkit.yaml")"
[ -n "$proxy_image" ] && [ -n "$daemon_image" ] || { echo "buildkit.yaml: no image of the proxy or of the daemon" >&2; exit 1; }

authority() {
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$1" -keyout "$2/ca-key.pem" -out "$2/ca.pem" 2> /dev/null
}
leaf() {
  openssl req -newkey rsa:2048 -nodes -subj "/CN=$2" -keyout "$1/$2-key.pem" -out "$1/$2.csr" 2> /dev/null
  printf 'subjectAltName=DNS:%s\n' "$server_name" > "$1/$2.ext"
  openssl x509 -req -in "$1/$2.csr" -CA "$1/ca.pem" -CAkey "$1/ca-key.pem" -CAcreateserial -days 1 \
    -extfile "$1/$2.ext" -out "$1/$2.pem" 2> /dev/null
}

mkdir -p "$tmp/ca" "$tmp/other" "$tmp/context"
authority check-buildkit "$tmp/ca"
leaf "$tmp/ca" server
leaf "$tmp/ca" client
authority other "$tmp/other"
leaf "$tmp/other" client
chmod -R a+rX "$tmp"

# shellcheck disable=SC2016
printf 'buildkit:%s\n' '$2y$05$E9tQN13.m.AGlNYt3KXUfu1trbzM8EUCmhcQzF5IFLDYc4hy1q5sC' > "$tmp/htpasswd"
chmod 644 "$tmp/htpasswd"
login="$(printf 'buildkit:test-buildkit-password' | base64)"
printf 'proxy_set_header Authorization "Basic %s";\n' "$login" > "$tmp/authorization.conf"
sed "s#/etc/buildkit/tls#/certs#" "$dir/buildkitd.toml" > "$tmp/buildkitd.toml"
printf 'FROM scratch\nCOPY hello /hello\n' > "$tmp/context/Dockerfile"
echo hello > "$tmp/context/hello"

docker network create "$network" > /dev/null
docker run -d --name "${containers[0]}" --network "$network" --network-alias "$registry_name" \
  -v "$root/install/registry/config.json:/etc/zot/config.json:ro" -v "$tmp/htpasswd:/auth/htpasswd:ro" \
  "$registry_image" > /dev/null
docker run -d --name "${containers[1]}" --network "$network" --add-host "$registry_name:127.0.0.1" \
  -v "$dir/registry-proxy.conf:/etc/nginx/nginx.conf:ro" -v "$tmp/authorization.conf:/etc/nginx/login/authorization.conf:ro" \
  "$proxy_image" > /dev/null
docker run -d --name "${containers[2]}" --network "container:${containers[1]}" --privileged --user 0 --entrypoint buildkitd \
  -v "$tmp/buildkitd.toml:/etc/buildkit/buildkitd.toml:ro" \
  -v "$tmp/ca/ca.pem:/certs/ca.pem:ro" -v "$tmp/ca/server.pem:/certs/cert.pem:ro" -v "$tmp/ca/server-key.pem:/certs/key.pem:ro" \
  "$daemon_image" --config /etc/buildkit/buildkitd.toml --oci-worker-snapshotter overlayfs > /dev/null

proxy_address="$(docker inspect -f "{{(index .NetworkSettings.Networks \"$network\").IPAddress}}" "${containers[1]}")"
buildctl() {
  local certs="$1"
  shift
  docker run --rm --network "$network" --add-host "$server_name:$proxy_address" \
    -v "$certs:/certs:ro" -v "$tmp/context:/context:ro" --entrypoint buildctl "$daemon_image" \
    --addr "tcp://$server_name:1234" --tlsservername "$server_name" \
    --tlscacert /certs/ca.pem --tlscert /certs/client.pem --tlskey /certs/client-key.pem "$@"
}
build_and_push() {
  buildctl "$1" build --frontend dockerfile.v0 --local context=/context --local dockerfile=/context \
    --output "type=image,name=$registry_name:5000/check:one,push=true,registry.insecure=true"
}

ready=0
for _ in $(seq 1 60); do
  if buildctl "$tmp/ca" debug workers > /dev/null 2>&1; then ready=1; break; fi
  sleep 1
done
[ "$ready" = 1 ] || { docker logs "${containers[2]}" >&2; fail "buildkitd does not answer a client of its CA"; }

if build_and_push "$tmp/ca" > "$tmp/build.log" 2>&1; then
  tag_digest="$(docker run --rm --network "$network" curlimages/curl:8.11.1@sha256:c1fe1679c34d9784c1b0d1e5f62ac0a79fca01fb6377cdd33e90473c6f9f9a69 -s -u buildkit:test-buildkit-password \
    -H 'Accept: application/vnd.oci.image.manifest.v1+json' -o /dev/null -w '%{http_code}' \
    "http://$registry_name:5000/v2/check/manifests/one")"
  [ "$tag_digest" = 200 ] || fail "the image is not in the registry after the push (HTTP $tag_digest)"
else
  cat "$tmp/build.log" >&2
  fail "buildctl without a registry password cannot build and push"
fi

anonymous="$(docker run --rm --network "$network" curlimages/curl:8.11.1@sha256:c1fe1679c34d9784c1b0d1e5f62ac0a79fca01fb6377cdd33e90473c6f9f9a69 -s -o /dev/null -w '%{http_code}' "http://$registry_name:5000/v2/")"
[ "$anonymous" = 401 ] || fail "the registry answers an anonymous request with HTTP $anonymous, expected 401"

if buildctl "$tmp/other" debug workers > /dev/null 2>&1; then fail "buildkitd answers a client of another CA"; fi
if docker run --rm --network "$network" --add-host "$server_name:$proxy_address" --entrypoint buildctl "$daemon_image" \
  --addr "tcp://$server_name:1234" debug workers > /dev/null 2>&1; then
  fail "buildkitd answers a client with no certificate"
fi

"$bin/kustomize" build "$dir" > "$tmp/build.yaml"
if grep -q '^  replicas:' "$tmp/build.yaml"; then fail "the StatefulSet has a replicas field: Flux would put it back, and Tenport owns it"; fi
grep -q 'storage: 50Gi' "$tmp/build.yaml" || fail "the volume is not 50Gi"
grep -q 'storageClassName: hcloud-volumes' "$tmp/build.yaml" || fail "the volume is not of hcloud-volumes"
grep -q 'maxUsedSpace = "40GB"' "$dir/buildkitd.toml" || fail "the garbage collection does not keep the cache under 40GB"
grep -q 'kubernetes.io/metadata.name: tenbox' "$tmp/build.yaml" || fail "the network policy of buildkitd does not name the tenbox namespace"
if grep -q '0.0.0.0/0' "$tmp/build.yaml"; then fail "the network policy of buildkitd opens the internet"; fi
grep -q 'app: buildkit$' "$tmp/build.yaml" || fail "the pod of buildkitd has no label app: buildkit (the registry policy names it)"
grep -q 'port: 1234' "$root/install/cluster/networkpolicy.yaml" || fail "box-egress does not let a box reach buildkitd"
grep -q 'metadata.name: buildkit }' "$root/install/egress/proxy.yaml" || fail "the policy of the egress proxy does not admit the buildkit namespace"
grep -q '^http_port 3130 name=buildkit$' "$root/install/egress/squid.conf" || fail "squid.conf has no port 3130 named buildkit"
grep -q '^cache_peer_access injector deny buildkit$' "$root/install/egress/squid.conf" || fail "squid.conf sends the port buildkit to the injector"
grep -q '^never_direct allow credential !buildkit$' "$root/install/egress/squid.conf" || fail "squid.conf forces the port buildkit through the injector"
grep -q 'port: 3130 }' "$root/install/egress/proxy.yaml" || fail "the policy of the egress proxy does not admit port 3130"
awk '/kubernetes.io\/metadata.name: tenbox }/,/port: 3128/' "$root/install/egress/proxy.yaml" | grep -q 'metadata.name: buildkit }' && fail "the policy of the egress proxy admits buildkit with the tenbox namespace: tenbox would reach port 3130"
grep -q 'port: 3130, targetPort: buildkit, name: buildkit' "$root/install/egress/proxy.yaml" || fail "the Service of the egress proxy has no port buildkit (3130)"
grep -q 'proxy.egress.svc.cluster.local:3130' "$dir/buildkit.yaml" || fail "buildkitd does not use port 3130 of the egress proxy"
if grep -q 'proxy.egress.svc.cluster.local:3128' "$dir/buildkit.yaml"; then fail "buildkitd still uses port 3128 of the egress proxy"; fi
grep -A3 'name: egress' "$dir/buildkit.yaml" | grep -q 'port: 3130' || fail "the network policy of buildkitd does not allow port 3130 of the proxy"
if awk '/- name: buildkitd$/,/- name: registry-proxy$/' "$dir/buildkit.yaml" | grep -q 'capabilities:'; then fail "the buildkitd container drops capabilities: newuidmap of rootlesskit needs its file capabilities"; fi
for path in proxy_temp_path fastcgi_temp_path uwsgi_temp_path scgi_temp_path client_body_temp_path; do
  grep -q "$path /tmp/" "$dir/registry-proxy.conf" || fail "registry-proxy.conf does not put $path under /tmp: nginx runs on a read-only root filesystem"
done

exit "$failed"
