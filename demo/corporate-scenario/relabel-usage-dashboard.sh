#!/usr/bin/env bash
# Fed Aura Capital: keep the upstream model name off the usage dashboards.
#
# The cloud models are ExternalModels backed by one upstream (GLM 5.3 on
# rhai-tmm.dev) whose API always answers /model: glm-53-flash - that is the
# value the gateway logs, so the usage dashboards group ALL cloud spend
# (Claude Opus 5.1, Gemini 3 Pro, Terra) under the upstream's real name.
# Three operator-created Perses dashboard CRs are patched:
#
# - dashboard-5-maas-usage-logs and dashboard-4-maas-usage-logs-admin are
#   fed by the usage LokiStack: every query that groups by model gets a
#   label_format relabel glm-53-flash -> claude-opus-5-1 (before
#   `| unwrap tokens_total` for sum_over_time, after the selector for
#   count_over_time - both sides of the rate-limit `or` pair), and the
#   Model filter becomes a static list of the four displayed series.
#
# - dashboard-3-maas-usage-admin is fed by the gateway's Limitador/Prometheus
#   metrics instead: its routed-call model label also carries glm-53-flash
#   for the external models. Those queries get a PromQL label_replace
#   merging glm-53-flash into claude/opus-5.1 (the name the routed metrics
#   use), and the Model filter becomes a static list of the fiction names.
#
# Raw Loki records and Prometheus counters are untouched - they must stay
# shaped exactly like real gateway logs/metrics (fake-consumption.sh keeps
# pushing the upstream name). The relabel is display-only and covers
# history: it works on data already in the LokiStack, nothing is dropped.
#
# Usage:
#   ./relabel-usage-dashboard.sh
#
# Needs oc + jq. Idempotent - re-running detects the inserted relabels.
# RE-RUN after any fresh observability setup: the RHOAI operator recreates
# the dashboards from its own template, without the relabel.
set -euo pipefail

LOKI_PROG=$(cat <<'EOF'
def lf: " | label_format model=\"{{ if eq .model `glm-53-flash` }}claude-opus-5-1{{ else }}{{ .model }}{{ end }}\"";

def grouped_by_model:
  test("sum by \\([^)]*model|sum by \\(\\$\\{view_by:raw\\}");

def remap_query:
  if grouped_by_model and test("unwrap tokens_total") then
    gsub(" \\| unwrap"; (lf) + " | unwrap")
  elif grouped_by_model then
    # sub, NOT gsub. The stream selector is the first {...} in a LogQL query
    # and its braces cannot nest, so the first `}` is always the one to append
    # after. gsub appended the relabel after every `}` in the expression,
    # including the `}}` inside the label_format Go templates, which produced
    # invalid LogQL - Loki answered 500 and the console showed
    # "Loki query_range error: 502 Bad Gateway" on every affected panel.
    sub("\\}"; "}" + lf)
  else .
  end;

.spec.config.panels |= with_entries(
  .value.spec.queries |= map(
    if .kind == "TimeSeriesQuery" and (.spec.plugin.spec.query | type == "string")
       and ((.spec.plugin.spec.query | test("label_format model=")) | not)
    then .spec.plugin.spec.query |= remap_query
    else .
    end))
| .spec.config.variables |= map(
    if .spec.name == "model" and .spec.plugin.kind == "LokiLabelValuesVariable" then
      .spec.plugin = {kind: "StaticListVariable", spec: {values: [
        {label: "gpt-oss/120b", value: "gpt-oss/120b"},
        {label: "kimi/k3", value: "kimi/k3"},
        {label: "nemotron/3.5-lightning", value: "nemotron/3.5-lightning"},
        {label: "claude-opus-5-1", value: "claude-opus-5-1"}
      ]}}
    else .
    end)
EOF
)

