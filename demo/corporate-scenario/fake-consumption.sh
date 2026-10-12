#!/usr/bin/env bash
# Fed Aura Capital: inject synthetic consumption into the usage LokiStack.
#
# Perses has no database of its own - dashboard-5-maas-usage-logs reads the
# `usage` LokiStack (Loki in redhat-ods-monitoring, backed by MinIO), and
# consumption IS log records. This script pushes records shaped exactly like
# real gateway usage logs - same stream labels (service_name, log_name,
# log_type, model, subscription, user_id, tokens_prompt/tokens_completion/
# tokens_total, response_code, response_type) - straight through the usage
# route's Loki push API. No real quota is burned and no pod has to be warm.
#
# Every token count is a stream label, so each generated record is its own
# Loki stream; records are batched into push calls. They are backfilled over
# the last HOURS hours on an hourly grid with jitter. Loki rejects records
# older than ~7 days by default, so keep HOURS under ~160. Pushed data is
# immutable - to start over, drop the LokiStack or wait out its retention.

# GOTCHA (verified 2026-09-29): pushed records are NOT queryable immediately -
# the script's end-of-run scoreboard can print STALE numbers. The LokiStack
# querier reads the ingester only within query_ingesters_within (3h), and
# chunk_idle_period is 1h, so a backfill sits in the ingester unflushed for up
# to ~1h before the TSDB index upload makes it store-visible. To force
# visibility now: port-forward the ingester and POST /flush with a client cert
# from a component secret, e.g.
#   oc port-forward pod/usage-ingester-0 -n redhat-ods-monitoring 13101:3100 &
#   oc get secret usage-querier-http -n redhat-ods-monitoring \
#     -o jsonpath='{.data.tls\.crt}' | base64 -d > /tmp/c.crt  # and tls\.key
#   curl -sk --cert /tmp/c.crt --key /tmp/c.key -X POST \
#     https://127.0.0.1:13101/flush
# Chunks land in MinIO and the index tables upload within ~1 min; re-query
# after a couple of minutes. Note: narrow windows (e.g. [90m]) only cover the
# last ~1h of RECORD timestamps - the backfill's timestamps span the whole
# HOURS window, so verify with a window >= HOURS (e.g. [161h]).
#
# ORG_SCALE mode (ORG_SCALE=1): org-wide backfill instead of the 8 demo
# users. Generates the whole ndjson with one python3 run - a per-record jq
# call would take hours at ~600K records - then pushes it in parallel
# batches of 1000 (4 background workers).
#
# DAYS defaults to 6 and is capped at 6: Loki rejects records older than
# ~7 days, so 6 full days of history + today's wave stays inside the
# rejection window.
#
# User pools come from the org-chart.svg headcounts: Sales 30000, Local
# Branches 20000, Credit/Loans 10000, Developers 8000, IT 5000, Marketing
# 3000 (76000 accessible users). Risk is excluded entirely - it has no
# subscription, so 0 active users there is BY DESIGN. user_ids are employee
# IDs, emp-%06d-from-<division>, with the 8 demo users merged into their
# division's pools - their existing records merge, no pollution.
#
# Shaping: base volume 1-2 records/user/day, multiplied by a growth curve
# over the window (0.5 on the oldest day -> 1.2 today) so divisions trend
# upwards; Local Branches is flat at ~0.8 (adjustable). A ~1.5% power-user
# tail (every 66th user) gets 8-15 records/day. ~70% of a weekday's records
# land in hours 9-18, nights get the rest; weekend days draw ~30% of a
# weekday's count. A RECENT WAVE adds exactly 1 record per user in the last
# 30-60 min (50-300 tokens), so the dashboard's default "Last 30 minutes"
# picker reads ~76,000 active users.
#
# PREREQUISITE: the LokiStack CR must set spec.limits.global.queries.
# maxQuerySeries: 100000 - the default 500 400s every per-user aggregation
# at org scale (76k user_ids is 76k series).
#
# DON'T USE ORG_SCALE FOR THE VIDEO - use the light 8-user backfill plus
# FEDAURA_USAGE_SCALE=9500 ./apply-usage-dashboards.sh instead (see that
# script's header). Re-confirmed the hard way 2026-10-12 on ocp-7kmfw: a real
# 76k-user backfill is unservable on a 1-node cluster, exactly as the
# 2026-10-06 experiment found. Three separate walls, in the order they hit:
#
#   1. INODES, not space. Every token count is a stream label, so the run
#      creates ~480K single-record streams = ~480K tiny S3 objects. The MinIO
#      PVC (manifests/07-observability/usage-logging/minio.yaml, 10Gi ext4 =
#      655K inodes) runs out of inodes at 2.6G/10G used, 100% IUse%. The
#      ingester then retries forever ("failed to flush chunks: store put
#      chunk: upload s3 object: Storage backend has reached its minimum free
#      drive threshold") and only the last ~3h of records answer queries
#      (query_ingesters_within=3h serves those from memory) - the 6-day trend
#      looks empty while the push reports 0 failures. Growing the pvc to 120Gi
#      unblocks it online (ext4 grows its inode tables, no data loss) and the
#      ingester drains at ~3K streams/min.
#   2. One querier can't keep up. A 6h range query takes ~51s on 1x.demo
#      (measured direct against the query-frontend, 76009 series). Bumping
#      spec.size to 1x.extra-small (2 queriers) takes the same query to ~7s.
#   3. Panels grouped by user_id 413 regardless. The query-frontend merges
#      every sub-query keyed by the output labels, so by (user_id) means 76k
#      series x every step: "response larger than the max (135152474 vs
#      104857600)". topk only helps where Loki can shard it into the
#      sub-queries. That is what the console surfaces as a 504.
#
# The scale factor avoids all three: same ~48 streams, panels in ~1s, and the
# stat panels still read 76,000 active users.

