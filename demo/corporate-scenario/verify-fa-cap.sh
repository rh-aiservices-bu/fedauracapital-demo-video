#!/usr/bin/env bash
# Fed Aura Capital: the full test suite.
#
# Tests:
#   1. Access control - the full 7x6 matrix (division x model): allow/deny per cell
#   2. Rate limiting   - burn Marketing's Gemini 3 Pro hourly cap (50K/h), expect 429
#   3. Key multiplication - a second key shares the user's exhausted quota
#                        (the cap is per user, not per credential)
#   4. Config drift    - subscription caps match the access matrix (hourly + monthly windows)
#
# Usage:
#   ./verify-fa-cap.sh
#   DEMO_PASSWORD='...' ./verify-fa-cap.sh
#   SKIP_RATE_LIMIT=1 ./verify-fa-cap.sh    # skip the quota burn (~1-2 min)
set -uo pipefail

PASS=0; FAIL=0; SKIP=0

# Models in fixed matrix order
MODELS="gpt-oss-120b kimi-k3 nemotron-lightning claude-opus-5-1 gemini-3-pro terra-large-context qwen3-235b-a22b"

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

# Warm-up: absorb pod-restart transients (500 / empty listing right after rollout)
curl -sk --max-time 30 -o /dev/null -H "Authorization: Bearer $(oc whoami -t)" \
  "${H}/maas-api/v1/models" 2>/dev/null || true

check() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    printf '  PASS  %s\n' "$label"
    PASS=$((PASS+1))
  elif [ "$expected" = "200" ] && [ "$actual" = "429" ]; then
    # 429 means the user HAS access but the quota is exhausted (e.g. from a
    # previous run). Access is still granted.
    printf '  PASS  %s (429 = access granted, quota exhausted)\n' "$label"
    PASS=$((PASS+1))
  else
    printf '  FAIL  %s (expected %s, got %s)\n' "$label" "$expected" "$actual"
    FAIL=$((FAIL+1))
  fi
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

allowed_for() {
  case "$1" in
    dwight-from-sales) echo "claude-opus-5-1 gpt-oss-120b nemotron-lightning terra-large-context" ;;
    andy-from-branch)  echo "terra-large-context" ;;
    lane-from-credit)  echo "gpt-oss-120b nemotron-lightning" ;;
    richard-from-developers) echo "kimi-k3 claude-opus-5-1 qwen3-235b-a22b" ;;
    gilfoyle-from-it)  echo "gpt-oss-120b kimi-k3 nemotron-lightning claude-opus-5-1 gemini-3-pro terra-large-context" ;;
    toby-from-risk)    echo "" ;;
    don-from-marketing) echo "claude-opus-5-1 gemini-3-pro" ;;
  esac
}

login_and_key() {
  local user="$1" key_name="${2:-${1}-verify}"
  KUBECONFIG="$TMP/${user}.kubeconfig" oc login -u "$user" -p "$DEMO_PASSWORD" --server="$API" \
    --insecure-skip-tls-verify=true >/dev/null 2>&1 || { echo "LOGIN_FAILED"; return; }
  local token
  token=$(KUBECONFIG="$TMP/${user}.kubeconfig" oc whoami -t)
  local resp
  resp=$(curl -sk --max-time 30 -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" -X POST \
    -d "{\"name\":\"${key_name}\",\"description\":\"verify\",\"expiresIn\":\"8h\"}" \
    "${H}/maas-api/v1/api-keys")
  echo "$resp" | jq -r '.key // empty'
}

fire_one() {
  local key="$1" model="$2"
  local ns served endpoint code body_model
  case "$model" in
    claude-opus-5-1|gemini-3-pro|terra-large-context|qwen3-235b-a22b)
      # External models: no per-namespace path - root /v1 + the plain model name
      endpoint="${H}/v1/chat/completions"
      body_model="$model"
      ;;
    *)
      ns=$(ns_for "$model"); served=$(served_for "$model")
      endpoint="${H}/${ns}/${model}/v1/chat/completions"
      body_model="$served"
      ;;
  esac
  # Retry up to 3x on 500: the maas-api throws bursty transient 500s that can
  # outlast a single retry (same flake mint_key handles)
  local attempt
  for attempt in 1 2 3; do
    code=$(curl -sk --max-time 30 -o "$TMP/r" -w "%{http_code}" \
      -H "Authorization: Bearer $key" -H "Content-Type: application/json" -X POST \
      -d "{\"model\":\"${body_model}\",\"messages\":[{\"role\":\"user\",\"content\":\"test\"}],\"max_tokens\":4}" \
      "$endpoint")
    [ "$code" != "500" ] && break
    sleep 3
  done
  echo "$code"
}

