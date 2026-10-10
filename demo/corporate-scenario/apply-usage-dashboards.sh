#!/usr/bin/env bash
# Fed Aura Capital: usage dashboards that go beyond the operator's basics.
#
# Three PersesDashboard CRs applied directly (NOT controller-owned - the RHOAI
# operator only reconciles its own dashboard-*/maas-* names, so these survive
# a maas Config reconcile). THREE console gotchas, all verified live
# (cluster-z4rgm, 2026-10-05, RHOAI 3.5 console):
#
# 1. CR names MUST start with "dashboard-" - the RHOAI console's
#    observability plugin filters dashboards with
#    `name.startsWith("dashboard-")` before rendering the picker; anything
#    else is invisible in Observe & monitor > Dashboard (and its deep link
#    falls back to the first dashboard). Hence the -admin names (gotcha 4).
#
# 2. The datasource MUST be usage-logs-all (the "All usage (logs)" proxy).
#    usage-logs-multi-tenancy is the PER-USER view: its tenancy proxy filters
#    queries to the console user's identity, so an admin sees only their own
#    records - zeros for everything the demo users did. The operator's own
#    dashboard-4 (admin) uses usage-logs-all; dashboard-5 (personal) uses
#    the multi-tenancy one.
#
# 3. In the layout items the y key MUST be quoted ("y": 0). YAML 1.1 parses
#    the unquoted key `y` as the boolean true, so the CR stores "true": 0 and
#    the panels lose their y coordinate - the grid renders only some panels.
#
# 4. The -admin suffix on all three CR names HIDES the tabs from non-admin
#    console users. The dashboard list is NOT k8s RBAC - the frontend fetches
#    via the /perses/api fastify proxy with the user token and the only
#    user-dependent gates are name-based (odh-dashboard
#    packages/observability/src/utils/dashboardUtils.ts): dashboards whose CR
#    name ends in "-admin" are hidden from users failing a
#    SelfSubjectAccessReview on 'get prometheuses/api k8s -n
#    openshift-monitoring' (cluster-monitoring-view). Display names unchanged.
#
# Known console limitation (not ours): Table panels do not render in the
# RHOAI console - its Perses build ships no Table plugin, so the operator's
# own dashboard-5 table is dropped the same way. The detail tables here are
# last in the layout (below the fold) and valid for Perses proper.
#
# - dashboard-fedaura-usage-division-admin: token burn, request volume, model mix and a full
#   detail table per DIVISION. Loki usage records carry no division label, so
#   every division-grouped query derives one from the 1:1 subscription mapping
#   with a LogQL label_format Go template (backtick strings REQUIRED - the
#   observatorium tenancy layer re-parses every query and chokes on plain
#   double-quoted template values; label_format cannot sit after `| unwrap`).
#
# - dashboard-fedaura-usage-user-admin: token burn and model mix per USER plus a detail table
#   (tokens, prompt/completion split, requests, rate-limited, models used).
#
# - dashboard-fedaura-usage-cost-admin: estimated DOLLARS - a stats row (total,
#   run rate, requests, avg cost/request), by division, by model and by user.
#   Tokens priced with MaaSSubscription billingRate.perToken via the
#   `* <perM> / 1000000` form (perM = perToken x 1000000) - the gateway's LogQL
#   parser collapses floats with MORE than 6 decimal places to 0, so the raw
#   perToken is never inlined. The multipliers in BOTH cost dashboards' queries
#   are regenerated at apply time from the LIVE subscriptions (pricing step
#   below), so changing demo/corporate-scenario/manifests/subscriptions.yaml is
#   enough; the committed literals are the decided demo rates. Per-model cost
#   prices the upstream glm-53-flash label - all cloud traffic collapses into it
#   (claude/gemini/terra are ExternalModels sharing one upstream), so those
#   lines display under the relabel at the upstream rate until the model-label
#   source lands.
#
# Every query was verified against the live tenancy parser (2026-10-05,
# cluster-z4rgm): 6 division series, glm-53-flash remapped to claude-opus-5-1
# in the model-mix panels (same display fiction as relabel-usage-dashboard.sh
# - raw records keep the upstream name). Known caveat, same as the relabeled
# operator dashboards: filtering by a specific model excludes the glm-labeled
# cloud records (the relabel runs after the filter) - the merged
# claude-opus-5-1 series only shows under the "All" filter.
#
# Org-scale display factor (FEDAURA_USAGE_SCALE, default 1 = off): multiplies
# every panel query's OUTPUT so the 8 on-camera demo users read as the
# 80,000-employee org (9500 = 76,000/8 - each demo user samples their
# division). The numbers are query-time computations over the log records;
# the STREAM count drives the query cost, not the number size, so a scale
# factor is free: same ~48 streams, panels still render in ~1s. (A real
# 76k-user backfill is what 504'd the console BFF and starved minio/querier
# in the 2026-10-06 org-scale experiment.) The usage caps are PER-USER, so
# division panels reading as the sum of all users in a division is expected
# and stays coherent: 136K x 9500 = 1.3B tokens/h / 8,000 users = 162K
# tokens/user/h, well under the 1.25M/h per-model caps - no CR changes.
# avgTokensPerRequest and avgCostPerRequest are never wrapped (both operands
# scale; the raw formula already equals the ratio of the scaled stats). Baked into temp
# copies at apply time - the committed YAMLs stay raw. Revert by re-running
# without the env.
#
# Usage:
#   ./apply-usage-dashboards.sh            # apply all three
#   DRY_RUN=1 ./apply-usage-dashboards.sh  # print the live rate map + the
#                                          # regenerated temp copies; apply nothing
#   FEDAURA_USAGE_SCALE=9500 ./apply-usage-dashboards.sh  # x9500 display factor:
#                                          # the 8 demo users read as the 80k org
#
# Needs oc + jq + python3 (PyYAML). Idempotent. RE-RUN after a fresh
# dashboard CRs survive, but re-applying is harmless; the three operator
# dashboards are re-relabeled by relabel-usage-dashboard.sh.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
DASH_DIR="$HERE/dashboards"

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }

oc get crd persesdashboards.perses.dev >/dev/null 2>&1 || {
  echo "no persesdashboards CRD - run the observability setup first:"
  echo "  ./scripts/setup-maas.sh --from-phase 7 --with-observability"
  exit 1
}
oc get lokistack usage -n redhat-ods-monitoring >/dev/null 2>&1 || {
  echo "no 'usage' LokiStack - run the observability setup first"
  exit 1
}

# The maas-controller creates the usage-logs-all PersesDatasource but never its
# credential secret - without it every panel query fails auth (403). Create the
# missing legacy SA-token secret, same shape the operator uses for the
# cluster-prometheus datasource. Idempotent. NOTE: the SA carries cluster-admin
# because the gateway's OPA denied a view-scoped SA even with matching grants
# (verified live on z4rgm 2026-10-05) - tighten if the gateway's RBAC path is fixed.
if [ "${DRY_RUN:-0}" = 1 ]; then
  echo "DRY_RUN=1: read-only - no secret/CR writes (a real run creates usage-logs-all-secret if missing)"
elif ! oc get secret usage-logs-all-secret -n redhat-ods-monitoring >/dev/null 2>&1; then
  echo "Creating missing usage-logs-all datasource credential..."
  oc create sa usage-logs-querier -n redhat-ods-monitoring --dry-run=client -o yaml | oc apply -f -
  oc create clusterrolebinding usage-logs-querier-admin --clusterrole=cluster-admin \
    --serviceaccount=redhat-ods-monitoring:usage-logs-querier --dry-run=client -o yaml | oc apply -f -
  cat <<'EOF' | oc apply -f -
apiVersion: v1
kind: Secret
metadata:
  name: usage-logs-all-secret
  namespace: redhat-ods-monitoring
  annotations:
    kubernetes.io/service-account.name: usage-logs-querier
type: kubernetes.io/service-account-token
EOF
  sleep 4
fi