# Usage:
#   ./fake-consumption.sh  # 8 users / 6 divisions / last hour
#   HOURS=12 DENSITY=4 ./fake-consumption.sh
#   USERS="dwight-from-sales andy-from-branch" ./fake-consumption.sh  # subset of users
#   ORG_SCALE=1 DAYS=6 ./fake-consumption.sh      # org-wide backfill (see ORG_SCALE above)
#   GEN_ONLY=1 ORG_SCALE=1 ./fake-consumption.sh  # write the org ndjson, push nothing
#
# The script ends with the same sum_over_time query the scoreboard dashboard
# runs, so you can see exactly what Perses will render.
set -uo pipefail

HOURS=${HOURS:-1}
DENSITY=${DENSITY:-3}   # up to this many records per user-model-hour
USERS=${USERS:-"dwight-from-sales jim-from-sales andy-from-branch lane-from-credit dinesh-from-developers gilfoyle-from-it don-from-marketing peggy-from-marketing"}
BATCH_SIZE=200

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }
CLUSTER_DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')
U="https://usage-redhat-ods-monitoring.${CLUSTER_DOMAIN}"
T="Authorization: Bearer $(oc whoami -t)"

oc get lokistack usage -n redhat-ods-monitoring >/dev/null 2>&1 || {
  echo "no 'usage' LokiStack found - run: ./scripts/setup-maas.sh --from-phase 7 --with-observability"; exit 1; }

[ "$HOURS" -ge 1 ] && [ "$HOURS" -le 160 ] || {
  echo "HOURS must be 1..160 (Loki rejects records older than ~7 days)"; exit 1; }