# Mint with retry: POST /v1/api-keys can transiently fail right after rollout
# (AUTH_FAILURE "Exception thrown while generating token")
mint_key() {
  local token="$1" name="$2" resp key
  for attempt in 1 2 3; do
    resp=$(curl -sk --max-time 30 -H "Authorization: Bearer $token" \
      -H "Content-Type: application/json" -X POST \
      -d "{\"name\":\"${name}\",\"description\":\"verify\",\"expiresIn\":\"8h\"}" \
      "${H}/maas-api/v1/api-keys")
    key=$(echo "$resp" | jq -r '.key // empty')
    [ -n "$key" ] && { echo "$key"; return 0; }
    sleep 5
  done
  return 1
}

# ========================================
echo "=== 1. Access control (6 entitled divisions x 7 models + 1 no-entitlement = 43 tests) ==="
# ========================================

for user in dwight-from-sales andy-from-branch lane-from-credit richard-from-developers gilfoyle-from-it toby-from-risk don-from-marketing; do
  ALLOWED=$(allowed_for "$user")
  KEY=$(login_and_key "$user")
  if [ -z "$KEY" ] || [ "$KEY" = "LOGIN_FAILED" ]; then
    if [ -n "$ALLOWED" ]; then
      echo "  SKIP  ${user} login/key failed"
      SKIP=$((SKIP+7))
      continue
    fi
    # A division entitled to NOTHING (risk) owns no MaaSSubscription, so the
    # maas-api cannot resolve one and refuses to mint a key at all. That is the
    # correct end state and a stronger result than 403 on every model, so assert
    # it instead of skipping. NOTE: it only holds once the shipped
    # system:authenticated tiers are gone - while qwen3-235b-a22b-free /
    # -premium exist, every authenticated user resolves to those and CAN mint.
    code=$(curl -sk --max-time 25 -X POST \
      -H "Authorization: Bearer $(KUBECONFIG="$TMP/${user}.kubeconfig" oc whoami -t 2>/dev/null)" \
      -H "Content-Type: application/json" \
      -d "{\"name\":\"${user}-noent\",\"expiresIn\":\"1h\"}" \
      "${H}/maas-api/v1/api-keys" | jq -r '.code // "none"')
    check "${user} -> entitled to nothing, key mint refused" "invalid_subscription" "$code"
    continue
  fi
  for model in $MODELS; do
    code=$(fire_one "$KEY" "$model")
    case " $ALLOWED " in
      *" $model "*)
        check "${user} -> ${model} (allowed)" "200" "$code"
        ;;
      *)
        check "${user} -> ${model} (denied)" "403" "$code"
        ;;
    esac
  done
done

# ======================================
echo ""
echo "=== 2. Rate limiting (1 test) ==="
# ======================================
# Marketing's Gemini 3 Pro carries the smallest cloud cap (50K/h) - the cheapest
# real quota to exhaust. Burn it until the gateway rate-limits.

LIMITED=0
if [ "${SKIP_RATE_LIMIT:-0}" = "1" ]; then
  echo "  SKIP  SKIP_RATE_LIMIT=1"
  SKIP=$((SKIP+1))