# ---- Estimated-cost pricing: regenerate the per-branch rate multipliers ----
# The cost panels price tokens with MaaSSubscription billingRate.perToken
# (dollars = tokens x perToken). The usage gateway's LogQL parser collapses
# float literals with MORE than 6 decimal places to 0, so the raw perToken is
# never inlined as a float: each branch's multiplier is `* <perM> / 1000000`
# with perM = perToken x 1000000 (perToken "0.000003" -> perM 3.0). The
# multipliers are REGENERATED here from the LIVE subscriptions, so changing
# demo/corporate-scenario/manifests/subscriptions.yaml is enough.
# modelRef name -> served usage-record label, mirroring run-demo.sh :23-25:
# the cloud trio (claude-opus-5-1, gemini-3-pro, terra-large-context) are
# ExternalModels that all collapse into the one glm-53-flash upstream slug.
# The committed dashboard files are NEVER rewritten - multipliers are
# regenerated in temp copies that only the apply step consumes.
DIV_APPLY="$DASH_DIR/fedaura-usage-division.yaml"
COST_APPLY="$DASH_DIR/fedaura-usage-cost.yaml"
USER_APPLY="$DASH_DIR/fedaura-usage-user.yaml"
PRICING_RATE_JSON=""; PRICING_COST_TMP=""; PRICING_DIV_TMP=""
SCALE_DIV_TMP=""; SCALE_COST_TMP=""; SCALE_USER_TMP=""
# One EXIT trap cleans every temp copy (DRY_RUN leaves them for inspection).
if [ "${DRY_RUN:-0}" != 1 ]; then
  trap 'rm -f "$PRICING_RATE_JSON" "$PRICING_COST_TMP" "$PRICING_DIV_TMP" "$SCALE_DIV_TMP" "$SCALE_COST_TMP" "$SCALE_USER_TMP"' EXIT
fi
if ! oc get maassubscription -n models-as-a-service -o json >/dev/null 2>&1; then
  echo "WARN: cannot read MaaSSubscriptions - applying the committed dashboard rates as-is"
else
  PRICING_RATE_JSON=$(mktemp /tmp/fedaura-rates.XXXXXX)
  # BSD mktemp only replaces a TRAILING XXXXXX run - a suffix like .yaml would
  # be taken literally and collide across runs, so the temp names end in X's.
  PRICING_COST_TMP=$(mktemp /tmp/fedaura-usage-cost.XXXXXXXX)
  PRICING_DIV_TMP=$(mktemp /tmp/fedaura-usage-division.XXXXXXXX)
  oc get maassubscription -n models-as-a-service -o json > "$PRICING_RATE_JSON"
  RATE_MAP=$(python3 - "$PRICING_RATE_JSON" <<'PYEOF'
import collections, json, sys
from decimal import Decimal, InvalidOperation

subs = json.load(open(sys.argv[1]))
# modelRef name -> served usage-record label (mirrors run-demo.sh :23-25):
# the cloud trio are ExternalModels sharing the one glm-53-flash upstream slug.
served = {
    "gpt-oss-120b": "gpt-oss/120b",
    "kimi-k3": "kimi/k3",
    "nemotron-lightning": "nemotron/3.5-lightning",
    "claude-opus-5-1": "glm-53-flash",
    "gemini-3-pro": "glm-53-flash",
    "terra-large-context": "glm-53-flash",
}
seen = collections.defaultdict(set)
missing = set()
for sub in subs.get("items") or []:
    for ref in (sub.get("spec") or {}).get("modelRefs") or []:
        name = ref.get("name")
        if name not in served:
            continue
        rate = (ref.get("billingRate") or {}).get("perToken")
        if rate:
            seen[served[name]].add(str(rate).strip())
        else:
            missing.add(name)


def per_m(per_token):
    # perToken x 1e6, max 6 decimals (the gateway collapses floats with MORE
    # than 6 decimal places to 0), trailing zeros stripped but always .N.
    d = (Decimal(per_token) * 1000000).quantize(Decimal("0.000001"))
    s = f"{d.normalize():f}"
    return s if "." in s else s + ".0"


rates, conflicts, invalid = {}, {}, {}
for label, vals in seen.items():
    if len(vals) == 1:
        token = next(iter(vals))
        try:
            rates[label] = {"perToken": token, "perM": per_m(token)}
        except InvalidOperation:
            invalid[label] = token
    else:
        conflicts[label] = sorted(vals)
print(json.dumps({"rates": rates, "conflicts": conflicts,
                  "invalid": invalid, "missing": sorted(missing)}))
PYEOF
) || { echo "WARN: failed to read billingRate.perToken - applying the committed dashboard rates as-is"; RATE_MAP=""; }
  RATE_COUNT=$(echo "$RATE_MAP" | jq '.rates | length' 2>/dev/null || echo 0)
  if [ "$RATE_COUNT" = "0" ]; then
    echo "WARN: no billingRate.perToken on any live MaaSSubscription - applying the committed dashboard rates as-is"
    PRICING_COST_TMP=""; PRICING_DIV_TMP=""
  else
    echo "Rate map (billingRate.perToken from the live MaaSSubscriptions; perM = perToken x 1000000):"
    echo "$RATE_MAP" | jq -r '.rates | to_entries[] | "  \(.key): perToken \(.value.perToken) -> \(.value.perM) / 1000000"'
    echo "$RATE_MAP" | jq -r '.conflicts | to_entries[] | "WARN: conflicting billingRate.perToken for \(.key) (\(.value | join(", "))) - keeping the committed literal"'
    echo "$RATE_MAP" | jq -r '.invalid | to_entries[] | "WARN: unparseable billingRate.perToken for \(.key) (\(.value)) - keeping the committed literal"'
    echo "$RATE_MAP" | jq -r '.missing[] | "WARN: no billingRate.perToken live on modelRef \(.) - keeping the committed literal"'
    if python3 - "$RATE_MAP" "$DASH_DIR/fedaura-usage-cost.yaml" "$DASH_DIR/fedaura-usage-division.yaml" "$PRICING_COST_TMP" "$PRICING_DIV_TMP" <<'PYEOF'
