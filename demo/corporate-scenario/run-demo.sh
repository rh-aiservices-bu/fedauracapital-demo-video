#!/usr/bin/env bash
# Fed Aura Capital: walk the video beats from the CLI.
#
# Scene 3 - the model list is the policy: per-division model-list visibility
#           (one user per division; every model their division is entitled to)
# Scene 4 - the admin view: the subscription list with per-model hourly + monthly caps
# Scene 5 - the developer's day: the exact base URL + API key the IDE scene needs
#
# One inference request is fired per allowed model - enough to show access and
# the live token meter, not enough to dent the hourly caps. Rate-limit behavior
# (scene 6's real 429) is produced by ./warmup-cloud-quota.sh and verified by
# ./verify-fa-cap.sh.
#
# Usage:
#   ./run-demo.sh
#   DEMO_PASSWORD='...' ./run-demo.sh
set -uo pipefail

# On-prem models: resource:namespace:served-name (bash 3 compat - plain vars).
# The cloud trio (claude-opus-5-1, gemini-3-pro, terra-large-context) are
# ExternalModels - no namespace path; the plain name goes to the root /v1.
GPT_OSS_NS=self-hosted-models; GPT_OSS_RES=gpt-oss-120b;        GPT_OSS_SERVED=gpt-oss/120b
KIMI_NS=self-hosted-models;    KIMI_RES=kimi-k3;                KIMI_SERVED=kimi/k3
NEMO_NS=self-hosted-models;    NEMO_RES=nemotron-lightning;     NEMO_SERVED=nemotron/3.5-lightning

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
echo "MaaS endpoint: $H"
echo

# Warm-up: absorb stale-connection 500 / pod-restart transients
curl -sk --max-time 30 -o /dev/null -H "Authorization: Bearer $(oc whoami -t)" \
  "${H}/maas-api/v1/models" 2>/dev/null || true

served_for() {
  case "$1" in
    gpt-oss-120b)        echo "$GPT_OSS_SERVED" ;;
    kimi-k3)             echo "$KIMI_SERVED" ;;
    nemotron-lightning)  echo "$NEMO_SERVED" ;;
  esac
}

ns_for() {
  case "$1" in
    gpt-oss-120b|kimi-k3|nemotron-lightning)  echo "self-hosted-models" ;;
    *)                                        echo "external-models" ;;
  esac
}

fire_one() {
  local key="$1" model="$2"
  local ns res served endpoint code body_model
  case "$model" in
    claude-opus-5-1|gemini-3-pro|terra-large-context)
      # External models: no per-namespace path - root /v1 + the plain model name
      endpoint="${H}/v1/chat/completions"
      body_model="$model"
      ;;
    *)
      ns=$(ns_for "$model"); res="$model"; served=$(served_for "$model")
      endpoint="${H}/${ns}/${res}/v1/chat/completions"
      body_model="$served"
      ;;
  esac
  # Retry up to 3x on 500: the maas-api throws bursty transient 500s that can
  # outlast a single retry (same flake the mint retry below handles)
  local attempt
  for attempt in 1 2 3; do
    code=$(curl -sk --max-time 30 -o "$TMP/r" -w "%{http_code}" \
      -H "Authorization: Bearer $key" -H "Content-Type: application/json" -X POST \
      -d "{\"model\":\"${body_model}\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":8}" \
      "$endpoint")
    [ "$code" != "500" ] && break
    sleep 3
  done
  local toks
  toks=$(jq -r '.usage.total_tokens // 0' "$TMP/r" 2>/dev/null || echo 0)
  if [ "$code" = "200" ]; then
    printf '    %-22s 200 OK  (%s tokens)\n' "$model" "$toks"
  else
    printf '    %-22s %s (expected 200!)\n' "$model" "$code"
  fi
}

login_and_key() {
  local user="$1"
  KUBECONFIG="$TMP/${user}.kubeconfig" oc login -u "$user" -p "$DEMO_PASSWORD" --server="$API" \
    --insecure-skip-tls-verify=true >/dev/null 2>&1 || { echo "  login FAILED"; return 1; }
  TOKEN=$(KUBECONFIG="$TMP/${user}.kubeconfig" oc whoami -t)

  echo "  Visible models:"
  local listing attempt resp key
  for attempt in 1 2 3; do
    listing=$(curl -sk --max-time 30 -H "Authorization: Bearer $TOKEN" "${H}/maas-api/v1/models" \
      | jq -r '.data[]?.id // empty' 2>/dev/null)
    [ -n "$listing" ] && break
    sleep 3
  done
  echo "$listing" | sed 's/^/    /'

  # Mint with retry: POST /v1/api-keys transiently 500s right after rollout
  # (same flake verify-fa-cap.sh's mint_key retries)
  resp=""
  for attempt in 1 2 3; do
    resp=$(curl -sk --max-time 30 -H "Authorization: Bearer $TOKEN" \
      -H "Content-Type: application/json" -X POST \
      -d "{\"name\":\"${user}-demo\",\"description\":\"demo\",\"expiresIn\":\"8h\"}" \
      "${H}/maas-api/v1/api-keys")
    key=$(echo "$resp" | jq -r '.key // empty' 2>/dev/null)
    [ -n "$key" ] && break
    sleep 5
  done
  echo "  Resolved subscription: $(echo "$resp" | jq -r '.subscription // "UNRESOLVED"' 2>/dev/null)"
  KEY=$(echo "$resp" | jq -r '.key // empty')
  [ -z "$KEY" ] && { echo "  no key issued: $(echo "$resp" | head -c 140)"; return 1; }
  return 0
}

