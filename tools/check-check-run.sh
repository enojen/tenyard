#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/run/check-run.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

stubs="$tmp/stubs"
mkdir -p "$stubs"
for name in git buildctl tenbox sleep; do
  cat > "$stubs/$name" << 'EOF'
#!/usr/bin/env bash
echo "$(basename "$0") $*" >> "$CASE_DIR/calls"
[ "$(basename "$0")" != tenbox ] || echo "$PWD" >> "$CASE_DIR/tenbox-directories"
failures="$CASE_DIR/clone-failures"
case "$(basename "$0") $*" in
  "git "*" fetch "*)
    [ -s "$failures" ] || { touch "$HOME/repo/tenbox.yaml"; exit 0; }
    remaining="$(cat "$failures")"
    [ "$remaining" -gt 0 ] || { touch "$HOME/repo/tenbox.yaml"; exit 0; }
    echo $((remaining - 1)) > "$failures"
    echo "fatal: unable to access the repository" >&2
    exit 128
    ;;
  "buildctl "*" build "*) [ ! -e "$CASE_DIR/build-fails" ] || { echo "build log: no such file"; exit 1; } ;;
esac
EOF
  chmod +x "$stubs/$name"
done
cat > "$stubs/curl" << 'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$CASE_DIR/calls"
cat > "$CASE_DIR/event.json"
EOF
chmod +x "$stubs/curl"
printf 'injector ca\n' > "$tmp/injector-ca.crt"

failed=0
fail() {
  echo "FAIL $case_name: $1" >&2
  failed=1
}

event() { jq -r "$1" "$CASE_DIR/event.json"; }
called() { grep -c -- "$1" "$CASE_DIR/calls" || true; }

expect_event_without_next() {
  local ok="$1" summary="$2"
  [ "$(event '.[0].ok')" = "$ok" ] || fail "ok is $(event '.[0].ok'), want $ok"
  [[ "$(event '.[0].summary')" == *"$summary"* ]] || fail "summary is '$(event '.[0].summary')', want '$summary'"
}

expect_event() {
  local ok="$1" summary="$2"
  [ "$(event '.[0].type')" = check.finished ] || fail "type is $(event '.[0].type')"
  [ "$(event '.[0].ok')" = "$ok" ] || fail "ok is $(event '.[0].ok'), want $ok"
  [[ "$(event '.[0].summary')" == *"$summary"* ]] || fail "summary is '$(event '.[0].summary')', want '$summary'"
  [ "$(event '[.[0].project, .[0].task, .[0].sha, .[0].tier] | join(" ")')" = "p1 TEN-1 abc123 full" ] || fail "fields are wrong: $(event '.[0]')"
  [ "$(called 'tenbox next TEN-1')" = 1 ] || fail "tenbox next did not run once"
  [ "$(cat "$CASE_DIR/tenbox-directories")" = "$CASE_DIR/home/repo" ] || fail "tenbox next ran in $(cat "$CASE_DIR/tenbox-directories"), want the clone"
}

# shellcheck disable=SC2016
run_case() {
  case_name="$1"
  shift
  CASE_DIR="$tmp/$case_name"
  mkdir -p "$CASE_DIR/home"
  export CASE_DIR
  if ! env -i PATH="$stubs:$PATH" HOME="$CASE_DIR/home" CASE_DIR="$CASE_DIR" \
    TENBOX_CLONE_TOKEN=tbxph_test TENBOX_INJECTOR_CA="$tmp/injector-ca.crt" \
    TENBOX_TASK=TEN-1 TENBOX_PROJECT=demo TENBOX_PROJECT_ID=p1 TENBOX_REPO=https://github.com/owner/demo.git TENBOX_SHA=abc123 \
    TENBOX_SETUP='echo setup >> "$CASE_DIR/order"' \
    TENBOX_CHECKS=$'unit=echo unit >> "$CASE_DIR/order"\nlint=echo lint >> "$CASE_DIR/order"' \
    TENBOX_BUILD_IMAGE=yes TENPORT_URL=http://tenport.test TENPORT_TOKEN=run-token \
    "$@" bash "$script" > "$CASE_DIR/log" 2>&1; then
    fail "the script exited with an error: $(tail -5 "$CASE_DIR/log")"
  fi
}

run_case green
expect_event true "all 2 check(s) pass"
[ "$(event '.[0] | has("output")')" = false ] || fail "a green run sends output"
[[ "$(event '.[0].summary')" == *"registry.registry.svc.cluster.local:5000/demo:abc123"* ]] || fail "summary has no image"
[ "$(tr '\n' ' ' < "$CASE_DIR/order")" = "setup unit lint " ] || fail "order is $(tr '\n' ' ' < "$CASE_DIR/order")"
grep -q "buildctl --addr tcp://buildkitd.buildkit.svc.cluster.local:1234" "$CASE_DIR/calls" || fail "buildctl has no daemon address"
for arg in HTTPS_PROXY HTTP_PROXY https_proxy http_proxy; do
  grep -q "build-arg:$arg=http://proxy.egress.svc.cluster.local:3130" "$CASE_DIR/calls" || fail "no build arg $arg of port 3130"
