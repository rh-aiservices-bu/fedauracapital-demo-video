#!/usr/bin/env bash
# Fed Aura Capital: burn down a cloud model's hourly quota for a real 429.
#
# Scene 6 shows the IT admin rate-limited on Claude Opus 5.1 ("55 minutes
# later..."). This script makes that true: it burns the model's hourly token cap
# until the gateway rate-limits - so the 429 on camera is real, earned
# exhaustion of a real cap, not a mock.
#
# After the 429 it proves the guardrail the story claims: the on-prem gpt-oss
# 120B is untouched by the cloud cap and still generates.
#
# Usage:
#   DEMO_PASSWORD='...' ./warmup-cloud-quota.sh
#   USER_NAME=gilfoyle-from-it MODEL=claude-opus-5-1 MAX_TOKENS=1000 PARALLEL=16 ./warmup-cloud-quota.sh
#
# USER_NAME/MODEL must be a division/model pair from the access matrix. The
# three cloud models are ExternalModels backed by real GLM 5.3 on rhai-tmm.dev -
# burning their quota is REAL inference spend. With the upstream's thinking
# default, expect long wall time (IT's 1.25M cap can take ~1h at the defaults) -
# raise PARALLEL to speed it up; the 16-parallel loop stays far under the
# upstream's 3M/min subscription limit.
set -uo pipefail

USER_NAME=${USER_NAME:-gilfoyle-from-it}
MODEL=${MODEL:-claude-opus-5-1}
MAX_TOKENS=${MAX_TOKENS:-1000}
PARALLEL=${PARALLEL:-16}
MAX_ROUNDS=${MAX_ROUNDS:-80}

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }
API=$(oc whoami --show-server)
CLUSTER_DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')
H="https://maas.${CLUSTER_DOMAIN}"

if [ -z "${DEMO_PASSWORD:-}" ]; then
  if [ ! -t 0 ]; then
    echo "ERROR: DEMO_PASSWORD not set and stdin is not a TTY (background/non-interactive run) — pass the DEMO_PASSWORD env" >&2
    exit 1
  fi
  read -rsp "Password for demo users: " DEMO_PASSWORD; echo
fi

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

group_for() {
  case "$USER_NAME" in
    dwight-from-sales) echo "fedaura-sales" ;;
    andy-from-branch) echo "fedaura-branch" ;;
    lane-from-credit) echo "fedaura-credit" ;;
    richard-from-developers) echo "fedaura-developers" ;;
    gilfoyle-from-it) echo "fedaura-it" ;;
    toby-from-risk) echo "fedaura-risk" ;;
    don-from-marketing) echo "fedaura-marketing" ;;
    *)           echo "" ;;
  esac
}

ns_for() {
  case "$1" in
    gpt-oss-120b|kimi-k3|nemotron-lightning)  echo "self-hosted-models" ;;
    *)                                        echo "external-models" ;;
  esac
}

served_for() {
  case "$1" in
    gpt-oss-120b)        echo "gpt-oss/120b" ;;
    kimi-k3)             echo "kimi/k3" ;;
    nemotron-lightning)  echo "nemotron/3.5-lightning" ;;
    claude-opus-5-1)     echo "claude/opus-5.1" ;;
    gemini-3-pro)        echo "gemini/3-pro" ;;
    terra-large-context) echo "terra/large-context" ;;
  esac
}

GROUP=$(group_for)
[ -n "$GROUP" ] || { echo "USER_NAME '$USER_NAME' is not a division user (dwight-from-sales, andy-from-branch, lane-from-credit, richard-from-developers, gilfoyle-from-it, don-from-marketing)"; exit 1; }
case "$MODEL" in
  claude-opus-5-1|gemini-3-pro|terra-large-context)
    # External models: no per-namespace path - root /v1 + the plain model name
    NS="external"
    BODY_MODEL="$MODEL"
    ENDPOINT="${H}/v1/chat/completions"
    ;;
  *)
    NS=$(ns_for "$MODEL"); SERVED=$(served_for "$MODEL")
    BODY_MODEL="$SERVED"
    ENDPOINT="${H}/${NS}/${MODEL}/v1/chat/completions"
    ;;
esac

# Read the model's hourly cap straight from the live subscription
SUB=fedaura-$(echo "$GROUP" | sed 's/^fedaura-//')
CAP=$(oc get maassubscription "$SUB" -n models-as-a-service -o json 2>/dev/null \
  | jq -r ".spec.modelRefs[] | select(.name==\"$MODEL\") | .tokenRateLimits[0].limit" 2>/dev/null)
[ -n "$CAP" ] && [ "$CAP" != "null" ] || { echo "no cap found for ${MODEL} in subscription ${SUB}"; exit 1; }

echo "Burning the hourly quota of ${MODEL} (${NS} namespace) for ${USER_NAME}"
echo "  subscription: ${SUB}   cap: ${CAP} tokens / 1h"
echo "  request size: ${MAX_TOKENS} max_tokens x ${PARALLEL} parallel"
echo

# --- login and mint a key ---

KUBECONFIG="$TMP/${USER_NAME}.kubeconfig" oc login -u "$USER_NAME" -p "$DEMO_PASSWORD" --server="$API" \
  --insecure-skip-tls-verify=true >/dev/null 2>&1 || { echo "login FAILED for ${USER_NAME}"; exit 1; }
TOKEN=$(KUBECONFIG="$TMP/${USER_NAME}.kubeconfig" oc whoami -t)

