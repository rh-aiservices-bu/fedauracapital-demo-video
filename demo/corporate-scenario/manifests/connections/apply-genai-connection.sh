#!/usr/bin/env bash
# Make the workshop's fed-aura-ogx-connection visible in the RHOAI dashboard.
#
# The GitOps that creates that Secret gives it no dashboard labels, so the
# Connections list never showed it - for any user, not just the demo users. The
# dashboard lists a Secret as a connection only when it carries
#   label       opendatahub.io/dashboard: "true"
#   annotation  opendatahub.io/connection-type-ref: <a connection type>
#
# RHOAI ships only s3, oci-v1 and uri-v1, and the secret's fields
# (OGX_CLIENT_BASE_URL + OGX_CLIENT_API_KEY) match none of them, so this also
# declares a "Gen AI Stack (ogx)" connection type.
#
# Usage:
#   ./apply-genai-connection.sh                 # wksp-user1
#   ./apply-genai-connection.sh wksp-user1 wksp-user2 wksp-user3 wksp-user4
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
NSS=${@:-wksp-user1}

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }

echo "=== connection type ==="
oc apply -f "$HERE/genai-stack-connection-type.yaml" || exit 1

for ns in $NSS; do
  if ! oc get secret fed-aura-ogx-connection -n "$ns" >/dev/null 2>&1; then
    echo "  ${ns}: no fed-aura-ogx-connection, skipped"
    continue
  fi
  oc patch secret fed-aura-ogx-connection -n "$ns" --type merge -p '{
    "metadata": {
      "labels": {"opendatahub.io/dashboard": "true", "opendatahub.io/managed": "true"},
      "annotations": {
        "opendatahub.io/connection-type": "genai-stack-v1",
        "opendatahub.io/connection-type-ref": "genai-stack-v1",
        "opendatahub.io/connection-type-protocol": "uri",
        "openshift.io/display-name": "Fed Aura Gen AI Stack"
      }
    }
  }' >/dev/null 2>&1 && echo "  ${ns}: labelled" || echo "  ${ns}: PATCH FAILED"
done

echo
echo "=== what the dashboard will list (per namespace) ==="
for ns in $NSS; do
  echo "  ${ns}:"
  oc get secret -n "$ns" -l opendatahub.io/dashboard=true \
    -o custom-columns='NAME:.metadata.name,TYPE:.metadata.annotations.opendatahub\.io/connection-type-ref' --no-headers 2>/dev/null | sed 's/^/    /'
done

cat <<'TXT'

NOTE: these Secrets are ArgoCD-managed (app ogx-user<N>). The labels survive only
while that app's selfHeal is off, because the labels are not in git. The durable
fix belongs in rhpds/rhai-features-workshop.
TXT