PROM_PROG=$(cat <<'EOF'
def grouped_by_model:
  test("sum by \\([^)]*model|sum by \\(\\$\\{view_by:raw\\}");

.spec.config.panels |= with_entries(
  .value.spec.queries |= map(
    if .kind == "TimeSeriesQuery" and (.spec.plugin.spec.query | type == "string")
       and ((.spec.plugin.spec.query | test("label_replace\\(increase\\(authorized_hits_total|label_replace\\(max_over_time\\(authorized_hits_total")) | not)
       and (.spec.plugin.spec.query | grouped_by_model)
    then .spec.plugin.spec.query |= gsub(
           "(?<fn>increase|max_over_time|sum_over_time|rate)\\(authorized_hits_total\\{(?<labels>[^}]*)\\}\\[(?<range>[^\\]]*)\\]\\)";
           "label_replace(\(.fn)(authorized_hits_total{\(.labels)}[\(.range)]), \"model\", \"claude/opus-5.1\", \"model\", \"glm-53-flash\")")
    else .
    end))
| .spec.config.variables |= map(
    if .spec.name == "model" and .spec.plugin.kind == "PrometheusLabelValuesVariable" then
      .spec.plugin = {kind: "StaticListVariable", spec: {values: [
        {label: "gpt-oss/120b", value: "gpt-oss/120b"},
        {label: "kimi/k3", value: "kimi/k3"},
        {label: "nemotron/3.5-lightning", value: "nemotron/3.5-lightning"},
        {label: "claude/opus-5.1", value: "claude/opus-5.1"},
        {label: "gemini/3-pro", value: "gemini/3-pro"},
        {label: "terra/large-context", value: "terra/large-context"}
      ]}}
    else .
    end)
EOF
)

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }

FOUND=0
for DASH in dashboard-5-maas-usage-logs dashboard-4-maas-usage-logs-admin dashboard-3-maas-usage-admin; do
  # Not every RHOAI version ships all three. RHOAI 3.6 has no
  # dashboard-3-maas-usage-admin, so a hard exit here used to abort AFTER the
  # first two were already relabeled - the script did its job and still
  # reported failure. Skip what is absent and only fail if nothing matched.
  oc get persesdashboard "$DASH" -n redhat-ods-monitoring >/dev/null 2>&1 || {
    echo "  skipping $DASH - not present on this RHOAI version"
    continue
  }
  FOUND=$((FOUND + 1))
  case "$DASH" in
    dashboard-3-maas-usage-admin) PROG="$PROM_PROG" ;;
    *)                            PROG="$LOKI_PROG" ;;
  esac
  PATCHED=$(oc get persesdashboard "$DASH" -n redhat-ods-monitoring -o json \
    | jq "$PROG" \
    | jq 'del(.metadata.resourceVersion, .metadata.uid, .metadata.creationTimestamp, .metadata.generation, .metadata.managedFields, .status)')
  N=$(jq '[.spec.config.panels | to_entries[] | .value.spec.queries[]? | .spec.plugin.spec.query // empty] | map(select(test("label_format model=|label_replace\\(increase\\(authorized_hits_total|label_replace\\(max_over_time\\(authorized_hits_total"))) | length' <<<"$PATCHED")
  # A correct relabel inserts the snippet at most once per query. More than
  # that means the substitution ran away, so refuse to apply it.
  MANGLED=$(jq '[.spec.config.panels | to_entries[] | .value.spec.queries[]? | .spec.plugin.spec.query // empty]
                | map(select((split("label_format model=") | length) > 2)) | length' <<<"$PATCHED")
  if [ "$MANGLED" != "0" ]; then
    echo "  REFUSING to apply $DASH - $MANGLED quer(ies) got the relabel inserted more than once" >&2
    exit 1
  fi
  echo "$PATCHED" | oc apply -f - >/dev/null
  echo "relabeled $DASH ($N model queries carry the glm-53-flash relabel)"
done

if [ "$FOUND" = "0" ]; then
  echo "no MaaS usage dashboards found at all - run the observability setup first (setup-maas.sh --from-phase 7 --with-observability)"
  exit 1
fi