RESP=$(curl -sk --max-time 30 -H "Authorization: Bearer $TOKEN" \
  -H "Content-Type: application/json" -X POST \
  -d "{\"name\":\"${USER_NAME}-warmup\",\"description\":\"quota warmup\",\"expiresIn\":\"8h\"}" \
  "${H}/maas-api/v1/api-keys")
KEY=$(echo "$RESP" | jq -r '.key // empty')
[ -n "$KEY" ] || { echo "no key issued: $(echo "$RESP" | head -c 140)"; exit 1; }

BODY="{\"model\":\"${BODY_MODEL}\",\"messages\":[{\"role\":\"user\",\"content\":\"Write a long paragraph about the weather.\"}],\"max_tokens\":${MAX_TOKENS}}"

# --- burn ---

burned=0; round=0; limited=0
while [ "$burned" -lt "$CAP" ] && [ "$round" -lt "$MAX_ROUNDS" ]; do
  round=$((round+1))
  for i in $(seq 1 "$PARALLEL"); do
    ( curl -sk --max-time 60 -o "$TMP/b.$i" -w "%{http_code}" \
        -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" -X POST \
        -d "$BODY" "$ENDPOINT" > "$TMP/c.$i" 2>/dev/null ) &
  done
  wait
  for i in $(seq 1 "$PARALLEL"); do
    code=$(cat "$TMP/c.$i" 2>/dev/null || echo 000)
    toks=$(jq -r '.usage.total_tokens // 0' "$TMP/b.$i" 2>/dev/null || echo 0)
    burned=$((burned + toks))
    if [ "$code" = "429" ]; then limited=1; fi
  done
  if [ $((round % 5)) -eq 0 ] || [ "$limited" = "1" ]; then
    printf '  round %3d: %7d / %s tokens burned\n' "$round" "$burned" "$CAP"
  fi
  [ "$limited" = "1" ] && break
done

if [ "$limited" != "1" ]; then
  # The while loop also ends on `burned >= CAP`, and the gateway only starts
  # answering 429 once the counter has CROSSED the cap - so a run that spends
  # the last of the budget in its final round never SEES a 429, even though the
  # quota is now gone (observed 2026-10-12: 112083/100000 burned, next request
  # 429). Probe once before calling it a failure.
  PROBE_CODE=$(curl -sk --max-time 60 -o "$TMP/probe" -w "%{http_code}" \
    -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" -X POST \
    -d "$BODY" "$ENDPOINT")
  if [ "$PROBE_CODE" = "429" ]; then
    limited=1
    echo
    echo "  (loop ended on the token count, not on a 429 - confirmation probe: 429)"
  else
    echo
    echo "Cap NOT exhausted after ${MAX_ROUNDS} rounds (${burned} tokens, probe ${PROBE_CODE})."
    echo "Check: subscription ${SUB}, model ${MODEL} cap, and PARALLEL/MAX_TOKENS."
    exit 1
  fi
fi

echo
echo "=== 429 on ${MODEL} - quota genuinely exhausted (${burned} tokens burned) ==="

# --- the guardrail: another model from the same division still generates ---
# For IT this is the on-prem gpt-oss 120B (scene 6: switch the dropdown and
# continue). Divisions with a single model have no fallback to prove.

fallback_for() {
  local allowed
  case "$USER_NAME" in
    gilfoyle-from-it)        allowed="gpt-oss-120b kimi-k3 nemotron-lightning claude-opus-5-1 gemini-3-pro terra-large-context" ;;
    richard-from-developers) allowed="kimi-k3 claude-opus-5-1" ;;
    dwight-from-sales)       allowed="claude-opus-5-1 gpt-oss-120b nemotron-lightning terra-large-context" ;;
    andy-from-branch)        allowed="" ;;
    lane-from-credit)        allowed="gpt-oss-120b nemotron-lightning" ;;
    don-from-marketing)      allowed="claude-opus-5-1 gemini-3-pro" ;;
    *)           allowed="" ;;
  esac
  for m in $allowed; do [ "$m" != "$MODEL" ] && { echo "$m"; return; }; done
  echo ""
}

FB=$(fallback_for)
if [ -n "$FB" ]; then
  case "$FB" in
    claude-opus-5-1|gemini-3-pro|terra-large-context)
      FB_ENDPOINT="${H}/v1/chat/completions"; FB_BODY_MODEL="$FB" ;;
    *)
      FB_ENDPOINT="${H}/$(ns_for "$FB")/${FB}/v1/chat/completions"; FB_BODY_MODEL=$(served_for "$FB") ;;
  esac
  FALLBACK_CODE=$(curl -sk --max-time 30 -o "$TMP/fb" -w "%{http_code}" \
    -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" -X POST \
    -d "{\"model\":\"${FB_BODY_MODEL}\",\"messages\":[{\"role\":\"user\",\"content\":\"Keep going.\"}],\"max_tokens\":8}" \
    "$FB_ENDPOINT")
  if [ "$FALLBACK_CODE" = "200" ]; then
    echo "=== ${FB} still generates (200) - switch the dropdown and continue ==="
  else
    echo "WARNING: fallback ${FB} returned ${FALLBACK_CODE} (expected 200)"
  fi
else
  echo "No alternate model for this division - fallback proof skipped."
fi

# --- next hourly boundary (estimate; window alignment is platform-internal) ---

echo
if date -v+1H >/dev/null 2>&1; then
  echo "Next hourly boundary (estimate): $(date -v+1H '+%Y-%m-%d %H:00') - until then ${MODEL} stays rate-limited for ${USER_NAME}."
else
  echo "Next hourly boundary (estimate): $(date -d '+1 hour' '+%Y-%m-%d %H:00') - until then ${MODEL} stays rate-limited for ${USER_NAME}."
fi
