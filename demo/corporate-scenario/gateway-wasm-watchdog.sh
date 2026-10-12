#!/usr/bin/env bash
# Fed Aura Capital: detect and heal the gateway's fail-closed WASM shim.
#
# Failure mode (2026-10-02): the RHOAI dashboard throws "Error loading API keys
# / unknown error when invoking maas-api (unmarshall): unexpected end of JSON
# input" and EVERY /maas-api/* call 503s with an EMPTY body at ~250ms. This is
# NOT maas-api and NOT the 200ms auth timeout (that variant answers with a
# plain-text "Internal Server Error." body — the 2026-09-29 flake, RHOAIENG-
# 71638). Chain, verified live: the gateway's `kuadrant-wasm-shim` plugin
# binary is fetched at pod start from
#   http://kuadrant-operator-wasm.openshift-operators.svc:8082/plugin.wasm
# (served by the kuadrant-operator pod itself). The rhcl 1.4.3 operator pod
# liveness-flaps on its 1s-timeout probes — chronic on this 1-node cluster —
# and a gateway pod restart landing in one of its dead windows hits Envoy's
# remote-datasource retry limit (~20s) and gives up PERMANENTLY:
#   critical envoy wasm Plugin kuadrant-wasm-shim failed to load
#   warning ... Retry limit exceeded for fetching data from remote data source
# -> fail-closed 503s on every /maas-api/* call until the gateway is restarted
# during an operator up-window. Envoy only re-fetches at config apply, so the
# broken state persists until a restart; that restart is what this script does,
# with an operator-up wait so it does not restart into another dead window.
# NOTE (2026-10-05, z4rgm / OCP 4.22-era): healthy pods ALSO log
# 'createWasm: failed to load (in progress)/(cached)' at startup — the shim
# lazy-loads on the first request and the auth chain works (201/200 verified
# live). The detection below keys on Envoy's give-up line, not the startup
# lines, so a healthy pod never trips it.
#
# Usage:
#   ./gateway-wasm-watchdog.sh            # diagnose, heal once if the wasm
#                                         #   signature is present
#   ./gateway-wasm-watchdog.sh --check    # diagnose only, no changes
#                                         #   (exit 2 = wasm signature, 1 = other)
#   ./gateway-wasm-watchdog.sh --watch    # poll every INTERVAL seconds and
#                                         #   self-heal — run it on a shoot day
#   INTERVAL=30 ATTEMPTS=4 ./gateway-wasm-watchdog.sh --watch
set -uo pipefail

GATEWAY_NS=${GATEWAY_NS:-openshift-ingress}
GATEWAY_DEPLOY=${GATEWAY_DEPLOY:-maas-default-gateway-openshift-default}
GW_SELECTOR="gateway.networking.k8s.io/gateway-name=maas-default-gateway"
OPERATOR_NS=${OPERATOR_NS:-openshift-operators}
OPERATOR_DEPLOY=${OPERATOR_DEPLOY:-kuadrant-operator-controller-manager}
WASM_SVC=${WASM_SVC:-kuadrant-operator-wasm}
INTERVAL=${INTERVAL:-60}          # --watch poll interval, seconds
ATTEMPTS=${ATTEMPTS:-3}           # heal attempts before giving up (one-shot mode)
WAIT_OPERATOR=${WAIT_OPERATOR:-300}  # seconds to wait for an operator up-window
PROBE_PATH=${PROBE_PATH:-/maas-api/v1/models}

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }
CLUSTER_DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')
ROUTE_HOST=$(oc get route maas-default-gateway-https -n "$GATEWAY_NS" -o jsonpath='{.spec.host}' 2>/dev/null)
if [ -n "${ROUTE_HOST:-}" ]; then
  MAAS_URL=${MAAS_URL:-"https://${ROUTE_HOST}"}
else
  # ingresses.config/cluster .spec.domain already carries the apps. prefix
  # (apps.<cluster>.<base>), same as every other script here - no passthrough
  # Route exists on cloud clusters, where the Gateway gets a real LB.
  MAAS_URL=${MAAS_URL:-"https://maas.${CLUSTER_DOMAIN}"}
fi

newest_gw_pod() {
  local i pod
  for i in 1 2 3 4 5; do
    pod=$(oc get pod -n "$GATEWAY_NS" -l "$GW_SELECTOR" \
      -o jsonpath='{range .items[*]}{.metadata.creationTimestamp}{" "}{.metadata.name}{"\n"}{end}' 2>/dev/null \
      | sort | tail -1 | awk '{print $2}')
    [ -n "$pod" ] && { echo "$pod"; return 0; }
    sleep 3
  done
  return 1
}

# probe -> "<http_code> <body_bytes>" (or "000 0" when unreachable)
probe() {
  local tk
  tk="Authorization: Bearer $(oc whoami -t 2>/dev/null)"
  curl -sk -o /dev/null -w '%{http_code} %{size_download}' --max-time 15 \
    -H "$tk" "${MAAS_URL}${PROBE_PATH}" 2>/dev/null || echo "000 0"
}

# wasm_signature -> 0 when the current gateway pod's shim GAVE UP loading
wasm_signature() {
  local pod retry
  pod=$(newest_gw_pod)
  [ -n "$pod" ] || return 1
  # Healthy pods log 'createWasm: failed to load (in progress)/(cached)' at
  # startup and then lazy-load the shim on the first request (verified on
  # z4rgm 2026-10-05) — those lines are NOT a failure. The permanent break is
  # Envoy's give-up line (its ~20s remote-fetch retry limit).
  retry=$(oc logs -n "$GATEWAY_NS" "$pod" -c istio-proxy --tail=200 2>/dev/null \
    | grep -c 'Retry limit exceeded for fetching data from remote data source')
  [ "${retry:-0}" -ge 1 ]
}