[ "$DENSITY" -ge 1 ] && [ "$DENSITY" -le 20 ] || { echo "DENSITY must be 1..20"; exit 1; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# --- the observed stream-label template from real gateway usage logs ---

CLUSTER_LABEL="maas-default-gateway-openshift-default.openshift-ingress"
NODE_LABEL="router~10.232.0.82~maas-default-gateway-openshift-default-c7c65cf47-qwhvp.openshift-ingress~openshift-ingress.svc.cluster.local"

# user -> division (*-from-developers resolves to the developers group)
division_for() {
  case "$1" in
    *-from-sales)      echo sales ;;
    *-from-branch)     echo branch ;;
    *-from-credit)     echo credit ;;
    *-from-developers) echo developers ;;
    *-from-it)         echo it ;;
    *-from-risk)       echo risk ;;
    *-from-marketing)  echo marketing ;;
    *)           echo "" ;;
  esac
}

# division -> matrix models as "slug resp_model prompt_min prompt_max compl_min compl_max" lines
# (resp_model is what the model server puts in the response body /model - that is
# the value the gateway logs; the three cloud ExternalModels are backed by
# upstream GLM 5.3, which always answers as `glm-53-flash` whatever display
# name was called; the ranges keep every user well under its cap)
# The usage dashboards never show the upstream name: relabel-usage-dashboard.sh
# patches the Perses dashboards so glm-53-flash renders as claude-opus-5-1 /
# claude/opus-5.1. Keep resp_model = the upstream name here - raw records must
# stay shaped exactly like real gateway usage logs.
models_for() {
  case "$1" in
    sales)      cat <<'EOF'
gpt-oss-120b gpt-oss/120b 20 300 50 1200
nemotron-lightning nemotron/3.5-lightning 10 150 20 600
claude-opus-5-1 glm-53-flash 50 800 100 2000
terra-large-context glm-53-flash 1500 8000 100 1000
EOF
    ;;
    branch)     cat <<'EOF'
terra-large-context glm-53-flash 1500 8000 100 1000
EOF
    ;;
    credit)     cat <<'EOF'
gpt-oss-120b gpt-oss/120b 30 400 40 900
nemotron-lightning nemotron/3.5-lightning 10 150 20 600
EOF
    ;;
    developers) cat <<'EOF'
kimi-k3 kimi/k3 100 1500 200 2500
claude-opus-5-1 glm-53-flash 50 800 100 2000
EOF
    ;;
    it)         cat <<'EOF'
gpt-oss-120b gpt-oss/120b 50 600 100 1800
kimi-k3 kimi/k3 100 1500 200 2500
nemotron-lightning nemotron/3.5-lightning 10 150 20 600
claude-opus-5-1 glm-53-flash 50 800 100 2000
gemini-3-pro glm-53-flash 30 500 80 1200
terra-large-context glm-53-flash 1500 8000 100 1000
EOF
    ;;
    marketing)  cat <<'EOF'
claude-opus-5-1 glm-53-flash 50 800 100 2000
gemini-3-pro glm-53-flash 30 500 80 1200
EOF
    ;;
    *)          echo "" ;;
  esac
}

rand_between() { # rand_between MIN MAX
  echo $(( $1 + RANDOM % ($2 - $1 + 1) ))
}

NOW=$(date +%s)
BATCH_N=0; RECORDS=0; PUSHES=0; FAILED=0
: > "$TMP/streams.ndjson"

push_batch() {
  [ "$BATCH_N" -eq 0 ] && return 0
  jq -sc '{streams: .}' "$TMP/streams.ndjson" > "$TMP/push.json"
  CODE=$(curl -sk --max-time 60 -o "$TMP/resp" -w '%{http_code}' -X POST \
    -H "$T" -H "Content-Type: application/json" --data @"$TMP/push.json" \
    "$U/api/logs/v1/application/loki/api/v1/push")
  if [ "$CODE" = "204" ]; then
    PUSHES=$((PUSHES+1)); RECORDS=$((RECORDS+BATCH_N))
  else
    FAILED=$((FAILED+1))
    echo "  push FAILED (HTTP ${CODE}): $(head -c 120 "$TMP/resp")"
  fi
  : > "$TMP/streams.ndjson"; BATCH_N=0
}