import json, re, sys, yaml

rates = json.loads(sys.argv[1])["rates"]

# One priced branch: the selector carrying model="<served-label>", then the
# branch multiplier right after sum_over_time's closing parens - both the old
# committed form `* <float>` and the canonical `* <perM> / 1000000` are
# normalized to the canonical form. Priced branches use either the selected
# range ([$__range]) or the rolling 1h window ([1h]) - both regenerate, so
# the run-rate stat prices at the live rate. Unpriced panels carry no rate
# literal after the window, so they are never touched.
BRANCH = (r'(\{\s*service_name="models-as-a-service"[^}]*?model="%s"'
          r'[^}]*?\}[^)]*?\[(?:\$__range|1h)\]\)\)\s*\*\s*)([0-9]+(?:\.[0-9]+)?)(\s*/\s*1000000)?')


def regenerate(src, out):
    with open(src) as f:
        doc = yaml.safe_load(f)
    panels = (((doc.get("spec") or {}).get("config") or {}).get("panels")) or {}
    touched = []
    for pname, panel in panels.items():
        for q in ((panel.get("spec") or {}).get("queries")) or []:
            qspec = (((q.get("spec") or {}).get("plugin") or {}).get("spec")) or {}
            query = qspec.get("query")
            if not query:
                continue
            for label, rate in rates.items():
                query, n = re.compile(BRANCH % re.escape(label)).subn(
                    lambda m: m.group(1) + rate["perM"] + " / 1000000", query)
                if n:
                    touched.append("%s: %s -> %s / 1000000" % (pname, label, rate["perM"]))
            qspec["query"] = query
    text = yaml.safe_dump(doc, sort_keys=False, width=1000, allow_unicode=True)
    # PyYAML does not quote a bare `y` key (its resolver does not treat y/n as
    # YAML 1.1 booleans), but the Perses operator's parser reads unquoted y as
    # boolean true - the exact gotcha these dashboards document. Re-quote
    # every layout-item y key.
    text = re.sub(r'(?m)^(\s*)y:(\s|$)', r'\1"y":\2', text)
    with open(out, "w") as f:
        f.write(text)
    return touched


touched = regenerate(sys.argv[2], sys.argv[4]) + regenerate(sys.argv[3], sys.argv[5])
for line in touched:
    print("  regenerated " + line)
PYEOF
    then
      DIV_APPLY="$PRICING_DIV_TMP"
      COST_APPLY="$PRICING_COST_TMP"
    else
      echo "WARN: rate regeneration failed - applying the committed dashboard rates as-is"
    fi
  fi
fi

# ---- Org-scale display factor: multiply every panel query output ----------