else
  KEY_M1=$(login_and_key "don-from-marketing" "don-ratelimit")
  if [ -n "$KEY_M1" ] && [ "$KEY_M1" != "LOGIN_FAILED" ]; then
    BODY='{"model":"gemini-3-pro","messages":[{"role":"user","content":"Write a long paragraph about the weather."}],"max_tokens":500}'
    ENDPOINT="${H}/v1/chat/completions"
    round=0; burned=0
    while [ "$round" -lt 40 ]; do
      round=$((round+1))
      for i in 1 2 3 4 5 6 7 8; do
        ( code="000"
          for a in 1 2 3; do
            code=$(curl -sk --max-time 60 -o "$TMP/g.$i" -w "%{http_code}" \
              -H "Authorization: Bearer $KEY_M1" -H "Content-Type: application/json" -X POST \
              -d "$BODY" "$ENDPOINT" 2>/dev/null)
            [ "$code" != "500" ] && break
            sleep 2
          done
          echo "$code" > "$TMP/gc.$i" ) &
      done
      wait
      for i in 1 2 3 4 5 6 7 8; do
        code=$(cat "$TMP/gc.$i" 2>/dev/null || echo 000)
        toks=$(jq -r '.usage.total_tokens // 0' "$TMP/g.$i" 2>/dev/null || echo 0)
        burned=$((burned + toks))
        [ "$code" = "429" ] && LIMITED=1
      done
      printf '  burned ~%s tokens on gemini-3-pro\n' "$burned"
      [ "$LIMITED" = "1" ] && break
    done
    if [ "$LIMITED" = "1" ]; then
      check "gemini-3-pro rate-limited at 50K/h cap (real exhaustion)" "429" "429"
    else
      check "gemini-3-pro rate-limited at 50K/h cap" "429" "200"
      echo "  (cap not exhausted after $((8*round)) requests / ~${burned} tokens)"
    fi
  else
    echo "  SKIP  don-from-marketing login failed"
    SKIP=$((SKIP+1))
  fi
fi

# ==============================================
echo ""
echo "=== 3. Key multiplication (2 tests) ==="
# ==============================================
# Minting a second key must NOT reset the quota: the cap is per user.
# Only meaningful once the shared quota is exhausted by the rate-limit test.

if [ "$LIMITED" = "1" ]; then
  # don-from-marketing's quota is exhausted by the rate-limit test. A second key
  # for the SAME user shares it: the cap is per user (all of a user's keys share
  # one bucket), not per credential. Minting needs the user's OpenShift token,
  # not an API key.
  KUBECONFIG="$TMP/don-second.kubeconfig" oc login -u "don-from-marketing" -p "$DEMO_PASSWORD" --server="$API" \
    --insecure-skip-tls-verify=true >/dev/null 2>&1
  if [ $? -eq 0 ]; then
    TOKEN_M1=$(KUBECONFIG="$TMP/don-second.kubeconfig" oc whoami -t)
    K1B=$(mint_key "$TOKEN_M1" "don-key2")
    if [ -n "$K1B" ]; then
      code_k1b=$(fire_one "$K1B" "gemini-3-pro")
      check "don-from-marketing second key shares the exhausted quota" "429" "$code_k1b"
    else
      echo "  SKIP  could not mint a second key for don-from-marketing"
      SKIP=$((SKIP+1))
    fi
  else
    echo "  SKIP  don-from-marketing login failed"
    SKIP=$((SKIP+1))
  fi
  # A different user in the same division gets their own budget: the cap is
  # per user, not pooled per division.
  KUBECONFIG="$TMP/peggy.kubeconfig" oc login -u "peggy-from-marketing" -p "$DEMO_PASSWORD" --server="$API" \
    --insecure-skip-tls-verify=true >/dev/null 2>&1
  if [ $? -eq 0 ]; then
    TOKEN2=$(KUBECONFIG="$TMP/peggy.kubeconfig" oc whoami -t)
    K2=$(mint_key "$TOKEN2" "peggy-verify")
    if [ -n "$K2" ]; then
      code_k2=$(fire_one "$K2" "gemini-3-pro")
      check "peggy-from-marketing (same division) has own budget" "200" "$code_k2"
    else
      echo "  SKIP  could not mint a key for peggy-from-marketing"
      SKIP=$((SKIP+1))
    fi
  else
    echo "  SKIP  peggy-from-marketing login failed"
    SKIP=$((SKIP+1))
  fi
else
  echo "  SKIP  quota not exhausted (rate-limit test skipped or failed)"
  SKIP=$((SKIP+2))
fi

