#!/usr/bin/env bash
# Runs the alert rule of Grafana (install/monitoring/grafana/alerting.yaml) against the fake metric
# series of alerting.test.yaml with promtool: the expression and the `for` time are read out of the
# provisioning file, so the test checks the rule that Grafana runs. No service starts. Run
# tools/install.sh first.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/install/monitoring/grafana"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

expression="$(sed -n "s/^ *expr: '\(.*\)'$/\1/p" "$dir/alerting.yaml")"
wait_time="$(sed -n 's/^ *for: \(.*\)$/\1/p' "$dir/alerting.yaml")"
if [ -z "$expression" ] || [ -z "$wait_time" ]; then
  echo "alerting.yaml: no single-line expr or no for time" >&2
  exit 1
fi

cat > "$tmp/rules.yaml" << RULES
groups:
  - name: box
    rules:
      - alert: BoxProcessesScrapeStopped
        expr: '$expression'
        for: $wait_time
RULES
cp "$dir/alerting.test.yaml" "$tmp/alerting.test.yaml"
"$root/.tools/bin/promtool" test rules "$tmp/alerting.test.yaml"