# FEDAURA_USAGE_SCALE (default 1 = off) multiplies every panel query's OUTPUT
# so the 8 on-camera demo users read as the 80,000-employee org (9500 =
# 76,000/8 - each demo user samples their division). The numbers are
# query-time computations over the log records; the STREAM count drives the
# query cost, not the number size, so a scale factor is free: same ~48
# streams, panels still render in ~1s. (A real 76k-user backfill is the thing
# that 504'd the console BFF and starved minio/querier in the 2026-10-06
# org-scale experiment.) The usage caps are PER-USER, so division panels
# reading as the sum of all users in a division is expected and stays
# coherent: 136K x 8k = 1.3B tokens/h / 8,000 users = 162K tokens/user/h,
# well under the 1.25M/h per-model caps - no CR changes. avgTokensPerRequest
# and avgCostPerRequest are never wrapped: their operands both scale, and the
# raw formula already equals the ratio of the scaled stats (2.0B / 532K = 3.7K = 210K/56).
# Baked into temp copies at apply time - the committed YAMLs stay raw.
SCALE=${FEDAURA_USAGE_SCALE:-1}
case "$SCALE" in ''|*[!0-9]*) echo "FEDAURA_USAGE_SCALE must be a positive integer"; exit 1;; esac
[ "$SCALE" -ge 1 ] || { echo "FEDAURA_USAGE_SCALE must be >= 1"; exit 1; }
if [ "$SCALE" -gt 1 ]; then
  SCALE_DIV_TMP=$(mktemp /tmp/fedaura-usage-division.XXXXXXXX)
  SCALE_COST_TMP=$(mktemp /tmp/fedaura-usage-cost.XXXXXXXX)
  SCALE_USER_TMP=$(mktemp /tmp/fedaura-usage-user.XXXXXXXX)
  if python3 - "$SCALE" "$DIV_APPLY" "$COST_APPLY" "$USER_APPLY" \
      "$SCALE_DIV_TMP" "$SCALE_COST_TMP" "$SCALE_USER_TMP" <<'PYEOF'
import re, sys, yaml

F = int(sys.argv[1])
# avgTokensPerRequest and avgCostPerRequest are excluded (see the header
# note): both are ratios whose operands scale together, so wrapping the
# quotient would multiply the average instead of leaving the honest ratio.
EXCLUDED = {"avgTokensPerRequest", "avgCostPerRequest"}


def scale(src, out):
    with open(src) as f:
        doc = yaml.safe_load(f)
    panels = (((doc.get("spec") or {}).get("config") or {}).get("panels")) or {}
    n = 0
    for pname, panel in panels.items():
        if pname in EXCLUDED:
            continue
        for q in ((panel.get("spec") or {}).get("queries")) or []:
            qspec = (((q.get("spec") or {}).get("plugin") or {}).get("spec")) or {}
            query = qspec.get("query")
            if not query:
                continue
            # Parens put the multiplication OUTSIDE any `or vector(0)` tail.
            qspec["query"] = "(%s) * %d" % (query, F)
            n += 1
    text = yaml.safe_dump(doc, sort_keys=False, width=1000, allow_unicode=True)
    # The Perses operator's parser reads an unquoted `y` key as boolean true -
    # the exact gotcha these dashboards document. Re-quote every layout-item y.
    text = re.sub(r'(?m)^(\s*)y:(\s|$)', r'\1"y":\2', text)
    with open(out, "w") as f:
        f.write(text)
    return n


a = scale(sys.argv[2], sys.argv[5])
b = scale(sys.argv[3], sys.argv[6])
c = scale(sys.argv[4], sys.argv[7])
print("  scaled %d division + %d cost + %d user panel queries x %d" % (a, b, c, F))
PYEOF
  then
    DIV_APPLY="$SCALE_DIV_TMP"
    COST_APPLY="$SCALE_COST_TMP"
    USER_APPLY="$SCALE_USER_TMP"
  else
    echo "WARN: scale baking failed - applying unscaled dashboards"
  fi
fi

if [ "${DRY_RUN:-0}" = 1 ]; then
  echo
  echo "DRY_RUN=1 - no cluster writes. Would oc apply:"
  echo "  $DIV_APPLY"
  echo "  $USER_APPLY"
  echo "  $COST_APPLY"
  if [ -n "$PRICING_COST_TMP" ]; then
    echo "Regenerated temp copies left for inspection:"
    echo "  $PRICING_COST_TMP"
    echo "  $PRICING_DIV_TMP"
  fi
  if [ -n "$SCALE_USER_TMP" ]; then
    echo "Scaled temp copies left for inspection (x$SCALE):"
    echo "  $SCALE_DIV_TMP"
    echo "  $SCALE_USER_TMP"
    echo "  $SCALE_COST_TMP"
  fi
  exit 0