# ==========================================
echo ""
echo "=== 4. Config drift (19 tests, +4 when the MaaS portal is enabled) ==="
# ==========================================
# Subscription caps must match the access matrix.

cap_for() {
  local sub="$1" model="$2"
  oc get maassubscription "$sub" -n models-as-a-service -o json 2>/dev/null \
    | jq -r ".spec.modelRefs[] | select(.name==\"$model\") | .tokenRateLimits[0].limit" 2>/dev/null
}

check_cap() {
  local sub="$1" model="$2" expected="$3"
  local actual
  actual=$(cap_for "$sub" "$model")
  check "subscription ${sub}: ${model} cap" "$expected" "$actual"
}

check_cap "fedaura-sales"      "claude-opus-5-1"     "250000"
check_cap "fedaura-sales"      "gpt-oss-120b"        "2000000"
check_cap "fedaura-sales"      "nemotron-lightning"  "1000000"
check_cap "fedaura-sales"      "terra-large-context" "100000"
check_cap "fedaura-branch"     "terra-large-context" "100000"
check_cap "fedaura-credit"     "gpt-oss-120b"        "2000000"
check_cap "fedaura-credit"     "nemotron-lightning"  "1000000"
check_cap "fedaura-developers" "kimi-k3"             "1000000"
check_cap "fedaura-developers" "claude-opus-5-1"     "250000"
check_cap "fedaura-developers" "qwen3-235b-a22b"     "250000"
check_cap "fedaura-it"         "gpt-oss-120b"        "10000000"
check_cap "fedaura-it"         "kimi-k3"             "5000000"
check_cap "fedaura-it"         "nemotron-lightning"  "5000000"
check_cap "fedaura-it"         "claude-opus-5-1"     "1250000"
check_cap "fedaura-it"         "gemini-3-pro"        "250000"
check_cap "fedaura-it"         "terra-large-context" "500000"
check_cap "fedaura-marketing"  "claude-opus-5-1"     "250000"
check_cap "fedaura-marketing"  "gemini-3-pro"        "50000"

WINDOWS=$(oc get maassubscription -n models-as-a-service -o json 2>/dev/null \
  | jq -r '[.items[] | select(.metadata.name | startswith("fedaura-"))
           | .spec.modelRefs[].tokenRateLimits | map(.window)] | unique | tostring' 2>/dev/null)
check "every modelRef has hourly then monthly windows" '[["1h","720h"]]' "$WINDOWS"

# The consumer portal must not take the dashboard down with it. Up to RHOAI
# 3.6.0-ea.2 the portal HTTPRoute carried spec.hostnames, which pulled the
# dashboard hostname into a virtual host holding only the portal paths, so /,
# /oauth2, /mlflow and /catalog/ all answered 404 while every status stayed
# green (RHOAIENG-101883). Only enabled installs are checked.
PORTAL=$(oc get dsc default-dsc \
  -o jsonpath='{.spec.components.dashboard.maasPortal.managementState}' 2>/dev/null)
if [ "$PORTAL" = "Managed" ]; then
  PHN=$(oc get httproute maas-portal -n redhat-ods-applications \
    -o jsonpath='{.spec.hostnames}' 2>/dev/null)
  check "portal HTTPRoute carries no hostname (RHOAIENG-101883)" "" "$PHN"
  DHOST=$(oc get dashboard default-dashboard -o jsonpath='{.status.url}' 2>/dev/null \
    | sed -E 's#https?://##; s#/$##')
  if [ -n "$DHOST" ]; then
    for pp in / /oauth2 /maas-portal; do
      # 404 is the bug's signature: envoy matched no route at all.
      RCODE=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 20 "https://${DHOST}${pp}" 2>/dev/null)
      [ "$RCODE" = "404" ] && RCODE="404-NO-ROUTE"
      check "dashboard ${pp} still routes with the portal on" "302" "$RCODE"
    done
  fi
fi

# --- summary ---
echo ""
echo "=============================="
printf 'Results: %s passed / %s failed / %s skipped (of %s)\n' \
  "$PASS" "$FAIL" "$SKIP" "$((PASS+FAIL+SKIP))"
echo "=============================="

[ "$FAIL" -eq 0 ] || exit 1
