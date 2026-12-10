#!/usr/bin/env bash
# Build, push and deploy the MCP Gateway test UI with MLflow tracing.
#
# Usage:
#   ./build-and-deploy.sh                      # build + push + deploy
#   SKIP_BUILD=1 ./build-and-deploy.sh         # deploy only
#   IMAGE=quay.io/you/mcp-gateway-ui:tag ./build-and-deploy.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
NS=${NS:-lenora-dev}
IMAGE=${IMAGE:-quay.io/rcarrata/mcp-gateway-ui:fedaura-mlflow}

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }
DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')
MCP_URL=${MCP_URL:-"https://mcp.${DOMAIN}"}

# Discover the Keycloak issuer from the cluster's OpenID identity provider so
# the sidebar is prefilled. Falls back to empty, which just leaves the field
# blank instead of shipping a wrong default.
KEYCLOAK_ISSUER=${KEYCLOAK_ISSUER:-$(oc get oauth cluster \
  -o jsonpath='{.spec.identityProviders[?(@.type=="OpenID")].openID.issuer}' 2>/dev/null)}

if [ "${SKIP_BUILD:-0}" != "1" ]; then
  echo "=== build ${IMAGE} (linux/amd64) ==="
  # --platform matters: the cluster is x86_64 and this is often built on arm64
  podman build --platform linux/amd64 -t "$IMAGE" -f "$HERE/Containerfile" "$HERE" || exit 1
  podman push "$IMAGE" || exit 1
fi

echo "=== deploy into ${NS} (gateway ${MCP_URL}) ==="
sed -e "s|CHANGE_ME_ISSUER|${KEYCLOAK_ISSUER}|" \
    -e "s|CHANGE_ME|${MCP_URL}|" \
    -e "s|namespace: lenora-dev|namespace: ${NS}|g" \
    -e "s|quay.io/rcarrata/mcp-gateway-ui:fedaura-mlflow|${IMAGE}|" \
    "$HERE/deployment.yaml" | oc apply -f - || exit 1

oc rollout restart deploy/mcp-gateway-ui -n "$NS" >/dev/null 2>&1
oc rollout status deploy/mcp-gateway-ui -n "$NS" --timeout=300s || exit 1

echo
echo "UI:      https://$(oc get route mcp-gateway-ui -n "$NS" -o jsonpath='{.spec.host}')"
echo "Gateway: ${MCP_URL}/mcp"
echo "Issuer:  ${KEYCLOAK_ISSUER:-(not discovered - fill the field by hand)}"
echo "MLflow:  https://rh-ai.${DOMAIN}/develop-train/mlflow/experiments?workspace=${NS}"
echo
echo "The gateway requires a token (AuthPolicy mcp-auth-policy): in the sidebar"
echo "tick 'Enable Authentication', then either fetch a Keycloak token or paste"
echo "an OpenShift one from 'oc whoami -t'."
