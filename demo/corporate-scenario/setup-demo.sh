#!/usr/bin/env bash
# Set up the Fed Aura Capital demo: seven divisions, six models (on-prem simulated,
# cloud GLM-backed), hourly + monthly caps.
#
# A fully working, CPU-only replica of the Fed Aura Capital setup. The on-prem trio
# is the llm-d inference simulator with convincing names - no GPUs. The cloud trio
# are real GLM-backed external models (real spend).
#
# Creates 14 htpasswd users across seven groups (2 per division):
#   fedaura-sales:      dwight-from-sales, jim-from-sales
#   fedaura-branch:     andy-from-branch, pete-from-branch
#   fedaura-credit:     lane-from-credit, oscar-from-credit
#   fedaura-developers: richard-from-developers, dinesh-from-developers
#   fedaura-it:         gilfoyle-from-it, jared-from-it
#   fedaura-risk:       toby-from-risk, angela-from-risk
#   fedaura-marketing:  don-from-marketing, peggy-from-marketing
#
# Deploys three simulator-backed on-prem models (self-hosted-models) and three
# external cloud models (external-models, backed by GLM 5.3 on rhai-tmm.dev - no
# pods) and applies
# the MaaS governance CRDs (model refs, auth policies, subscriptions).
# The base guide's simulator model (facebook-opt-125m-simulated) stays deployed -
# its shipped simulator-access policy is removed so it never shows in a Fed Aura
# model list; cleanup-demo.sh restores the policy.
#
# Usage:
#   ./setup-demo.sh                         # password prompted, or set DEMO_PASSWORD
#   DEMO_PASSWORD='s3cret' ./setup-demo.sh
#
# Reverse with ./cleanup-demo.sh
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

GROUP_SALES=fedaura-sales
GROUP_BRANCH=fedaura-branch
GROUP_CREDIT=fedaura-credit
GROUP_DEVELOPERS=fedaura-developers
GROUP_IT=fedaura-it
GROUP_RISK=fedaura-risk
GROUP_MARKETING=fedaura-marketing

USERS_SALES=(dwight-from-sales jim-from-sales)
USERS_BRANCH=(andy-from-branch pete-from-branch)
USERS_CREDIT=(lane-from-credit oscar-from-credit)
USERS_DEVELOPERS=(richard-from-developers dinesh-from-developers)
USERS_IT=(gilfoyle-from-it jared-from-it)
USERS_RISK=(toby-from-risk angela-from-risk)
USERS_MARKETING=(don-from-marketing peggy-from-marketing)
ALL_USERS=("${USERS_SALES[@]}" "${USERS_BRANCH[@]}" "${USERS_CREDIT[@]}" \
  "${USERS_DEVELOPERS[@]}" "${USERS_IT[@]}" "${USERS_RISK[@]}" "${USERS_MARKETING[@]}")

SECRET=fedaura-htpasswd
IDP=fedaura-demo
WORKDIR=${WORKDIR:-$(mktemp -d)}

# Models: name:namespace pairs (all six, used for the MaaSModelRef Ready wait)
MODELS="gpt-oss-120b:self-hosted-models kimi-k3:self-hosted-models nemotron-lightning:self-hosted-models claude-opus-5-1:external-models gemini-3-pro:external-models terra-large-context:external-models"
# On-prem models run in-cluster pods; the cloud three are ExternalModels (no pods)
ONPREM_MODELS="gpt-oss-120b:self-hosted-models kimi-k3:self-hosted-models nemotron-lightning:self-hosted-models"
# External cloud provider Secret (name must match manifests/models-cloud-external.yaml)
CLOUD_KEY_SECRET=fedaura-cloud-key
CLOUD_ENV="${DIR}/../../ignore/fedaura-cloud.env"

# --- prerequisites ---

command -v htpasswd >/dev/null || { echo "htpasswd not found (install httpd-tools / apache2-utils)"; exit 1; }
command -v jq >/dev/null || { echo "jq not found"; exit 1; }
oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }

echo "==> Checking existing setup"
# This used to gate on the base guide's sample model
# (maasmodelref facebook-opt-125m-simulated -n llm) as a proxy for "setup-maas.sh
# has run". That proxy is wrong on a cluster where MaaS was installed by the
# workshop GitOps (ArgoCD apps admin-maas / admin-maas-install) instead of by
# setup-maas.sh: MaaS is fully up but that one sample model never exists, and the
# demo does not need it - the only thing done with it below is deleting its
# shipped auth policy, which is already --ignore-not-found.
#
# So check what the demo actually requires: the MaaS gateway and a reachable
# maas-api. Verified against m887p/sandbox2707 (RHOAI 3.5.4, GitOps-installed
# MaaS) on 2026-11-26.
if ! oc get gateway maas-default-gateway -n openshift-ingress >/dev/null 2>&1; then
  echo "ERROR: Gateway maas-default-gateway not found in openshift-ingress."
  echo "MaaS is not installed. Run setup-maas.sh (or let the workshop GitOps install it) first."
  exit 1
fi
if ! oc get crd maasmodelrefs.maas.opendatahub.io >/dev/null 2>&1; then
  echo "ERROR: MaaSModelRef CRD missing - the MaaS operator is not installed."
  exit 1
fi
_MAAS_DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}' 2>/dev/null)
_MAAS_CODE=$(curl -sk --max-time 20 -o /dev/null -w '%{http_code}' \
  -H "Authorization: Bearer $(oc whoami -t 2>/dev/null)" \
  "https://maas.${_MAAS_DOMAIN}/maas-api/v1/models" 2>/dev/null)
if [ "$_MAAS_CODE" != "200" ]; then
  echo "WARNING: maas-api answered ${_MAAS_CODE:-no response} (expected 200) at https://maas.${_MAAS_DOMAIN}/maas-api/v1/models"
  echo "         Continuing, but model listing and key minting may not work."
  echo "         If it 503s with an empty body, see ./gateway-wasm-watchdog.sh"
else
  echo "==>   MaaS core reachable (maas-api 200)"
fi

# Sanity check that at least one MaaSModelRef is Ready somewhere. The old check
# read facebook-opt-125m-simulated in namespace llm, which only exists on a
# setup-maas.sh install - on a workshop GitOps cluster it always reported
# 'unknown' and printed a scary warning plus a 3s sleep for no reason.
READY_REFS=$(oc get maasmodelref -A -o jsonpath='{range .items[?(@.status.phase=="Ready")]}{.metadata.name}{" "}{end}' 2>/dev/null)
if [ -z "$READY_REFS" ]; then
  echo "WARNING: no MaaSModelRef anywhere on this cluster reports phase Ready."
  echo "The demo may not work correctly. Continue anyway? (Ctrl+C to abort)"
  sleep 3
else
  echo "==>   MaaS model refs Ready: ${READY_REFS}"
fi

# --- password ---

if [ -z "${DEMO_PASSWORD:-}" ]; then
  if [ ! -t 0 ]; then
    echo "ERROR: DEMO_PASSWORD not set and stdin is not a TTY (background/non-interactive run) — pass the DEMO_PASSWORD env" >&2
    exit 1
  fi
  read -rsp "Password for demo users: " DEMO_PASSWORD; echo
fi
[ -n "$DEMO_PASSWORD" ] || { echo "empty password"; exit 1; }

# --- oauth backup ---

echo "==> Backing up oauth/cluster to ${WORKDIR}/oauth-cluster.backup.yaml"
oc get oauth cluster -o yaml > "${WORKDIR}/oauth-cluster.backup.yaml"

# --- htpasswd users ---

echo "==> Generating htpasswd for: ${ALL_USERS[*]}"
HT="${WORKDIR}/fedaura-demo.htpasswd"
htpasswd -c -B -b "$HT" "${ALL_USERS[0]}" "$DEMO_PASSWORD" >/dev/null 2>&1
for u in "${ALL_USERS[@]:1}"; do htpasswd -B -b "$HT" "$u" "$DEMO_PASSWORD" >/dev/null 2>&1; done

echo "==> Creating secret ${SECRET} in openshift-config"
oc create secret generic "$SECRET" --from-file=htpasswd="$HT" -n openshift-config \
  --dry-run=client -o yaml | oc apply -f -