fi

# One-time migration: the legacy non-admin CR names are the same dashboards
# under other names - the console filters by CR-name suffix, so leaving them
# would keep the old tabs in the picker. Drop them; the renamed -admin CRs are
# applied right after.
oc delete persesdashboard dashboard-fedaura-usage-division dashboard-fedaura-usage-user -n redhat-ods-monitoring --ignore-not-found

echo "Applying Fed Aura usage dashboards..."
oc apply -f "$DIV_APPLY"
oc apply -f "$USER_APPLY"
oc apply -f "$COST_APPLY"

CLUSTER_DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')

# The Perses backend has no Route of its own (svc data-science-perses is
# ClusterIP-only); the usage-*:443 route is the LokiStack gateway, not a UI.
# The dashboards render in the RHOAI console under Observe & monitor >
# Dashboard (COO proxies the Perses API). Sync check = port-forward the
# Perses service and list /api/v1/dashboards (returns a bare ARRAY of full
# dashboard bodies with spec.* flattened - no config wrapper).
echo -n "Waiting for Perses to pick up the dashboards"
synced() {
  [ -n "$(curl -s --max-time 5 "http://127.0.0.1:18080/api/v1/dashboards" 2>/dev/null \
    | jq -r --arg n "$1" '[.[] | select(.metadata.name == $n)] | length' 2>/dev/null \
    | grep -v '^0$')" ]
}
oc port-forward svc/data-science-perses -n redhat-ods-monitoring 18080:8080 >/dev/null 2>&1 &
PF_PID=$!
trap 'kill $PF_PID 2>/dev/null; rm -f "$PRICING_RATE_JSON" "$PRICING_COST_TMP" "$PRICING_DIV_TMP" "$SCALE_DIV_TMP" "$SCALE_COST_TMP" "$SCALE_USER_TMP"' EXIT
sleep 3
OK_DIV=0; OK_USER=0; OK_COST=0
for _ in $(seq 1 30); do
  synced "dashboard-fedaura-usage-division-admin" && OK_DIV=1
  synced "dashboard-fedaura-usage-user-admin" && OK_USER=1
  synced "dashboard-fedaura-usage-cost-admin" && OK_COST=1
  [ "$OK_DIV" = 1 ] && [ "$OK_USER" = 1 ] && [ "$OK_COST" = 1 ] && break
  echo -n "."
  sleep 10
done
echo
kill $PF_PID 2>/dev/null; trap 'rm -f "$PRICING_RATE_JSON" "$PRICING_COST_TMP" "$PRICING_DIV_TMP" "$SCALE_DIV_TMP" "$SCALE_COST_TMP" "$SCALE_USER_TMP"' EXIT

[ "$OK_DIV" = 1 ] || echo "WARN: dashboard-fedaura-usage-division-admin not visible in the Perses API yet (the Perses operator syncs periodically; check oc get persesdashboard -n redhat-ods-monitoring)"
[ "$OK_USER" = 1 ] || echo "WARN: dashboard-fedaura-usage-user-admin not visible in the Perses API yet"
[ "$OK_COST" = 1 ] || echo "WARN: dashboard-fedaura-usage-cost-admin not visible in the Perses API yet"

echo
echo "Applied. Open in the RHOAI console (Observe & monitor > Dashboard):"
echo "  https://rh-ai.${CLUSTER_DOMAIN}"
echo "  Pick 'Fed Aura · Usage by division' / 'Fed Aura · Usage by user' /"
echo "  'Fed Aura · Estimated cost' - the cost dashboard reads billingRate.perToken"
echo "  from the live MaaSSubscriptions (re-run this script after changing"
echo "  demo/corporate-scenario/manifests/subscriptions.yaml)."
echo "  Set the time range >= your backfill window (e.g. 48h) - the stat and"
echo "  table panels aggregate over the selected range; the burn charts show"
echo "  a rolling 1h window."
echo
echo "Data: ./fake-consumption.sh backfills records (HOURS=48 DENSITY=4)."
echo "Re-run ./relabel-usage-dashboard.sh after any fresh observability"
echo "setup to keep glm-53-flash off the three operator dashboards."