# wait for the kuadrant-operator to be Ready AND its wasm endpoint registered
wait_operator() {
  local waited=0 ready ep
  while [ "$waited" -lt "$WAIT_OPERATOR" ]; do
    ready=$(oc get deploy "$OPERATOR_DEPLOY" -n "$OPERATOR_NS" \
      -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
    ep=$(oc get endpoints "$WASM_SVC" -n "$OPERATOR_NS" \
      -o jsonpath='{.subsets[0].addresses[*].ip}' 2>/dev/null)
    if [ "${ready:-0}" -ge 1 ] && [ -n "$ep" ]; then return 0; fi
    sleep 10; waited=$((waited + 10))
  done
  return 1
}

# heal -> 0 when the shim is loaded and the maas-api probe answers 200 again
heal() {
  local attempt=1 pod fails code
  while [ "$attempt" -le "$ATTEMPTS" ]; do
    echo "heal attempt ${attempt}/${ATTEMPTS}: waiting for a kuadrant-operator up-window (max ${WAIT_OPERATOR}s)..."
    if ! wait_operator; then
      echo "  operator never served ${WASM_SVC} within ${WAIT_OPERATOR}s"
      return 1
    fi
    oc rollout restart deploy/"$GATEWAY_DEPLOY" -n "$GATEWAY_NS" || return 1
    oc rollout status deploy/"$GATEWAY_DEPLOY" -n "$GATEWAY_NS" --timeout=180s || return 1
    echo "  rolled out; waiting 30s for the wasm fetch (its retry limit is ~20s)..."
    sleep 30
    pod=$(newest_gw_pod || true)
    fails="n/a"
    if [ -n "${pod:-}" ]; then
      fails=$(oc logs -n "$GATEWAY_NS" "$pod" -c istio-proxy --tail=100 2>/dev/null \
        | grep -c 'kuadrant-wasm-shim failed to load')
    fi
    code=$(probe | awk '{print $1}')
    if [ "$code" = "200" ]; then
      # a 200 can only come through the wasm auth chain, so 200 is the proof;
      # the log-line count is diagnostic color
      if [ -n "${pod:-}" ] && [ "${fails:-1}" -eq 0 ]; then
        echo "  shim loaded, maas-api answers 200 — healed (pod: ${pod})"
      else
        echo "  maas-api answers 200 — healed (shim chain working; pod log state: ${fails})"
      fi
      return 0
    fi
    echo "  still broken (HTTP ${code:-?}, ${fails:-?} shim load failures) — the operator likely died mid-fetch; retrying"
    attempt=$((attempt + 1))
    sleep 15
  done
  echo "  gave up after ${ATTEMPTS} attempts"
  return 1
}

diagnose() { # prints status; sets WASM_SIG / HTTP_CODE / BODY globals
  local out
  out=$(probe)
  HTTP_CODE=${out%% *}
  BODY_BYTES=${out#* }
  WASM_SIG=0
  if [ "$HTTP_CODE" = "200" ]; then
    return 0
  fi
  if wasm_signature; then
    WASM_SIG=1
  fi
  return 1
}

case "${1:-}" in
  --check)
    echo "=== Fed Aura gateway wasm watchdog (check) ==="
    echo "  route: ${MAAS_URL}"
    if diagnose; then
      echo "healthy: ${PROBE_PATH} -> 200 (${BODY_BYTES} bytes)"
      exit 0
    fi
    if [ "$WASM_SIG" = "1" ]; then
      echo "BROKEN: ${PROBE_PATH} -> ${HTTP_CODE} with empty body + wasm shim retry-limit give-up"
      echo "fix: ${GATEWAY_DEPLOY} must be restarted during a kuadrant-operator up-window:"
      echo "  ./gateway-wasm-watchdog.sh"
      exit 2
    fi
    echo "unhealthy (${HTTP_CODE}) but NOT the wasm signature — check the body:"
    curl -sk --max-time 15 -H "Authorization: Bearer $(oc whoami -t)" "${MAAS_URL}${PROBE_PATH}" | head -c 200
    echo
    echo "plain-text 'Internal Server Error.' body = the 200ms auth-timeout flake:"
    echo "  check AUTH_SERVICE_TIMEOUT=2s on subscription rhcl-operator, then restart the gateway + deploy/authorino -n kuadrant-system"
    exit 1
    ;;
  --watch)
    echo "=== Fed Aura gateway wasm watchdog (watch, every ${INTERVAL}s) ==="
    echo "  route: ${MAAS_URL}"
    while true; do
      if diagnose; then
        echo "$(date +%H:%M:%S) healthy (${BODY_BYTES} bytes)"
      elif [ "$WASM_SIG" = "1" ]; then
        echo "$(date +%H:%M:%S) wasm shim failed to load — healing"
        heal || true
        sleep 60
      else
        echo "$(date +%H:%M:%S) unhealthy (${HTTP_CODE}), not the wasm signature — leaving it alone"
      fi
      sleep "$INTERVAL"
    done
    ;;
  "")
    echo "=== Fed Aura gateway wasm watchdog ==="
    echo "  route: ${MAAS_URL}"
    if diagnose; then
      echo "healthy: ${PROBE_PATH} -> 200 (${BODY_BYTES} bytes) — nothing to do"
      exit 0
    fi
    if [ "$WASM_SIG" != "1" ]; then
      echo "unhealthy (${HTTP_CODE}) but NOT the wasm signature — not restarting; run with --check for guidance"
      exit 1
    fi
    echo "BROKEN: ${PROBE_PATH} -> ${HTTP_CODE} + wasm shim retry-limit give-up — healing"
    heal
    ;;
  *)
    echo "usage: $0 [--check|--watch]" >&2
    exit 64
    ;;
esac
