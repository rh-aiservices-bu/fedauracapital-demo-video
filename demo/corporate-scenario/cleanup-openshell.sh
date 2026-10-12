#!/usr/bin/env bash
# Remove everything setup-openshell.sh created.
#
# Leaves the Lenora workbench and the rest of the Fed Aura demo alone - this
# only unwinds the OpenShell beat, so ./cleanup-demo.sh stays the way to tear
# down the whole demo. The two are independent and either order works.
#
# Order matters in one place: the sandboxes are deleted through the GATEWAY
# first, while it is still running. Deleting the Helm release first orphans the
# Sandbox objects, and then the only way out is editing finalizers by hand.
#
# Usage:
#   ./cleanup-openshell.sh              # sandboxes, gateway, config, RBAC
#   ./cleanup-openshell.sh --operator   # also remove the Agent Sandbox operator
#
# The operator is CLUSTER-SCOPED and shared, so it is opt-in: removing it takes
# the sandboxes.agents.x-k8s.io CRD away from every namespace, not just this one.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
NS="${NS:-lenora-dev}"
WORKBENCH_POD="${WORKBENCH_POD:-lenora-workbench-0}"
WORKBENCH_CTR="${WORKBENCH_CTR:-lenora-workbench}"
SANDBOXES="opencode-open opencode-secured"

say() { printf '==> %s\n' "$*"; }

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }

wb() { oc exec -n "$NS" "$WORKBENCH_POD" -c "$WORKBENCH_CTR" -- bash -lc "$1" 2>/dev/null; }

say "Deleting the sandboxes through the gateway (while it still exists)"
if oc get pod "$WORKBENCH_POD" -n "$NS" >/dev/null 2>&1; then
  for S in $SANDBOXES; do
    wb "openshell sandbox delete ${S}" | sed 's/^/  /' || true
  done
else
  echo "  workbench pod is gone - falling back to deleting the Sandbox objects directly"
fi

# Whatever the gateway did not clean up (or could not, if the workbench was
# already deleted), remove by object. --ignore-not-found keeps this idempotent.
say "Removing any leftover Sandbox objects"
for S in $SANDBOXES; do
  oc delete "sandboxes.agents.x-k8s.io/default--${S}" -n "$NS" --ignore-not-found 2>&1 | sed 's/^/  /'
done

say "Removing the OpenShell gateway Helm release"
helm uninstall openshell --namespace "$NS" 2>&1 | sed 's/^/  /' || echo "  release not found"

say "Removing gateway state, policies and the minted MaaS key"
oc -n "$NS" delete configmap openshell-policies --ignore-not-found 2>&1 | sed 's/^/  /'
oc -n "$NS" delete secret openshell-jwt-keys openshell-maas-key --ignore-not-found 2>&1 | sed 's/^/  /'
# The chart annotates its credential key-encryption-key with
# helm.sh/resource-policy: keep, so `helm uninstall` deliberately leaves it -
# the chart's intent is that provider credentials stored in the gateway stay
# decryptable across a reinstall. Nothing else survives this script, so keeping
# a KEK for ciphertext that is already gone is just a stray Secret.
oc -n "$NS" delete secret openshell-credential-storage-key-encryption-key --ignore-not-found 2>&1 | sed 's/^/  /'
# The chart's StatefulSet PVC is not removed by helm uninstall.
oc -n "$NS" delete pvc openshell-data-openshell-0 --ignore-not-found 2>&1 | sed 's/^/  /'
oc -n "$NS" delete networkpolicy openshell-gateway-allow-namespace --ignore-not-found 2>&1 | sed 's/^/  /'
# The gateway creates two more NetworkPolicies AT RUNTIME to fence sandbox pods
# (openshell-sandbox-supervisors / openshell-sandbox-workloads). They carry no
# ownerReferences and Helm never knew about them, so neither `helm uninstall`
# nor deleting the sandboxes removes them. Delete by the label the gateway
# stamps on them, which is version-proof if the names ever change.
oc -n "$NS" delete networkpolicy -l openshell.ai/managed-by=openshell --ignore-not-found 2>&1 | sed 's/^/  /'

say "Removing the workbench RBAC and the CLI install Job"
oc -n "$NS" delete rolebinding workbench-read-openshell-config --ignore-not-found 2>&1 | sed 's/^/  /'
oc -n "$NS" delete role workbench-read-openshell-config --ignore-not-found 2>&1 | sed 's/^/  /'
oc -n "$NS" delete job lenora-openshell-cli --ignore-not-found 2>&1 | sed 's/^/  /'
# Legacy name from an earlier iteration of this repo - harmless if absent.
oc -n "$NS" delete rolebinding lenora-workbench-openshell-view --ignore-not-found >/dev/null 2>&1

say "Revoking the privileged SCC from the openshell-sandbox ServiceAccount"
oc adm policy remove-scc-from-user privileged -z openshell-sandbox -n "$NS" 2>&1 | sed 's/^/  /' || true

# The openshell CLI and its gateway registration live on the workbench PVC, so
# they survive this script by design: the PVC belongs to the Lenora workbench
# and is cleanup-demo.sh's to delete. Remove just our own additions.
if oc get pod "$WORKBENCH_POD" -n "$NS" >/dev/null 2>&1; then
  say "Removing the CLI and gateway registration from the workbench PVC"
  wb 'rm -f "$HOME/bin/openshell"; rm -rf "$HOME/.config/openshell" "$HOME/.local/share/openshell"; rm -rf /tmp/osh-stage; rm -f "$HOME"/policy*.yaml; echo "  removed"' | sed 's/^/  /'
fi

if [ "${1:-}" = "--operator" ]; then
  say "Removing the Agent Sandbox operator (cluster-scoped)"
  oc -n openshift-operators delete subscription agent-sandbox-operator --ignore-not-found 2>&1 | sed 's/^/  /'
  CSV=$(oc -n openshift-operators get csv -o name 2>/dev/null | grep agent-sandbox || true)
  [ -n "$CSV" ] && oc -n openshift-operators delete "$CSV" --ignore-not-found 2>&1 | sed 's/^/  /'
  echo "  note: the sandboxes.agents.x-k8s.io CRD is left in place - deleting a CRD"
  echo "        deletes every Sandbox on the cluster, so that stays a manual call:"
  echo "        oc delete crd sandboxes.agents.x-k8s.io"
fi

echo
say "Remaining in ${NS}"
oc -n "$NS" get pods,svc,configmap,secret 2>/dev/null | grep -i openshell | sed 's/^/  /' || echo "  nothing OpenShell-related left"
echo
echo "Cleanup complete. The Lenora workbench and the rest of the demo were not touched."
