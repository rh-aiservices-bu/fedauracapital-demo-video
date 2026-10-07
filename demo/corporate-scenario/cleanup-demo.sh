#!/usr/bin/env bash
# Remove everything setup-demo.sh created.
#
# Deletes CRs before namespaces to avoid finalizer blocks.
# The base simulator model (facebook-opt-125m-simulated) and the shipped
# subscriptions stay exactly as setup-maas.sh left them. setup-demo.sh removes
# the shipped simulator-access policy to hide the base model from the demo
# model lists - this script restores it from the repo's shipped manifest.
#
# Usage:
#   ./cleanup-demo.sh
#   OAUTH_BACKUP=/path/oauth-cluster.backup.yaml ./cleanup-demo.sh
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

USERS_SALES=(dwight-from-sales jim-from-sales)
USERS_BRANCH=(andy-from-branch pete-from-branch)
USERS_CREDIT=(lane-from-credit oscar-from-credit)
USERS_DEVELOPERS=(richard-from-developers dinesh-from-developers)
USERS_IT=(gilfoyle-from-it jared-from-it)
USERS_RISK=(toby-from-risk angela-from-risk)
USERS_MARKETING=(don-from-marketing peggy-from-marketing)
ALL_USERS=("${USERS_SALES[@]}" "${USERS_BRANCH[@]}" "${USERS_CREDIT[@]}" \
  "${USERS_DEVELOPERS[@]}" "${USERS_IT[@]}" "${USERS_RISK[@]}" "${USERS_MARKETING[@]}")

GROUPS="fedaura-sales fedaura-branch fedaura-credit fedaura-developers fedaura-it fedaura-risk fedaura-marketing"

SECRET=fedaura-htpasswd
IDP=fedaura-demo

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }

echo "==> Removing subscriptions"
oc delete -f "${DIR}/manifests/subscriptions.yaml" --ignore-not-found 2>&1 | sed 's/^/  /'

echo "==> Removing auth policies"
oc delete -f "${DIR}/manifests/auth-policies.yaml" --ignore-not-found 2>&1 | sed 's/^/  /'
echo "==> Restoring the shipped simulator-access policy (hidden by setup-demo.sh)"
oc apply -f "${DIR}/../../manifests/05-maas-models/simulator/maas/maas-auth-policy.yaml" 2>&1 | sed 's/^/  /' || true

echo "==> Removing MaaSModelRef resources"
oc delete -f "${DIR}/manifests/maas-models.yaml" --ignore-not-found 2>&1 | sed 's/^/  /'

echo "==> Removing on-prem LLMInferenceService and external cloud model resources"
oc delete -f "${DIR}/manifests/models-onprem.yaml" --ignore-not-found 2>&1 | sed 's/^/  /'
oc delete -f "${DIR}/manifests/models-cloud-external.yaml" --ignore-not-found 2>&1 | sed 's/^/  /'
oc delete secret fedaura-cloud-key -n external-models --ignore-not-found 2>&1 | sed 's/^/  /'

echo "==> Removing self-hosted-models and external-models namespaces"
oc delete -f "${DIR}/manifests/namespace-external-models.yaml" --ignore-not-found 2>&1 | sed 's/^/  /'

echo "==> Removing the Lenora workbench (CRs before the namespaces)"
oc delete notebook lenora-workbench -n lenora-dev --ignore-not-found 2>&1 | sed 's/^/  /'
oc delete job lenora-seed -n lenora-dev --ignore-not-found 2>&1 | sed 's/^/  /'
oc delete pvc lenora-workbench -n lenora-dev --ignore-not-found 2>&1 | sed 's/^/  /'
oc delete rolebinding lenora-workbench-users -n lenora-dev --ignore-not-found 2>&1 | sed 's/^/  /'
oc delete configmap lenora-seed -n lenora-dev --ignore-not-found 2>&1 | sed 's/^/  /'
oc delete ns lenora-dev lenora-prod --ignore-not-found 2>&1 | sed 's/^/  /'

echo "==> Removing groups"
for grp in $GROUPS; do
  oc delete group "$grp" --ignore-not-found 2>&1 | sed 's/^/  /'
done

echo "==> Removing users and identities"
for u in "${ALL_USERS[@]}"; do
  oc delete user "$u" --ignore-not-found >/dev/null 2>&1
  oc delete identity "${IDP}:${u}" --ignore-not-found >/dev/null 2>&1
done
echo "  users and identities removed"

echo "==> Removing htpasswd secret"
oc delete secret "$SECRET" -n openshift-config --ignore-not-found 2>&1 | sed 's/^/  /'

echo "==> Removing the ${IDP} identity provider"
if [ -n "${OAUTH_BACKUP:-}" ] && [ -f "$OAUTH_BACKUP" ]; then
  oc apply -f "$OAUTH_BACKUP" 2>&1 | sed 's/^/  /'
else
  REMAINING=$(oc get oauth cluster -o json \
    | jq -c "[.spec.identityProviders[]? | select(.name != \"${IDP}\")]")
  oc patch oauth cluster --type=merge -p "{\"spec\":{\"identityProviders\":${REMAINING}}}" 2>&1 | sed 's/^/  /'
fi

echo
echo "Identity providers now:"
oc get oauth cluster -o jsonpath='{range .spec.identityProviders[*]}  {.name} ({.type}){"\n"}{end}'
echo
echo "Cleanup complete. The base guide's simulator model and subscriptions were not touched;"
echo "the shipped simulator-access policy was restored."