record() { # record USER DIV SUB RESPMODEL TS TP TC
  jq -nc \
    --arg cluster "$CLUSTER_LABEL" --arg node "$NODE_LABEL" \
    --arg sub "$3" --arg div "$2" --arg model "$4" --arg user "$1" \
    --arg tp "$5" --arg tc "$6" --arg tt "$(( $5 + $6 ))" \
    --arg ts "${7}000000000" \
    '{stream:{cluster_name:$cluster,
        groups:("[system:authenticated,fedaura-" + $div + ",system:authenticated:oauth,system:authenticated]"),
        key_id:"-", key_name:"-",
        kubernetes_namespace_name:"redhat-ods-monitoring",
        log_name:"maas-usage-log", log_type:"application",
        model:$model, node_name:$node, organization_id:"-",
        response_code:"200", response_type:"hit",
        service_name:"models-as-a-service", service_namespace:"openshift-ingress",
        subscription:$sub,
        tokens_completion:$tc, tokens_prompt:$tp, tokens_total:$tt,
        user_id:$user},
      values:[[$ts, "200 /v1/chat/completions"]]}' >> "$TMP/streams.ndjson"
  BATCH_N=$((BATCH_N+1))
  [ "$BATCH_N" -ge "$BATCH_SIZE" ] && push_batch
}

# --- ORG_SCALE mode: org-wide backfill (thousands of users, see header) -----

if [ "${ORG_SCALE:-0}" = "1" ]; then
  DAYS=${DAYS:-6}
  PARALLEL=${PARALLEL:-4}
  ORG_BATCH=1000
  [ "$DAYS" -ge 1 ] && [ "$DAYS" -le 6 ] || {
    echo "ORG_SCALE DAYS must be 1..6 (Loki rejects records older than ~7 days)"; exit 1; }

  echo "Injecting ORG_SCALE consumption: ${DAYS}d backfill across the org pools"
  echo "  route: ${U}"
  echo

  # bulk generation in python3 - a per-record jq call would take hours at
  # ~600K records. Same stream shape as record(), byte-identical labels.
  USERS="$USERS" DAYS="$DAYS" NOW="$NOW" \
  CLUSTER_LABEL="$CLUSTER_LABEL" NODE_LABEL="$NODE_LABEL" \
  python3 - "$TMP/streams.ndjson" <<'PYEOF'
import json, os, random, sys
from datetime import datetime

random.seed(42)
now = int(os.environ["NOW"])
days = int(os.environ["DAYS"])
cluster_label = os.environ["CLUSTER_LABEL"]
node_label = os.environ["NODE_LABEL"]
demo_users = os.environ.get("USERS", "").split()

# org-chart.svg headcounts -> pool per division (Risk excluded: no
# subscription, 0 active users BY DESIGN)
HEAD = [("sales", 30000), ("branch", 20000), ("credit", 10000),
        ("developers", 8000), ("it", 5000), ("marketing", 3000)]

# division -> models_for lines, identical slug/resp_model/token ranges
MODELS = {
    "sales": [
        ("gpt-oss-120b", "gpt-oss/120b", 20, 300, 50, 1200),
        ("nemotron-lightning", "nemotron/3.5-lightning", 10, 150, 20, 600),
        ("claude-opus-5-1", "glm-53-flash", 50, 800, 100, 2000),
        ("terra-large-context", "glm-53-flash", 1500, 8000, 100, 1000),
    ],
    "branch": [
        ("terra-large-context", "glm-53-flash", 1500, 8000, 100, 1000),
    ],
    "credit": [
        ("gpt-oss-120b", "gpt-oss/120b", 30, 400, 40, 900),
        ("nemotron-lightning", "nemotron/3.5-lightning", 10, 150, 20, 600),
    ],
    "developers": [
        ("kimi-k3", "kimi/k3", 100, 1500, 200, 2500),
        ("claude-opus-5-1", "glm-53-flash", 50, 800, 100, 2000),
    ],
    "it": [
        ("gpt-oss-120b", "gpt-oss/120b", 50, 600, 100, 1800),
        ("kimi-k3", "kimi/k3", 100, 1500, 200, 2500),
        ("nemotron-lightning", "nemotron/3.5-lightning", 10, 150, 20, 600),
        ("claude-opus-5-1", "glm-53-flash", 50, 800, 100, 2000),
        ("gemini-3-pro", "glm-53-flash", 30, 500, 80, 1200),
        ("terra-large-context", "glm-53-flash", 1500, 8000, 100, 1000),
    ],
    "marketing": [
        ("claude-opus-5-1", "glm-53-flash", 50, 800, 100, 2000),
        ("gemini-3-pro", "glm-53-flash", 30, 500, 80, 1200),
    ],
}

