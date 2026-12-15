#!/usr/bin/env bash
# Create the weather MCP server (streamable-http) in a namespace.
#
# Two objects: a ConfigMap holding server.js, and the MCPServer that mounts it.
# See mcpserver-weather.yaml for why the shim exists.
#
# Usage:
#   ./apply-weather-mcp.sh [namespace]      # default: lenora-dev
set -uo pipefail

NS=${1:-${NS:-lenora-dev}}
HERE=$(cd "$(dirname "$0")" && pwd)

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }
command -v node >/dev/null 2>&1 && node --check "$HERE/server.js" || true

echo "Creating the weather MCP server in ${NS}"

# ConfigMap with the server source. --dry-run|apply so it is re-runnable.
oc create configmap weather-mcp-src -n "$NS" \
  --from-file=server.js="$HERE/server.js" \
  --dry-run=client -o yaml | oc apply -f - || exit 1

sed "s/namespace: lenora-dev/namespace: ${NS}/" "$HERE/mcpserver-weather.yaml" | oc apply -f - || exit 1

echo
echo "waiting for the MCP handshake (the stock SSE image fails here; the shim should not)..."
# RHOAI 3.6 has no `Ready` condition on MCPServer - it reports Accepted,
# Available, Verified, NetworkPolicyRestricted and PolicyEnforced. `Verified` is
# the handshake this loop is actually waiting for. Keep `Ready` as a fallback so
# this still works on anything that does publish it.
for i in $(seq 1 60); do
  ready=$(oc get mcpserver mcp-weather -n "$NS" \
    -o jsonpath='{.status.conditions[?(@.type=="Verified")].status}' 2>/dev/null)
  [ "$ready" = "True" ] || ready=$(oc get mcpserver mcp-weather -n "$NS" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)
  if [ "$ready" = "True" ]; then
    echo "  handshake verified after ~$((i*5))s"
    oc get mcpserver mcp-weather -n "$NS" \
      -o jsonpath='  serverInfo: {.status.serverInfo.name} {.status.serverInfo.version} (protocol {.status.serverInfo.protocolVersion}){"\n"}  address:    {.status.address.url}{"\n"}'
    exit 0
  fi
  sleep 5
done

echo "  NOT verified after 300s - conditions:"
oc get mcpserver mcp-weather -n "$NS" \
  -o jsonpath='{range .status.conditions[*]}  {.type}={.status} {.reason} {.message}{"\n"}{end}'
exit 1
