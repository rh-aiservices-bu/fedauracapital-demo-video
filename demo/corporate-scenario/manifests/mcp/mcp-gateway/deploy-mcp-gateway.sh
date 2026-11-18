#!/usr/bin/env bash
# Fed Aura Capital: install the MCP Gateway (Tech Preview) and point it at the
# risk server.
#
# Scope note, so this is not mistaken for more than it is: the operator install
# below is scripted end to end. The broker wiring after it (MCPGatewayExtension,
# ReferenceGrant, Gateway listeners, MCPServerRegistration, HTTPRoute) is driven
# by the upstream guide, whose manifests are the authority:
#   https://rh-aiservices-bu.github.io/mcp-gateway-guide/
# 02-broker/ now ships the objects captured from the working demo cluster. Four
# of them differ from the guide because this runs on gatewayClassName:
# openshift-default rather than istio (Route service name, Authorino namespace,
# broker privateHost) or are missing from the guide entirely
# (80-envoyfilter-authn-ssl.yaml, without which every /mcp call 500s).
# It deliberately does NOT ship the risk server workload: ArgoCD app admin-mcp
# owns that with selfHeal=true. See 02-broker/README.md.
#
# What this demo established about the broker, which the guide does not stress:
#   - The broker speaks STREAMABLE-HTTP ONLY. An MCPServerRegistration pointed
#     at a legacy SSE server is rejected with "likely a legacy SSE server".
#     That is why the weather server runs a streamable-http shim (see
#     ../weather-streamable-http/) instead of the stock image.
#   - Registering the risk server federates its tools under a prefix, so the
#     six tools appear to clients as risk_calculate_dti, risk_calculate_ltv,
#     risk_evaluate_credit_risk, risk_assess_income_stability,
#     risk_assess_asset_sufficiency, risk_generate_risk_recommendation.
#   - The HTTPRoute for a federated server needs the label mcp-server: "true"
#     and a hostname under the gateway's listener suffix (*.mcp.local in the
#     guide, e.g. risk-server.mcp.local).
#
# Usage:
#   ./deploy-mcp-gateway.sh              # install the operator, then apply 02-broker/ if present
#   ./deploy-mcp-gateway.sh --operator   # operator only
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
NS=${NS:-mcp-gateway}
CSV_TIMEOUT=${CSV_TIMEOUT:-600}

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }

# The 02-broker manifests carry CHANGE_ME_DOMAIN for the hostnames that are
# cluster-specific (gateway listener, Route, Keycloak issuer).
DOMAIN=${DOMAIN:-$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}' 2>/dev/null)}
[ -n "$DOMAIN" ] || { echo "could not read the cluster ingress domain"; exit 1; }

echo "=== 1. MCP Gateway operator ==="
oc apply -f "${HERE}/01-operator/namespace.yaml" || exit 1
oc apply -f "${HERE}/01-operator/operatorgroup.yaml" || exit 1
oc apply -f "${HERE}/01-operator/subscription.yaml" || exit 1

echo "waiting for the CSV to reach Succeeded (max ${CSV_TIMEOUT}s)..."
waited=0
while [ "$waited" -lt "$CSV_TIMEOUT" ]; do
  csv=$(oc get csv -n "$NS" -o jsonpath='{range .items[?(@.spec.displayName)]}{.metadata.name}{" "}{.status.phase}{"\n"}{end}' 2>/dev/null | grep -i 'mcp-gateway' | head -1)
  phase=$(echo "$csv" | awk '{print $2}')
  name=$(echo "$csv" | awk '{print $1}')
  if [ "$phase" = "Succeeded" ]; then echo "  ${name}: Succeeded"; break; fi
  [ -n "${name:-}" ] && printf '\r  %s: %s (%ss)' "$name" "${phase:-pending}" "$waited"
  sleep 10; waited=$((waited + 10))
done
echo
if [ "$waited" -ge "$CSV_TIMEOUT" ]; then
  echo "  CSV did not reach Succeeded. Check: oc get csv,ip,sub -n ${NS}"
  exit 1
fi

# The CRDs are what the next step needs, so confirm they landed.
echo
echo "CRDs now available:"
oc get crd -o name 2>/dev/null | grep -E 'mcp\.kuadrant\.io' | sed 's/^/  /' || echo "  none found under mcp.kuadrant.io"

[ "${1:-}" = "--operator" ] && exit 0

echo
echo "=== 2. broker wiring ==="
if [ -d "${HERE}/02-broker" ] && [ -n "$(ls -A "${HERE}/02-broker" 2>/dev/null)" ]; then
  for f in $(ls "${HERE}/02-broker"/*.yaml 2>/dev/null | sort); do
    echo "  applying $(basename "$f")"
    sed "s|CHANGE_ME_DOMAIN|${DOMAIN}|g" "$f" | oc apply -f - || exit 1
  done
  echo
  echo "registrations:"
  oc get mcpserverregistration -A 2>/dev/null | sed 's/^/  /' || true
else
  cat <<'TXT'
  02-broker/ is empty, so nothing was applied.

  Take the manifests from the guide and drop them in, in this order:
    10-mcpgatewayextension.yaml   MCPGatewayExtension, attaches the broker to the Gateway
    20-referencegrant.yaml        lets the gateway namespace reach the server's Service
    30-gateway-listeners.yaml     adds the mcp / mcps listeners (*.mcp.local)
    40-httproute-risk.yaml        label mcp-server: "true", host risk-server.mcp.local
    50-mcpserverregistration.yaml the risk server, tool prefix risk_

    https://rh-aiservices-bu.github.io/mcp-gateway-guide/

  Then re-run this script, or: oc apply -f 02-broker/
TXT
fi