if oc get oauth cluster -o jsonpath='{.spec.identityProviders[*].name}' | tr ' ' '\n' | grep -qx "$IDP"; then
  echo "==> Identity provider ${IDP} already present, skipping"
else
  echo "==> Adding identity provider ${IDP} (additive - existing providers untouched)"
  oc patch oauth cluster --type=json -p "[{\"op\":\"add\",\"path\":\"/spec/identityProviders/-\",\"value\":{\"name\":\"${IDP}\",\"mappingMethod\":\"claim\",\"type\":\"HTPasswd\",\"htpasswd\":{\"fileData\":{\"name\":\"${SECRET}\"}}}}]"
fi

# --- groups ---

create_group() {
  local grp="$1"; shift
  oc adm groups new "$grp" "$@" 2>/dev/null || \
    { for u in "$@"; do oc adm groups add-users "$grp" "$u" >/dev/null 2>&1 || true; done; }
  echo "  ${grp}: $*"
}
echo "==> Creating groups"
create_group "$GROUP_SALES"      "${USERS_SALES[@]}"
create_group "$GROUP_BRANCH"     "${USERS_BRANCH[@]}"
create_group "$GROUP_CREDIT"     "${USERS_CREDIT[@]}"
create_group "$GROUP_DEVELOPERS" "${USERS_DEVELOPERS[@]}"
create_group "$GROUP_IT"         "${USERS_IT[@]}"
create_group "$GROUP_RISK"       "${USERS_RISK[@]}"
create_group "$GROUP_MARKETING"  "${USERS_MARKETING[@]}"

# --- self-hosted-models + external-models namespaces ---

echo "==> Creating self-hosted-models and external-models namespaces"
oc apply -f "${DIR}/manifests/namespace-external-models.yaml"

# --- external cloud provider Secret (never committed) ---

[ -f "$CLOUD_ENV" ] || { echo "ERROR: ${CLOUD_ENV} not found - it holds FEDAURA_CLOUD_KEY for the external cloud models (gitignored)"; exit 1; }
# shellcheck disable=SC1090
. "$CLOUD_ENV"
[ -n "${FEDAURA_CLOUD_KEY:-}" ] || { echo "ERROR: FEDAURA_CLOUD_KEY not set in ${CLOUD_ENV}"; exit 1; }
echo "==> Creating external cloud provider Secret (ipp-managed)"
oc create secret generic "$CLOUD_KEY_SECRET" \
  --from-literal=api-key="$FEDAURA_CLOUD_KEY" -n external-models \
  --dry-run=client -o yaml | oc apply -f - >/dev/null
oc label secret "$CLOUD_KEY_SECRET" -n external-models \
  inference.llm-d.ai/ipp-managed=true --overwrite

# --- deploy models ---

echo "==> Deploying on-prem LLMInferenceService and external cloud model resources"
oc apply -f "${DIR}/manifests/models-onprem.yaml"
oc apply -f "${DIR}/manifests/models-cloud-external.yaml"

echo "==> Waiting for on-prem simulator pods (up to 5 min)..."
for ref in $ONPREM_MODELS; do
  name="${ref%%:*}"; ns="${ref##*:}"
  timeout=300; elapsed=0
  while true; do
    ready=$(oc get pods -n "$ns" -l "app.kubernetes.io/name=${name}" --no-headers 2>/dev/null \
      | grep -c "Running" || true)
    if [ "$ready" -ge 1 ]; then
      echo "  ${ns}/${name}: simulator pod Running"
      break
    fi
    if [ "$elapsed" -ge "$timeout" ]; then
      echo "  WARNING: timeout waiting for ${name} pod in ${ns}"
      break
    fi
    sleep 5; elapsed=$((elapsed+5))
  done
done

# --- MaaSModelRef ---

echo "==> Applying MaaSModelRef resources"
oc apply -f "${DIR}/manifests/maas-models.yaml"

# --- auth policies and subscriptions ---

