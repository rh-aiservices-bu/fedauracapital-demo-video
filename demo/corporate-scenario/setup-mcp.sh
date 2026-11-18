#!/usr/bin/env bash
# Fed Aura Capital: the MCP half of the demo - servers, catalog, registry and
# (optionally) the MCP Gateway.
#
# Four separate things that are easy to confuse, in the order they must happen:
#
#   1. DEPLOYMENT  MCPServer CRs. The operator proves each endpoint with a
#                  streamable-http `initialize` handshake before it reports
#                  Ready, so a server that only speaks legacy SSE can never go
#                  green - see manifests/mcp/weather-streamable-http/.
#   2. CATALOG     a custom catalog source, so the two servers appear in
#                  AI hub > MCP servers > Catalog with logos, tools and the
#                  runtime args the Deploy dialog prefills.
#   3. REGISTRY    MLflow-backed entries + versions, then an access endpoint,
#                  which is what makes a server usable from the playground.
#   4. GATEWAY     optional, Tech Preview: one broker in front of the servers.
#
# Usage:
#   ./setup-mcp.sh                     # 1 + 2 + 3 in lenora-dev
#   ./setup-mcp.sh --with-gateway      # also install the MCP Gateway operator
#   ./setup-mcp.sh --only deployment   # one stage: deployment|catalog|registry|gateway
#   NS=some-project ./setup-mcp.sh
set -uo pipefail

NS=${NS:-lenora-dev}
HERE=$(cd "$(dirname "$0")" && pwd)
MCP="${HERE}/manifests/mcp"
ONLY=""
WITH_GATEWAY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --with-gateway) WITH_GATEWAY=1 ;;
    --only) shift; ONLY=${1:-} ;;
    -h|--help) sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^#\{1\}//; s/^ //'; exit 0 ;;
    *) echo "unknown flag: $1" >&2; exit 64 ;;
  esac
  shift
done

case "${ONLY}" in
  ""|deployment|catalog|registry|gateway) ;;
  *) echo "--only must be one of: deployment, catalog, registry, gateway (got '${ONLY}')" >&2; exit 64 ;;
esac

run_stage() { [ -z "$ONLY" ] || [ "$ONLY" = "$1" ]; }

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }
oc get ns "$NS" >/dev/null 2>&1 || { echo "namespace ${NS} does not exist"; exit 1; }

echo "=== Fed Aura MCP setup (namespace: ${NS}) ==="
echo

# ---------------------------------------------------------------- 1. deployment
if run_stage deployment; then
  echo "--- 1/4 MCP server deployments ---"

  # risk: plain image, but `arguments` is mandatory (no ENTRYPOINT in the image)
  sed "s/namespace: lenora-dev/namespace: ${NS}/" "${MCP}/mcpserver-risk.yaml" | oc apply -f - || exit 1

  # weather: stock image + streamable-http shim from a ConfigMap
  NS="$NS" "${MCP}/weather-streamable-http/apply-weather-mcp.sh" "$NS" || exit 1

  echo
  echo "waiting for both to report Ready..."
  for name in mcp-risk-server mcp-weather; do
    ready=""
    for _ in $(seq 1 24); do
      ready=$(oc get mcpserver "$name" -n "$NS" \
        -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
      [ "$ready" = "True" ] && break
      sleep 5
    done
    if [ "$ready" = "True" ]; then
      oc get mcpserver "$name" -n "$NS" -o jsonpath='  '"$name"': Ready ({.status.serverInfo.name} {.status.serverInfo.version}, protocol {.status.serverInfo.protocolVersion}) at {.status.address.url}{"\n"}'
    else
      echo "  ${name}: NOT Ready -"
      oc get mcpserver "$name" -n "$NS" \
        -o jsonpath='    {.status.conditions[?(@.type=="Ready")].message}{"\n"}' 2>/dev/null
    fi
  done
  echo
fi

# ------------------------------------------------------------------- 2. catalog
if run_stage catalog; then
  echo "--- 2/4 custom MCP catalog source ---"
  "${MCP}/apply-mcp-catalog.sh" || exit 1
  echo
fi

# ------------------------------------------------------------------ 3. registry
if run_stage registry; then
  echo "--- 3/4 MCP registry ---"
  "${MCP}/registry/register-mcp-servers.sh" "$NS" || echo "  (registry step incomplete - see output above)"
  echo
fi

# ------------------------------------------------------------------- 4. gateway
if [ "$WITH_GATEWAY" = "1" ] || [ "$ONLY" = "gateway" ]; then
  echo "--- 4/4 MCP Gateway (Tech Preview) ---"
  "${MCP}/mcp-gateway/deploy-mcp-gateway.sh" || exit 1
  echo
fi

echo "=== where to look ==="
D=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')
echo "  catalog     https://rh-ai.${D}/ai-hub/mcp-servers/catalog"
echo "  registry    https://rh-ai.${D}/ai-hub/mcp-servers/registry?workspace=${NS}"
echo "  deployments https://rh-ai.${D}/ai-hub/mcp-servers/deployments/${NS}"
echo "  sources     https://rh-ai.${D}/settings/mcp-resources/mcp-catalog"
