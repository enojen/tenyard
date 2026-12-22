#!/usr/bin/env bash
# Checks the box image of box/: buildctl comes from the image of buildkitd (same tag and digest as
# apps/buildkit), the workflow never pushes :latest nor pushes on a PR, then builds the image
# and runs it: the user tenbox, no gh, no sudo, no boot script, and the commands the Jobs use.
# Needs docker and TENBOX_REF (the full sha of the Tenbox commit in the image); BOX_IMAGE names the
# built image (default box-check).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
dockerfile="$root/box/Dockerfile"
workflow="$root/.github/workflows/box.yml"
image="${BOX_IMAGE:-box-check}"
: "${TENBOX_REF:?TENBOX_REF is the full sha of the Tenbox commit in the image}"

failed=0
fail() {
  echo "$1" >&2
  failed=1
}

buildkit_image="$(sed -n 's/^ *image: \(moby\/buildkit:.*\)$/\1/p' "$root/apps/buildkit/buildkit.yaml")"
[ -n "$buildkit_image" ] || { echo "buildkit.yaml: no image of the daemon" >&2; exit 1; }
grep -qx "FROM $buildkit_image AS buildkit" "$dockerfile" || fail "box/Dockerfile does not take buildctl from $buildkit_image, the image of buildkitd"
grep -qE '^FROM ubuntu:24.04@sha256:[0-9a-f]{64}$' "$dockerfile" || fail "box/Dockerfile does not pin the base image by tag and digest"
grep -q 'COPY --from=buildkit /usr/bin/buildctl ' "$dockerfile" || fail "box/Dockerfile does not copy buildctl from the buildkit stage"
if grep -q ':latest' "$workflow"; then fail "the box workflow names :latest: the tag is immutable"; fi
if grep -q 'docker push' "$workflow" && ! grep -q "github.ref == 'refs/heads/main'" "$workflow"; then fail "the box workflow pushes without checking that the ref is main"; fi

docker build "$root/box" --build-arg "TENBOX_REF=$TENBOX_REF" -t "$image" --quiet > /dev/null
run() { docker run --rm --entrypoint sh "$image" -c "$1"; }

[ "$(run 'id -u')" = 1000 ] || fail "the image does not run as uid 1000"
[ "$(run 'id -un')" = tenbox ] || fail "the image does not run as the user tenbox"
if run 'command -v gh || command -v sudo || command -v tenbox-boot' > /dev/null 2>&1; then fail "the image has gh, sudo or a boot script"; fi
run 'bunx --version' > /dev/null 2>&1 || fail "bunx fails in the image"
[[ "$(run 'java --version')" == *Temurin-25* ]] || fail "the image has no Temurin JDK 25"
run 'javac --version' > /dev/null 2>&1 || fail "javac fails in the image"
for tool in rustup cargo rustfmt cc; do
  run "$tool --version" > /dev/null 2>&1 || fail "$tool fails in the image"
done
run 'cargo fmt --version && cargo clippy --version' > /dev/null 2>&1 || fail "cargo has no rustfmt or clippy in the image"
# shellcheck disable=SC2016
run 'touch "$CARGO_HOME/w" "$RUSTUP_HOME/w" && rm "$CARGO_HOME/w" "$RUSTUP_HOME/w"' > /dev/null 2>&1 || fail "the cargo home or the rustup home is not writable by the user tenbox"
run 'tenbox help' > /dev/null 2>&1 || fail "tenbox help fails in the image"
[[ "$(run 'claude plugin list')" == *tenbox@tenbox* ]] || fail "claude in the image does not list the tenbox plugin"
[ "$(run 'jq -r .tenbox.ref /etc/tenbox-image.json')" = "$TENBOX_REF" ] || fail "/etc/tenbox-image.json does not hold the Tenbox ref"
for tool in bun node claude buildctl java rust; do
  [ "$(run "jq -r .$tool /etc/tenbox-image.json")" != null ] || fail "/etc/tenbox-image.json has no version of $tool"
done
# shellcheck disable=SC2016
[ "$(run 'echo "$DISABLE_AUTOUPDATER"')" = 1 ] || fail "DISABLE_AUTOUPDATER is not 1"

exit "$failed"