done
grep -q "name=registry.registry.svc.cluster.local:5000/demo:abc123,push=true" "$CASE_DIR/calls" || fail "no push of the image"
grep -q "Authorization: Bearer run-token" "$CASE_DIR/calls" || fail "no run token"
grep -q "http://tenport.test/events" "$CASE_DIR/calls" || fail "no post to /events"
grep -q "fetch --quiet --depth 1 https://x-access-token:tbxph_test@github.com/owner/demo.git abc123" "$CASE_DIR/calls" || fail "no fetch of the sha"

run_case red-check TENBOX_CHECKS=$'unit=exit 3\nlint=echo lint >> "$CASE_DIR/order"'
expect_event false "unit failed"
[ "$(tr '\n' ' ' < "$CASE_DIR/order")" = "setup lint " ] || fail "lint did not run after a red unit: $(cat "$CASE_DIR/order")"
[ "$(called 'buildctl.* build ')" = 0 ] || fail "an image was built after a red check"
run_case red-check-output TENBOX_CHECKS=$'unit=seq 1 300; echo "assertion failed: want 1" >&2; exit 3\nlint=echo lint ok'
expect_event false "unit failed"
output="$(event '.[0].output')"
[[ "$output" == "check unit: exit 3"* ]] || fail "output does not start with the exit line: ${output:0:60}"
[[ "$output" == *"assertion failed: want 1"* ]] || fail "output has no stderr of the check"
[ "$(grep -c '^[0-9]*$' <<< "$output")" = 199 ] || fail "output does not hold the last 200 lines"
[[ "$output" != *"lint ok"* ]] || fail "output has a green check"
grep -q "assertion failed: want 1" "$CASE_DIR/log" || fail "the pod log lost the output of the check"

run_case red-two-checks TENBOX_CHECKS=$'unit=echo unit broke; exit 3\nlint=echo lint broke; exit 4'
output="$(event '.[0].output')"
[[ "$output" == *"check unit: exit 3"*"unit broke"*"check lint: exit 4"*"lint broke"* ]] || fail "output lacks a failed check: $output"

run_case red-check-huge TENBOX_CHECKS=$'unit=head -c 100000 /dev/zero | tr "\\0" "x" | fold -w 100; echo END; exit 1'
output="$(event '.[0].output')"
[ "${#output}" -le 32768 ] || fail "output has ${#output} bytes, want at most 32768"
[[ "$output" == *END* ]] || fail "output lost its end"

CASE_DIR="$tmp/clone-never-works"
mkdir -p "$CASE_DIR"
echo 100 > "$CASE_DIR/clone-failures"
run_case clone-never-works
expect_event_without_next false "clone of https://github.com/owner/demo.git at abc123 failed"
[[ "$(event '.[0].output')" == *"fatal: unable to access the repository"* ]] || fail "clone output is '$(event '.[0].output')'"
[ "$(called 'tenbox next')" = 0 ] || fail "tenbox next ran without a clone"
grep -q "tenbox next cannot run: no clone with tenbox.yaml" "$CASE_DIR/log" || fail "the log does not say that tenbox next cannot run"
[ "$(called 'sleep')" -ge 5 ] || fail "the clone did not retry"
[ ! -e "$CASE_DIR/order" ] || fail "setup ran without a clone"

CASE_DIR="$tmp/clone-third-try"
mkdir -p "$CASE_DIR"
echo 2 > "$CASE_DIR/clone-failures"
run_case clone-third-try
expect_event true "all 2 check(s) pass"
[ "$(called ' fetch ')" = 3 ] || fail "fetch ran $(called ' fetch ') times, want 3"

run_case red-setup TENBOX_SETUP='exit 7'
expect_event false "setup failed with exit 7"
[ ! -e "$CASE_DIR/order" ] || fail "a check ran after a failed setup"
run_case red-setup-output TENBOX_SETUP='echo "install broke" >&2; exit 7'
[[ "$(event '.[0].output')" == *"install broke"* ]] || fail "setup output is '$(event '.[0].output')'"

CASE_DIR="$tmp/red-build"
mkdir -p "$CASE_DIR"
: > "$CASE_DIR/build-fails"
run_case red-build
expect_event false "image build failed"
[[ "$(event '.[0].output')" == *"build log: no such file"* ]] || fail "build output is '$(event '.[0].output')'"

run_case no-image TENBOX_BUILD_IMAGE=no
expect_event true "all 2 check(s) pass"
[ "$(called 'buildctl')" = 0 ] || fail "buildctl ran for a run that wants no image"

