#!/usr/bin/env bash
# Validate and unit-test the Prometheus SLO rules without a cluster:
#   1. extract recording/alerting rule files from the Helm values file
#   2. promtool check rules   (syntax, PromQL)
#   3. promtool test rules    (tests/monitoring/slo-rules.test.yaml)
# promtool runs from the Prometheus image unless installed locally.
source "$(dirname "$0")/lib.sh"

PROMETHEUS_IMAGE=prom/prometheus:v3.5.0@sha256:63805ebb8d2b3920190daf1cb14a60871b16fd38bed42b857a3182bc621f4996
out="$ROOT/.local/rules"
rm -rf "$out"
mkdir -p "$out"

uv run --quiet python - "$ROOT/infrastructure/monitoring/prometheus-slo-values.yaml" "$out" <<'PY'
import sys, pathlib, yaml
values = yaml.safe_load(open(sys.argv[1]))
for name, body in values["serverFiles"].items():
    pathlib.Path(sys.argv[2], name).write_text(yaml.safe_dump(body, sort_keys=False))
PY
cp "$ROOT/tests/monitoring/slo-rules.test.yaml" "$out/"

if command -v promtool >/dev/null 2>&1; then
  promtool_cmd=(promtool)
  cd "$out"
else
  require_cmd docker
  promtool_cmd=(docker run --rm -v "$out:/rules:ro" -w /rules --entrypoint promtool "$PROMETHEUS_IMAGE")
fi
"${promtool_cmd[@]}" check rules recording_rules.yml alerting_rules.yml
ok "promtool check rules"
"${promtool_cmd[@]}" test rules slo-rules.test.yaml
ok "promtool test rules (tests/monitoring/slo-rules.test.yaml)"