echo "==> Applying auth policies"
oc apply -f "${DIR}/manifests/auth-policies.yaml"
# Hide the base model: remove whatever shipped policy grants system:authenticated.
# The model itself stays deployed - but with no auth policy it is invisible in
# every Fed Aura model list and 403s when addressed directly.
#
# The policy name differs per cluster: simulator-access on a setup-maas.sh
# install, <base-model>-access on a workshop GitOps one (qwen3-235b-a22b-access
# on sandbox3524). Hardcoding simulator-access made this a silent no-op there and
# the base model stayed in every division's catalog. Match on the grant instead.
echo "==> Hiding the base model (removing shipped system:authenticated grants)"
hide_shipped() {
  # $1 = kind. Both MaaSAuthPolicy (spec.subjects) and MaaSSubscription
  # (spec.owner) carry the same groups shape, so one matcher does both.
  local kind="$1" field="$2" found owner
  found=$(oc get "$kind" -n models-as-a-service -o json 2>/dev/null \
    | jq -r --arg f "$field" '.items[] | select((.spec[$f].groups // []) | any(.name == "system:authenticated")) | .metadata.name')
  if [ -z "$found" ]; then
    echo "  ${kind}: none shipped grants system:authenticated"
    return
  fi
  for p in $found; do
    owner=$(oc get "$kind" "$p" -n models-as-a-service \
      -o jsonpath='{.metadata.annotations.argocd\.argoproj\.io/tracking-id}' 2>/dev/null)
    oc delete "$kind" "$p" -n models-as-a-service --ignore-not-found
    if [ -n "$owner" ]; then
      echo "  WARNING: ${p} is owned by ArgoCD (${owner%%:*}) and selfHeal will recreate it"
      echo "           within ~20s, so the base model will reappear in every catalog."
      echo "           Pause it first:  oc patch application.argoproj.io ${owner%%:*} \\"
      echo "             -n openshift-gitops --type=merge -p '{\"spec\":{\"syncPolicy\":{\"automated\":null}}}'"
    else
      echo "  removed ${kind}/${p}"
    fi
  done
}
# The AuthPolicy is what makes the model visible. The shipped Subscriptions
# (qwen3-235b-a22b-free / -premium) also grant system:authenticated and, left
# behind, still render as stray "Free Tier" / "Premium Tier" rows in the
# dashboard next to Fed Aura's own tiers.
hide_shipped maasauthpolicy  subjects
hide_shipped maassubscription owner

echo "==> Applying subscriptions"
oc apply -f "${DIR}/manifests/subscriptions.yaml"

# --- wait for MaaSModelRef Ready ---