allowed_for() {
  case "$1" in
    dwight-from-sales) echo "claude-opus-5-1 gpt-oss-120b nemotron-lightning terra-large-context" ;;
    andy-from-branch)  echo "terra-large-context" ;;
    lane-from-credit)  echo "gpt-oss-120b nemotron-lightning" ;;
    richard-from-developers) echo "kimi-k3 claude-opus-5-1" ;;
    gilfoyle-from-it)  echo "gpt-oss-120b kimi-k3 nemotron-lightning claude-opus-5-1 gemini-3-pro terra-large-context" ;;
    toby-from-risk)    echo "" ;;
    don-from-marketing) echo "claude-opus-5-1 gemini-3-pro" ;;
  esac
}

group_for() {
  case "$1" in
    dwight-from-sales) echo "fedaura-sales" ;;
    andy-from-branch)  echo "fedaura-branch" ;;
    lane-from-credit)  echo "fedaura-credit" ;;
    richard-from-developers) echo "fedaura-developers" ;;
    gilfoyle-from-it)  echo "fedaura-it" ;;
    toby-from-risk)    echo "fedaura-risk" ;;
    don-from-marketing) echo "fedaura-marketing" ;;
  esac
}

# ============================================================
# Scene 3 - the model list is the policy (one user per division)
# ============================================================

DEV1_KEY=""
for user in dwight-from-sales andy-from-branch lane-from-credit richard-from-developers gilfoyle-from-it toby-from-risk don-from-marketing; do
  grp=$(group_for "$user")
  printf '\n==============================\n'
  printf '=== %s (%s) ===\n' "$user" "$grp"
  printf '==============================\n'

  login_and_key "$user" || continue
  if [ "$user" = "richard-from-developers" ]; then DEV1_KEY="$KEY"; fi

  echo "  One inference per allowed model:"
  for model in $(allowed_for "$user"); do
    fire_one "$KEY" "$model"
  done
done

# ============================================================
# Scene 4 - the admin view (subscription list + hourly + monthly caps)
# ============================================================

printf '\n============================================================\n'
printf '=== Scene 4 - the admin view: caps are a property of cost ===\n'
printf '============================================================\n'
echo "  One subscription per division, per-model limits (hourly + monthly):"
oc get maassubscription -n models-as-a-service -o json 2>/dev/null | jq -r '
  .items[] | select(.metadata.name | startswith("fedaura-"))
  | "  \(.metadata.name):",
    (.spec.modelRefs[] | "    \(.name) (\(.namespace)): " + ([.tokenRateLimits[] | "\(.limit) tokens / \(.window)"] | join(" + ")))' \
  || echo "  (oc query failed - run as cluster-admin)"
echo
echo "  On-prem (self-hosted-models namespace) caps are generous - the GPUs are CAPEX."
echo "  Cloud (external-models namespace) caps are tight - rented per token."

# ============================================================
# Scene 5 - the developer's day (the IDE integration, copy-and-paste)
# ============================================================

printf '\n============================================================\n'
printf '=== Scene 5 - the developer'\''s day: copy URL + key ===\n'
printf '============================================================\n'
if [ -n "$DEV1_KEY" ]; then
  echo "  Provider name:        Red Hat AI"
  echo "  Base URL:             ${H}/v1"
  echo "  API key (richard-from-developers): ${DEV1_KEY}"
  echo "  Kimi K3 endpoint:     ${H}/self-hosted-models/kimi-k3/v1/chat/completions"
  echo "  gpt-oss 120B:         ${H}/self-hosted-models/gpt-oss-120b/v1/chat/completions"
  echo
  echo "  Note: on-prem dropdown IDs are tenancy-prefixed (publishers/<ns>/models/<served>) -"
  echo "        the cloud trio list as plain names. Root /v1 calls use the exact model ID."
  echo "  Live token meter (input and output counted):"
  curl -sk --max-time 30 -H "Authorization: Bearer $DEV1_KEY" \
    -H "Content-Type: application/json" -X POST \
    -d "{\"model\":\"publishers/self-hosted-models/models/kimi/k3\",\"messages\":[{\"role\":\"user\",\"content\":\"Explain rate limits in one sentence.\"}],\"max_tokens\":24}" \
    "${H}/v1/chat/completions" \
    | jq -r '"    prompt=\(.usage.prompt_tokens // 0) completion=\(.usage.completion_tokens // 0) total=\(.usage.total_tokens // 0) tokens"' 2>/dev/null
else
  echo "  richard-from-developers login failed - re-run to capture the scene 5 URL + key"
fi

# Scene 5 right pane: Dinesh's VS Code workbench - print the URL so the
# presenter can open it directly (no lookup on camera). The workbench has no
# Route of its own - the RHOAI gateway (GATEWAY_DOMAIN, the dashboard's
# own env) proxies it behind OAuth at /notebook/<project>/<workbench>.
WB_POD=$(oc get pod lenora-workbench-0 -n lenora-dev -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
if [ "$WB_POD" = "Running" ]; then
  WB_GW=$(oc get deploy rhods-dashboard -n redhat-ods-applications \
    -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="GATEWAY_DOMAIN")].value}' 2>/dev/null)
  WB_URL="https://${WB_GW}/notebook/lenora-dev/lenora-workbench"
  printf '\n=== Scene 5 - Dinesh%s workbench ===\n' "'s"
  echo "  Dinesh's Lenora workbench is running:"
  echo "  ${WB_URL}"
  echo "  (login as dinesh-from-developers; Zoo Code and the OpenCode CLI are pre-installed)"
fi

printf '\n=== Next ===\n'
echo "  ./warmup-cloud-quota.sh   # prepare scene 6 - burn IT's Opus quota for a real 429"
echo "  ./verify-fa-cap.sh        # prove the whole 7x6 matrix holds"
echo "  ./cleanup-demo.sh         # when done"