OFF_HOURS = [h for h in range(24) if not 9 <= h <= 18]

# merge the demo users (USERS, default 8) into their division's pools - their
# records merge, no pollution
demo_by_div = {}
for u in demo_users:
    div = u.rsplit("-from-", 1)[1] if "-from-" in u else ""
    if div in MODELS:
        demo_by_div.setdefault(div, []).append(u)

n_records = 0
n_tokens = 0
tokens_by_model = {}
out = None

def emit(div, user, ts, tp, tc):
    global n_records, n_tokens
    resp = MODELS[div][random.randrange(len(MODELS[div]))][1]
    out.write(json.dumps({
        "stream": {
            "cluster_name": cluster_label,
            "groups": "[system:authenticated,fedaura-" + div + ",system:authenticated:oauth,system:authenticated]",
            "key_id": "-", "key_name": "-",
            "kubernetes_namespace_name": "redhat-ods-monitoring",
            "log_name": "maas-usage-log", "log_type": "application",
            "model": resp, "node_name": node_label, "organization_id": "-",
            "response_code": "200", "response_type": "hit",
            "service_name": "models-as-a-service", "service_namespace": "openshift-ingress",
            "subscription": "fedaura-" + div,
            "tokens_completion": str(tc), "tokens_prompt": str(tp),
            "tokens_total": str(tp + tc), "user_id": user,
        },
        "values": [[f"{ts}000000000", "200 /v1/chat/completions"]],
    }, separators=(",", ":")))
    out.write("\n")
    n_records += 1
    n_tokens += tp + tc
    tokens_by_model[resp] = tokens_by_model.get(resp, 0) + tp + tc

with open(sys.argv[1], "w") as out:
    for div, size in HEAD:
        pool = [f"emp-{i:06d}-from-{div}" for i in range(1, size + 1)] + demo_by_div.get(div, [])
        print(f"  pool {div}: {len(pool)} users", flush=True)
        for idx, user in enumerate(pool):
            # power-user tail: every 66th user (~1.5%) draws 8-15 records/day
            base = 8 + random.randrange(8) if idx % 66 == 0 else 1 + random.randrange(2)
            for day_index in range(days):
                days_back = days - 1 - day_index
                # growth curve 0.5 (oldest day) -> 1.2 (today); Local
                # Branches flat at 0.8 - adjustable
                mult = 0.8 if div == "branch" else 0.5 + 0.14 * day_index
                count = int(base * mult) + random.randrange(2)
                if datetime.fromtimestamp(now - days_back * 86400).weekday() >= 5:
                    count = int(count * 0.3)  # weekends draw ~30% of a weekday
                for _ in range(count):
                    if random.random() < 0.7:
                        hour = random.randrange(9, 19)  # business hours 9-18
                    else:
                        hour = random.choice(OFF_HOURS)
                    ts = now - days_back * 86400 - hour * 3600 - random.randrange(3600)
                    _, _, pmin, pmax, cmin, cmax = MODELS[div][random.randrange(len(MODELS[div]))]
                    emit(div, user, ts, random.randint(pmin, pmax), random.randint(cmin, cmax))
            # RECENT WAVE: 1 record per user in the last 30-60 min so the
            # default "Last 30 minutes" picker reads ~76000 active users
            ts = now - random.randint(60, 3600)
            emit(div, user, ts, random.randint(10, 100), random.randint(40, 200))