echo "==> Waiting for MaaSModelRef resources to reach Ready (up to 5 min)..."
for ref in $MODELS; do
  name="${ref%%:*}"; ns="${ref##*:}"
  timeout=300; elapsed=0
  while true; do
    phase=$(oc get maasmodelref "$name" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
    if [ "$phase" = "Ready" ]; then
      echo "  ${name} (${ns}): Ready"
      break
    fi
    if [ "$elapsed" -ge "$timeout" ]; then
      echo "  WARNING: ${name} (${ns}) still in phase '${phase}' after ${timeout}s"
      echo "  Check: oc get maasmodelref ${name} -n ${ns} -o yaml"
      break
    fi
    sleep 5; elapsed=$((elapsed+5))
  done
done

# --- priority check ---

echo "==> Checking for priority conflicts"
CONFLICTS=$(oc get maassubscription -n models-as-a-service -o json 2>/dev/null \
  | jq -r '.items[] | select(.metadata.name | startswith("fedaura-") | not) | select(.spec.priority >= 30) | .metadata.name' 2>/dev/null || true)
if [ -n "$CONFLICTS" ]; then
  echo "  WARNING: These non-Fed-Aura subscriptions have priority >= 30 and may interfere:"
  echo "$CONFLICTS" | sed 's/^/    /'
  echo "  The Fed Aura subscriptions also use priority 30. Higher priority wins."
fi


# --- tech preview dashboard features (playground, AI assets) ---

echo "==> Configuring tech preview dashboard features (playground, AI assets)"
NEED_RESTART=0

# The Gen AI Studio playground reads this ConfigMap at boot; without it the
# Playground page hangs on Loading (the /gen-ai/api/v1/aaa/mcps call 404s).
if ! oc get cm gen-ai-aa-mcp-servers -n redhat-ods-applications >/dev/null 2>&1; then
  echo "  creating gen-ai-aa-mcp-servers ConfigMap"
  oc create -f - <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata:
  name: gen-ai-aa-mcp-servers
  namespace: redhat-ods-applications
data:
  mcp_servers.json: "[]"
EOF
  NEED_RESTART=1
fi

TP_FLAGS="genAiStudio genAiTracing promptManagement globalProjectPrompts aiAssetCustomEndpoints agentsCatalog agentOps agentConfigManagement modelAsService vLLMDeploymentOnMaaS llmGatewayField llmdTemplates guardrails toolCalling externalModels externalVectorStores mcpCatalog mcpRegistry observabilityDashboard deploymentWizardYAMLViewer projectRBAC roleManagement featureStoreAdmin trainingJobs enablement"
NEED_PATCH=0
for flag in $TP_FLAGS; do
  val=$(oc get odhdashboardconfig odh-dashboard-config -n redhat-ods-applications \
    -o jsonpath="{.spec.dashboardConfig.$flag}" 2>/dev/null || echo "")
  [ "$val" != "true" ] && NEED_PATCH=1
done
if [ "$NEED_PATCH" = "1" ]; then
  echo "  enabling tech preview flags in odh-dashboard-config"
  oc patch odhdashboardconfig odh-dashboard-config -n redhat-ods-applications --type=merge \
    -p '{"spec":{"dashboardConfig":{"genAiStudio":true,"genAiTracing":true,"promptManagement":true,"globalProjectPrompts":true,"aiAssetCustomEndpoints":true,"agentsCatalog":true,"agentOps":true,"agentConfigManagement":true,"modelAsService":true,"vLLMDeploymentOnMaaS":true,"llmGatewayField":true,"llmdTemplates":true,"guardrails":true,"toolCalling":true,"externalModels":true,"externalVectorStores":true,"mcpCatalog":true,"mcpRegistry":true,"observabilityDashboard":true,"deploymentWizardYAMLViewer":true,"projectRBAC":true,"roleManagement":true,"featureStoreAdmin":true,"trainingJobs":true,"enablement":true}}}'
  NEED_RESTART=1
fi

if [ "$NEED_RESTART" = "1" ]; then
  echo "  restarting the dashboard to pick up the changes"
  oc rollout restart deploy/rhods-dashboard -n redhat-ods-applications
  oc rollout status deploy/rhods-dashboard -n redhat-ods-applications --timeout=300s >/dev/null 2>&1 || true
else
  echo "  already configured, skipping"
fi

# --- MaaS consumer portal (self-service page for the divisions) ---

# Served at /maas-portal on the dashboard host. Divisions use it to see the
# models they are entitled to and mint their own keys, which is the
# self-service half of the MaaS story.
#
# GUARDED ON PURPOSE. Up to and including RHOAI 3.6.0-ea.2 the portal's
# HTTPRoute carried spec.hostnames while the dashboard's four sibling routes
# did not. In Gateway API a route with a hostname gets its own exact-match
# virtual host, so EVERY request to the dashboard hostname landed in a virtual
# host that only contained the portal paths and the whole dashboard answered
# 404 - including /oauth2, so there was no way to log back in. Every status
# stayed green (RHOAIENG-101883). Fixed in 3.6.0 GA by dropping the hostname.
#
# So: read the operator's own route template and only enable the portal when
# the hostname is gone. Never enable it blind - a 404 dashboard mid-shoot with
# no way to log in is the worst failure this repo can cause.
echo "==> MaaS consumer portal"
PORTAL_STATE=$(oc get dsc default-dsc \
  -o jsonpath='{.spec.components.dashboard.maasPortal.managementState}' 2>/dev/null)
if [ "$PORTAL_STATE" = "Managed" ]; then
  echo "  already Managed, skipping"
elif ! oc get dsc default-dsc -o jsonpath='{.spec.components.dashboard}' >/dev/null 2>&1; then
  echo "  no dashboard component on this DSC, skipping"
else
  PORTAL_TMPL=$(oc exec -n redhat-ods-applications deploy/dashboard-operator -- \
    cat /opt/manifests/dashboard/distributions/maas-portal/httproute.yaml 2>/dev/null)
  if [ -z "$PORTAL_TMPL" ]; then
    echo "  SKIPPING: cannot read the portal HTTPRoute template from dashboard-operator,"
    echo "            so the RHOAIENG-101883 hostname bug cannot be ruled out"
  elif grep -qE '^\s*hostnames:' <<<"$PORTAL_TMPL"; then
    echo "  SKIPPING: this build still sets spec.hostnames on the portal HTTPRoute."
    echo "            Enabling it would 404 the whole dashboard (RHOAIENG-101883)."
    echo "            Upgrade to RHOAI 3.6.0 GA or newer."
  else
    echo "  route template has no hostname, safe to enable"
    oc patch dsc default-dsc --type=merge \
      -p '{"spec":{"components":{"dashboard":{"maasPortal":{"managementState":"Managed"}}}}}' >/dev/null
    for i in $(seq 1 18); do
      [ "$(oc get dsc default-dsc \
        -o jsonpath='{.status.conditions[?(@.type=="MaaSPortalAvailable")].status}' 2>/dev/null)" = "True" ] && break
      sleep 10
    done
    # Prove the dashboard still answers. A 404 here is the bug's signature.
    # Dashboard CR first: it carries the real host. The DSC status field is
    # empty on 3.6 GA, and the rh-ai.<appsDomain> guess is only a last resort.
    DH=$(oc get dashboard default-dashboard -o jsonpath='{.status.url}' 2>/dev/null \
      | sed -E 's#https?://##; s#/$##')
    [ -n "$DH" ] || DH=$(oc get dsc default-dsc \
      -o jsonpath='{.status.components.dashboard.url}' 2>/dev/null | sed -E 's#https?://##; s#/$##')
    [ -n "$DH" ] || DH="rh-ai.$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')"
    RC=$(curl -sk -o /dev/null -w '%{http_code}' --max-time 20 "https://${DH}/" 2>/dev/null)
    if [ "$RC" = "404" ]; then
      echo "  DASHBOARD RETURNED 404 - rolling the portal back (RHOAIENG-101883)" >&2
      oc patch dsc default-dsc --type=merge \
        -p '{"spec":{"components":{"dashboard":{"maasPortal":{"managementState":"Removed"}}}}}' >/dev/null
    else
      echo "  portal enabled at https://${DH}/maas-portal (dashboard / still ${RC})"
    fi
  fi
fi

# --- Dinesh's Lenora workbench (scene-5 right pane) ---

echo "==> Creating Dinesh's Lenora workbench project (lenora-dev + empty lenora-prod)"
oc apply -f "${DIR}/manifests/lenora/00-namespace.yaml"
oc apply -f "${DIR}/manifests/lenora/20-rolebinding.yaml"
# seed ConfigMap before the workbench file - the lenora-seed Job (10-workbench.yaml)
# mounts it; a single oc apply of the directory orders by filename and works too
oc apply -f "${DIR}/manifests/lenora/30-seed.yaml"
# The workbench image tag must EXIST on this cluster's ImageStream. A tag pinned
# in the manifest breaks whenever the demo runs on a different RHOAI minor (3.5
# ships 2025.1/2025.2/3.4/3.5; 3.6 adds 3.6), and the dashboard also shows
# "Deprecated" unless the git-commit annotation matches that tag's
# opendatahub.io/notebook-build-commit. So resolve both from the cluster, taking
# the tag marked workbench-image-recommended, and fall back to the manifest's
# own values if the ImageStream cannot be read.
WB_TAG=${WB_TAG:-$(oc get imagestream code-server-notebook -n redhat-ods-applications -o json 2>/dev/null \
  | jq -r '[.spec.tags[]? | select(.annotations["opendatahub.io/workbench-image-recommended"]=="true") | .name] | last // empty')}
WB_COMMIT=${WB_COMMIT:-$(oc get imagestream code-server-notebook -n redhat-ods-applications -o json 2>/dev/null \
  | jq -r --arg t "$WB_TAG" '[.spec.tags[]? | select(.name==$t) | .annotations["opendatahub.io/notebook-build-commit"]] | last // empty')}
if [ -n "$WB_TAG" ] && [ -n "$WB_COMMIT" ]; then
  echo "==>   workbench image: code-server-notebook:${WB_TAG} (build commit ${WB_COMMIT})"
  sed -e "s|code-server-notebook:3\.6|code-server-notebook:${WB_TAG}|g" \
      -e "s|last-image-version-git-commit-selection: \"473b65d\"|last-image-version-git-commit-selection: \"${WB_COMMIT}\"|" \
      "${DIR}/manifests/lenora/10-workbench.yaml" | oc apply -f -
else
  echo "==>   WARNING: could not resolve a recommended workbench tag - applying the manifest as-is"
  oc apply -f "${DIR}/manifests/lenora/10-workbench.yaml"
fi

echo "==> Waiting for the Lenora workbench to be ready (up to 10 min)..."
if oc get pod lenora-workbench-0 -n lenora-dev -o jsonpath='{.status.phase}' 2>/dev/null | grep -qx "Running" \
  || oc wait --for=condition=Ready notebook/lenora-workbench -n lenora-dev --timeout=600s >/dev/null 2>&1; then
  echo "  workbench ready"
else
  echo "  WARNING: workbench not ready yet (first image pull through the internal registry can take several minutes)"
  echo "  check: oc get pod -n lenora-dev"
fi

# The seed Job installs Zoo Code and the OpenCode CLI after the notebook pod
# may already be booting - a running code-server only enumerates extensions at
# startup, so an externally-added extension won't activate until the server
# restarts. If the Job performed an ACTUAL seed (not the skip path), bounce the
# pod once so the first extension-host boot sees Zoo Code. The wait is
# generous: the OpenCode install downloads ~204MB on first seed.
SEED_STATUS=$(oc wait --for=condition=complete job/lenora-seed -n lenora-dev --timeout=600s >/dev/null 2>&1 \
  && oc logs -n lenora-dev job/lenora-seed --tail=5 2>/dev/null || echo "seed job failed")
if echo "$SEED_STATUS" | grep -q "seeded /work/lenora + Zoo Code extension + OpenCode CLI"; then
  echo "==> Seed installed fresh state - bouncing the workbench pod so code-server loads Zoo Code at boot"
  oc delete pod lenora-workbench-0 -n lenora-dev --wait=false
  oc wait --for=condition=Ready pod/lenora-workbench-0 -n lenora-dev --timeout=600s >/dev/null 2>&1 \
    && echo "  workbench ready with Zoo Code + OpenCode pre-installed" \
    || echo "  WARNING: workbench not ready yet - check: oc get pod -n lenora-dev"
elif echo "$SEED_STATUS" | grep -q "already present"; then
  echo "  seed state already present - no bounce needed"
else
  echo "  WARNING: seed job did not complete cleanly - check: oc logs -n lenora-dev job/lenora-seed"
fi

# --- summary ---

echo
echo "Identity providers:"
oc get oauth cluster -o jsonpath='{range .spec.identityProviders[*]}  {.name} ({.type}){"\n"}{end}'
echo
echo "Groups:"
for grp in "$GROUP_SALES" "$GROUP_BRANCH" "$GROUP_CREDIT" "$GROUP_DEVELOPERS" "$GROUP_IT" "$GROUP_RISK" "$GROUP_MARKETING"; do
  oc get group "$grp" -o jsonpath='{.metadata.name}{"\n"}' 2>/dev/null || true
done
echo
echo "Models:"
oc get maasmodelref -A --no-headers 2>/dev/null | awk '{printf "  %-35s %-20s %s\n", $2, $1, $5}'
echo "  (the cluster's own base model stays deployed but is hidden from demo model lists)"
echo
echo "Lenora workbench (dinesh-from-developers, lenora-dev namespace):"
WB_PHASE=$(oc get pod lenora-workbench-0 -n lenora-dev -o jsonpath='{.status.phase}' 2>/dev/null || echo "")
echo "  lenora-workbench pod: ${WB_PHASE:-not found - check the lenora manifests}"
echo
echo "Subscriptions:"
oc get maassubscription -n models-as-a-service -o name 2>/dev/null | grep fedaura | sed 's/^/  /' || true
echo
echo "Setup complete. The oauth pods restart before new users can log in (usually under a minute)."
echo "Backup and htpasswd kept in: ${WORKDIR}"
echo
echo "Next: ./run-demo.sh"