run_case with-git-identity TENBOX_GIT_NAME="Ada Lovelace" TENBOX_GIT_EMAIL=ada@example.test
expect_event true "all 2 check(s) pass"
line_of() { grep -n -- "$1" "$CASE_DIR/calls" | head -1 | cut -d: -f1 || true; }
name_line="$(line_of 'git config --global user.name Ada Lovelace')"
email_line="$(line_of 'git config --global user.email ada@example.test')"
next_line="$(line_of 'tenbox next TEN-1')"
[ -n "$name_line" ] || fail "the git name is not set"
[ -n "$email_line" ] || fail "the git email is not set"
[ "${name_line:-999}" -lt "$next_line" ] || fail "the git name is not set before tenbox next"
[ "${email_line:-999}" -lt "$next_line" ] || fail "the git email is not set before tenbox next"

run_case without-git-identity
expect_event true "all 2 check(s) pass"
[ "$(called 'git config --global user')" = 0 ] || fail "a git identity was set without values"
grep -q "tenbox next has no git identity" "$CASE_DIR/log" || fail "the log does not say that tenbox next has no git identity"

run_case with-git-name-only TENBOX_GIT_NAME="Ada Lovelace"
[ "$(called 'git config --global user')" = 0 ] || fail "a git identity was set from the name alone"
grep -q "tenbox next has no git identity" "$CASE_DIR/log" || fail "the log does not say that tenbox next has no git identity for a name alone"

run_case clone-token-unset-before-checks TENBOX_CHECKS="env > \"\$CASE_DIR/check-env\""
grep -q '^TENBOX_CLONE_TOKEN=' "$CASE_DIR/check-env" && fail "a check sees TENBOX_CLONE_TOKEN"

run_case twice-first
first="$(event '.[0] | del(.id, .at)')"
run_case twice-first
[ "$(event '.[0] | del(.id, .at)')" = "$first" ] || fail "a second run gave another result"

template="$(cd "$(dirname "$0")/.." && pwd)/run/check-run.yaml"
policy="$(cd "$(dirname "$0")/.." && pwd)/clusters/tenyard/cluster/networkpolicy.yaml"
grep -q 'runAsUser: 1000$' "$template" || fail "the check run does not run as uid 1000, the user tenbox of the box image"
grep -q 'name: TENBOX_GIT_NAME, value: "__GIT_NAME__"' "$template" || fail "the check run has no TENBOX_GIT_NAME from __GIT_NAME__"
grep -q 'name: TENBOX_GIT_EMAIL, value: "__GIT_EMAIL__"' "$template" || fail "the check run has no TENBOX_GIT_EMAIL from __GIT_EMAIL__"
grep -q 'GITHUB_TOKEN' "$template" && fail "the check run has the GitHub write placeholder"
grep -q 'name: TENBOX_CLONE_TOKEN' "$template" || fail "the check run has no TENBOX_CLONE_TOKEN"
grep -q 'fsGroup: 1000,' "$template" || fail "the home of the check run is not given to gid 1000"
grep -q 'metadata.name: tenport }' "$policy" || fail "box-egress does not let a box reach Tenport"
grep -q 'port: 8080 }' "$policy" || fail "box-egress does not open port 8080 of Tenport"

tenport_manifest="$(cd "$(dirname "$0")/.." && pwd)/apps/tenport/tenport.yaml"
job_name="$(sed -n 's/^  name: \(check-run-__NAME__-__RUN__\)$/\1/p' "$template")"
[ -n "$job_name" ] || fail "the Job of the check run has no name"
secret_names="$(grep -oE '(secretKeyRef: \{ name|secretName): [^,} ]+' "$template" | sed 's/.*: //' | grep -E '__NAME__' || true)"
for secret_name in $secret_names; do
  [[ "$secret_name" == "$job_name"-* ]] || fail "the Secret $secret_name does not start with the Job name $job_name"
done
grep -qE 'name: TENPORT_BOX_IMAGE, value: ghcr\.io/[^ ]+:[^ @]+@sha256:[0-9a-f]{64} \}' "$tenport_manifest" || fail "TENPORT_BOX_IMAGE is missing or not pinned by tag and digest in tenport.yaml"

scale_role="$(awk '/^---$/ {keep = 0} /^metadata: \{ name: tenport-buildkitd-scale, namespace: buildkit \}/ {keep = 1} keep' "$tenport_manifest")"
[ -n "$scale_role" ] || fail "tenport.yaml has no Role tenport-buildkitd-scale in the namespace buildkit"
grep -q 'resources: \[statefulsets/scale\]' <<< "$scale_role" || fail "the Role does not name statefulsets/scale"
grep -q 'resourceNames: \[buildkitd\]' <<< "$scale_role" || fail "the Role does not name buildkitd"
grep -q 'verbs: \[get, patch\]' <<< "$scale_role" || fail "the Role is not limited to get and patch"
[ "$(grep -c 'resources:' <<< "$scale_role")" = 1 ] || fail "the Role has more than one rule"
grep -q 'name: tenport-buildkitd-scale, namespace: buildkit }' <<< "$(grep -A3 'kind: RoleBinding' "$tenport_manifest" | grep -B1 -A2 buildkitd-scale)" || fail "no RoleBinding tenport-buildkitd-scale"
grep -q 'seq 1 150' "$script" || fail "the check run does not wait 5 minutes for the daemon"

exit "$failed"