total_users = sum(s for _, s in HEAD) + len(demo_users)
cloud = tokens_by_model.get("glm-53-flash", 0)
onprem = n_tokens - cloud
print(f"  pools: {total_users} users ({len(demo_users)} demo users merged)")
print(f"  records: {n_records}")
print(f"  tokens over the window: {n_tokens}")
print(f"  est. $: ${cloud * 3 / 1e6:,.0f} cloud (glm-53-flash @ $3/M) + "
      f"${onprem * 0.5 / 1e6:,.0f} on-prem ($0.5/M) over {days}d")
PYEOF

  NREC=$(wc -l < "$TMP/streams.ndjson" | tr -d ' ')
  echo "  ndjson: ${NREC} records, $(du -h "$TMP/streams.ndjson" | cut -f1 | tr -d ' ')"

  if [ "${GEN_ONLY:-0}" = "1" ]; then
    echo "  first record (shape sample):"
    head -1 "$TMP/streams.ndjson" | jq -c .
    echo "  GEN_ONLY=1 - ndjson at ${TMP}/streams.ndjson, nothing pushed"
    exit 0
  fi

  # split into PARALLEL chunks, push each with a background worker
  echo
  echo "Pushing ${NREC} records: ${PARALLEL} workers x batches of ${ORG_BATCH}"
  rm -f "$TMP"/chunk.* "$TMP"/w*.count
  awk -v t="$TMP" -v p="$PARALLEL" '{ print > (t "/chunk." ((NR - 1) % p)) }' "$TMP/streams.ndjson"

  push_org_worker() { # push_org_worker CHUNK WORKER_ID
    local chunk="$1" wid="$2" bf="$TMP/w${wid}.batch"
    local n=0 records=0 pushes=0 failed=0 code
    : > "$bf"
    while IFS= read -r line; do
      printf '%s\n' "$line" >> "$bf"
      n=$((n + 1))
      if [ "$n" -ge "$ORG_BATCH" ]; then
        jq -sc '{streams: .}' "$bf" > "$TMP/w${wid}.json"
        code=$(curl -sk --max-time 120 -o "$TMP/w${wid}.resp" -w '%{http_code}' -X POST \
          -H "$T" -H "Content-Type: application/json" --data @"$TMP/w${wid}.json" \
          "$U/api/logs/v1/application/loki/api/v1/push")
        if [ "$code" = "204" ]; then
          pushes=$((pushes + 1)); records=$((records + n))
        else
          failed=$((failed + 1))
          echo "  worker ${wid} push FAILED (HTTP ${code}): $(head -c 120 "$TMP/w${wid}.resp")"
        fi
        n=0; : > "$bf"
      fi
    done < "$chunk"
    if [ "$n" -gt 0 ]; then
      jq -sc '{streams: .}' "$bf" > "$TMP/w${wid}.json"
      code=$(curl -sk --max-time 120 -o "$TMP/w${wid}.resp" -w '%{http_code}' -X POST \
        -H "$T" -H "Content-Type: application/json" --data @"$TMP/w${wid}.json" \
        "$U/api/logs/v1/application/loki/api/v1/push")
      if [ "$code" = "204" ]; then
        pushes=$((pushes + 1)); records=$((records + n))
      else
        failed=$((failed + 1))
        echo "  worker ${wid} push FAILED (HTTP ${code}): $(head -c 120 "$TMP/w${wid}.resp")"
      fi
    fi
    echo "${records} ${pushes} ${failed}" > "$TMP/w${wid}.count"
  }

  wid=0
  for chunk in "$TMP"/chunk.*; do
    wid=$((wid + 1))
    push_org_worker "$chunk" "$wid" &
  done
  wait
  RECORDS=0; PUSHES=0; FAILED=0
  for f in "$TMP"/w*.count; do
    read -r r p fl < "$f"
    RECORDS=$((RECORDS + r)); PUSHES=$((PUSHES + p)); FAILED=$((FAILED + fl))
  done
  echo
  echo "Pushed ${RECORDS} records in ${PUSHES} batch calls${FAILED:+, ${FAILED} batch calls FAILED}"
  [ "$FAILED" -eq 0 ] || exit 1

  # --- org scoreboard: per-DIVISION aggregates over the full window ---

  sleep 8
  W="[${DAYS}d]"
  org_enc() { jq -rn --arg q "$1" '$q|@uri'; }
  ENC_TOK=$(org_enc "sum by (subscription) (sum_over_time({service_name=\"models-as-a-service\", subscription=~\"fedaura-.*\", response_type=\"hit\"} | unwrap tokens_total ${W}))")
  ENC_REQ=$(org_enc "sum by (subscription) (count_over_time({service_name=\"models-as-a-service\", subscription=~\"fedaura-.*\", response_type=\"hit\"} ${W}))")
  ENC_USR=$(org_enc "count by (subscription) (sum by (subscription, user_id) ({service_name=\"models-as-a-service\", subscription=~\"fedaura-.*\", response_type=\"hit\"} ${W}))")
  TOK=$(curl -sk --max-time 120 -H "$T" "$U/api/logs/v1/application/loki/api/v1/query?query=${ENC_TOK}")
  REQ=$(curl -sk --max-time 120 -H "$T" "$U/api/logs/v1/application/loki/api/v1/query?query=${ENC_REQ}")
  USR=$(curl -sk --max-time 120 -H "$T" "$U/api/logs/v1/application/loki/api/v1/query?query=${ENC_USR}")

  echo
  echo "=== Org scoreboard: what Perses will render (last ${DAYS}d) ==="
  printf '%-18s %8s %12s %16s\n' "division" "users" "requests" "tokens"
  jq -rn --argjson tok "$TOK" --argjson req "$REQ" --argjson usr "$USR" '
    [($tok.data.result // []) | .[] | {sub:.metric.subscription, tokens:(.value[1] | tonumber | floor)}] as $t
    | [($req.data.result // []) | .[] | {sub:.metric.subscription, req:(.value[1] | tonumber | floor)}] as $r
    | [($usr.data.result // []) | .[] | {sub:.metric.subscription, users:(.value[1] | tonumber | floor)}] as $u
    | ([($t[].sub), ($r[].sub), ($u[].sub)] | unique | sort)[]
    | . as $s
    | [($t[] | select(.sub == $s) | .tokens) // 0] as $tk
    | [($r[] | select(.sub == $s) | .req) // 0] as $rq
    | [($u[] | select(.sub == $s) | .users) // 0] as $us
    | [$s, ($us | max // 0), ($rq | max // 0), ($tk | max // 0)] | @tsv' \
    | awk -F'\t' '{printf "%-18s %8d %12d %16d\n", $1, $2, $3, $4; tu+=$2; tr+=$3; tt+=$4}
      END {printf "%-18s %8d %12d %16d\n", "TOTAL", tu, tr, tt}'

  # the wave acceptance: the DEFAULT 30-minute window reads ~76000 users
  ENC_30M=$(org_enc "count(sum by (user_id) ({service_name=\"models-as-a-service\", subscription=~\"fedaura-.*\", response_type=\"hit\"} [30m]))")
  ACT=$(curl -sk --max-time 120 -H "$T" "$U/api/logs/v1/application/loki/api/v1/query?query=${ENC_30M}")
  ACTIVE=$(jq -rn --argjson r "$ACT" '($r.data.result[0].value[1] // "0" | tonumber)')
  echo
  echo "Default 30-minute window check (the recent wave):"
  echo "  distinct users with a hit in the last 30m: ${ACTIVE} (expect ~76000)"
  echo
  echo "Open the usage-logs dashboard (Perses, usage route) with the time range set to the last ${DAYS}d."
  exit 0
fi

echo "Injecting synthetic consumption: ${HOURS}h backfill, up to ${DENSITY} records/user-model-hour"
echo "  route: ${U}"
echo

for user in $USERS; do
  DIV=$(division_for "$user")
  [ -n "$DIV" ] || { echo "  SKIP ${user}: not a division user"; continue; }
  SUB="fedaura-${DIV}"
  NMODELS=$(models_for "$DIV" | grep -c . || true)

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    set -- $line
    RESPMODEL=$2; PMIN=$3; PMAX=$4; CMIN=$5; CMAX=$6

    for h in $(seq 1 "$HOURS"); do
      HOUR_START=$(( NOW - h * 3600 ))
      COUNT=$(( 1 + RANDOM % DENSITY ))
      i=0
      while [ "$i" -lt "$COUNT" ]; do
        TS=$(( HOUR_START + RANDOM % 3500 ))
        TP=$(rand_between "$PMIN" "$PMAX")
        TC=$(rand_between "$CMIN" "$CMAX")
        record "$user" "$DIV" "$SUB" "$RESPMODEL" "$TP" "$TC" "$TS"
        i=$(( i + 1 ))
      done
    done
  done < <(models_for "$DIV")

  echo "  ${user} (${SUB}): ${NMODELS} models x ${HOURS}h"
done
push_batch

echo
echo "Pushed ${RECORDS} records in ${PUSHES} batch calls${FAILED:+, ${FAILED} batch calls FAILED}"
[ "$FAILED" -eq 0 ] || exit 1

# --- scoreboard: the same query dashboard-5-maas-usage-logs runs ---

sleep 8
ENC=$(jq -rn --arg q "sum by (subscription, user_id) (sum_over_time({service_name=\"models-as-a-service\", subscription=~\"fedaura-.*\", response_type=\"hit\"} | unwrap tokens_total [${HOURS}h]))" '$q|@uri')
ENC2=$(jq -rn --arg q "sum by (subscription, user_id) (count_over_time({service_name=\"models-as-a-service\", subscription=~\"fedaura-.*\", response_type=\"hit\"} [${HOURS}h]))" '$q|@uri')
TOK=$(curl -sk --max-time 30 -H "$T" "$U/api/logs/v1/application/loki/api/v1/query?query=${ENC}")
REQ=$(curl -sk --max-time 30 -H "$T" "$U/api/logs/v1/application/loki/api/v1/query?query=${ENC2}")

echo
echo "=== Scoreboard: what Perses will render (last ${HOURS}h) ==="
printf '%-20s %-14s %10s %12s\n' "subscription" "user" "requests" "tokens"
jq -rn --argjson tok "$TOK" --argjson req "$REQ" '
  [($tok.data.result // []) | .[] | {k:(.metric.subscription + "/" + .metric.user_id), tokens:(.value[1] | tonumber | floor)}] as $t
  | [($req.data.result // []) | .[] | {k:(.metric.subscription + "/" + .metric.user_id), req:(.value[1] | tonumber | floor)}] as $r
  | ([($t[] | .k), ($r[] | .k)] | unique | sort)[]
  | . as $key
  | [($t[] | select(.k == $key) | .tokens) // 0] as $tokens
  | [($r[] | select(.k == $key) | .req) // 0] as $n
  | ($key | split("/")) as $parts
  | [$parts[0], $parts[1], ($n | max), ($tokens | max)]
  | @tsv' | awk -F'\t' '{printf "%-20s %-14s %10d %12d\n", $1, $2, $3, $4}'
echo
echo "Open the usage-logs dashboard (Perses, usage route) with the time range set to the last ${HOURS}h."
