#!/usr/bin/env bash
# Set up the OpenShell agent-sandboxing beat: two sandboxed OpenCode agents in
# Dinesh's lenora-dev project, identical in every respect except their egress
# policy.
#
#   opencode-open      GitLab full + GitHub read-only  -> both forges reachable
#   opencode-secured   GitLab full only                -> GitHub unreachable
#
# That is the whole point of the section: the same agent image, the same
# gateway, the same MaaS model and the same OpenCode build, with ONE variable
# changed. One agent may read public GitHub; the other cannot open a socket to
# it. The Sandbox objects show up in the RHOAI dashboard (AI hub > Agents >
# Deployments) as default--opencode-open and default--opencode-secured.
#
# Everything a human does in the demo happens INSIDE the Fed Aura VS Code
# workbench (lenora-workbench in lenora-dev): the openshell CLI is installed
# onto the workbench PVC and the gateway is reached in-cluster as
# http://openshell:8080. There is no port-forward to babysit and no local
# openshell CLI requirement - this script drives the gateway through
# `oc exec` into that same workbench, so what it sets up is exactly what the
# on-camera terminal sees.
#
# Prerequisites:
#   - ./setup-demo.sh has run (needs the lenora-dev project, the Lenora
#     workbench pod, the MaaS models and the demo users)
#   - oc (cluster-admin), helm, jq
#   - DEMO_PASSWORD, to mint the MaaS API key the agents think with
#
# Usage:
#   ./setup-openshell.sh
#   DEMO_PASSWORD='s3cret' ./setup-openshell.sh
#   FORCE_RECREATE=true ./setup-openshell.sh    # rebuild both sandboxes
#
# Reverse with ./cleanup-openshell.sh
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
M="${DIR}/manifests/openshell"

NS="${NS:-lenora-dev}"
WORKBENCH_POD="${WORKBENCH_POD:-lenora-workbench-0}"
WORKBENCH_CTR="${WORKBENCH_CTR:-lenora-workbench}"

# The gateway (Helm chart) and the CLI ship from the same NVIDIA/OpenShell
# release and their wire protocol is NOT stable across minors - a 0.0.x CLI
# cannot drive a 0.1.x gateway ("missing authorization header" and worse).
# Bump these two together, and keep OPENSHELL_CLI_VERSION in step with the
# env value in manifests/openshell/30-workbench-openshell-cli.yaml.
OPENSHELL_CHART_VERSION="${OPENSHELL_CHART_VERSION:-0.1.3}"

# Pre-baked sandbox image: OpenCode 1.17.1 on the openshell-base, with node,
# python3, git and curl at the paths the policies' `binaries:` lists name.
# Using it instead of installing OpenCode into a bare sandbox at runtime keeps
# setup to ~45s and keeps npm out of the critical path on a shoot day.
SANDBOX_IMAGE="${SANDBOX_IMAGE:-quay.io/rcarrata/agentic-harness-openshell:opencode-v2}"

# The model the agents think with. claude-opus-5-1 is one of Fed Aura's three
# EXTERNAL (GLM-backed) models, so it is addressed at the gateway root /v1 and
# it drives tool calls - the on-prem trio are llm-d simulators that do not.
# dinesh-from-developers is entitled to it (see manifests/subscriptions.yaml).
MAAS_MODEL="${MAAS_MODEL:-claude-opus-5-1}"
MAAS_USER="${MAAS_USER:-dinesh-from-developers}"
KEY_SECRET=openshell-maas-key

# sandbox name -> policy ConfigMap key. Names are capped at 19 characters by
# the gateway (23 fails with `name exceeds maximum length`), which is why
# these are short.
# Overridable so a single sandbox can be rebuilt without disturbing the other,
# e.g. to recover one that got suspended:
#   SANDBOXES="opencode-open:policy-open.yaml" FORCE_RECREATE=true ./setup-openshell.sh
SANDBOXES="${SANDBOXES:-opencode-open:policy-open.yaml opencode-secured:policy-secured.yaml}"

say()  { printf '==> %s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# Run a command in the workbench container - the demo's actual vantage point.
wb() { oc exec -n "$NS" "$WORKBENCH_POD" -c "$WORKBENCH_CTR" -- bash -lc "$1"; }

# --- prerequisites ---

command -v oc   >/dev/null || die "oc not found"
command -v helm >/dev/null || die "helm not found (brew install helm)"
command -v jq   >/dev/null || die "jq not found"
oc whoami >/dev/null 2>&1  || die "not logged in to a cluster"

oc get ns "$NS" >/dev/null 2>&1 || die "namespace ${NS} not found - run ./setup-demo.sh first"
oc get pod "$WORKBENCH_POD" -n "$NS" >/dev/null 2>&1 \
  || die "workbench pod ${WORKBENCH_POD} not found in ${NS} - run ./setup-demo.sh first"

DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')
[ -n "$DOMAIN" ] || die "could not read the cluster apps domain"
MAAS_BASE_URL="https://maas.${DOMAIN}/v1"
say "Cluster apps domain: ${DOMAIN}"

if [ -z "${DEMO_PASSWORD:-}" ]; then
  if [ ! -t 0 ]; then
    die "DEMO_PASSWORD not set and stdin is not a TTY - pass the DEMO_PASSWORD env"
  fi
  read -rsp "Password for demo users: " DEMO_PASSWORD; echo
fi
[ -n "$DEMO_PASSWORD" ] || die "empty password"

# --- Agent Sandbox operator ---

say "Installing the Red Hat Agent Sandbox operator"
oc apply -f "${M}/00-operator.yaml"
if oc get crd sandboxes.agents.x-k8s.io >/dev/null 2>&1; then
  say "  sandboxes.agents.x-k8s.io CRD present"
else
  say "  waiting for the CRD (up to 150s)"
  for _ in $(seq 1 30); do
    oc get crd sandboxes.agents.x-k8s.io >/dev/null 2>&1 && break
    sleep 5
  done
  oc get crd sandboxes.agents.x-k8s.io >/dev/null 2>&1 \
    || die "Agent Sandbox CRD never appeared - check: oc -n openshift-operators get sub agent-sandbox-operator"
fi
CSV=$(oc -n openshift-operators get subscription agent-sandbox-operator \
  -o jsonpath='{.status.installedCSV}' 2>/dev/null || true)
if [ -n "$CSV" ]; then
  oc -n openshift-operators wait --for=jsonpath='{.status.phase}'=Succeeded \
    "csv/${CSV}" --timeout=300s >/dev/null 2>&1 || warn "CSV ${CSV} not Succeeded yet"
  say "  operator: ${CSV}"
fi

# --- gateway prerequisites ---

# The chart's sandbox ServiceAccount needs the privileged SCC: a sandbox pod
# runs a supervisor that sets up network namespaces and Landlock rules, which
# restricted-v2 forbids. Granting it by NAME works before the SA exists.
say "Granting the privileged SCC to the openshell-sandbox ServiceAccount"
oc adm policy add-scc-to-user privileged -z openshell-sandbox -n "$NS" >/dev/null

say "Creating the gateway JWT signing keypair"
if oc -n "$NS" get secret openshell-jwt-keys >/dev/null 2>&1; then
  say "  secret openshell-jwt-keys already exists, keeping it"
else
  # macOS ships LibreSSL as `openssl`, which cannot do Ed25519. Prefer a
  # Homebrew OpenSSL 3 when one is installed.
  OPENSSL=openssl
  for cand in /opt/homebrew/opt/openssl@3/bin/openssl /opt/homebrew/opt/openssl/bin/openssl \
              /usr/local/opt/openssl@3/bin/openssl /usr/local/opt/openssl/bin/openssl; do
    [ -x "$cand" ] && { OPENSSL="$cand"; break; }
  done
  T=$(mktemp -d)
  "$OPENSSL" genpkey -algorithm Ed25519 -out "$T/signing.pem" 2>/dev/null \
    || die "$OPENSSL cannot generate Ed25519 keys (LibreSSL?) - install OpenSSL 3 (brew install openssl@3)"
  "$OPENSSL" pkey -in "$T/signing.pem" -pubout -out "$T/public.pem" 2>/dev/null
  "$OPENSSL" pkey -in "$T/signing.pem" -pubout -outform DER 2>/dev/null \
    | "$OPENSSL" dgst -sha256 -binary | "$OPENSSL" base64 -A | tr '+/' '-_' | tr -d '=' > "$T/kid"
  oc -n "$NS" create secret generic openshell-jwt-keys \
    --from-file=signing.pem="$T/signing.pem" \
    --from-file=public.pem="$T/public.pem" \
    --from-file=kid="$T/kid" >/dev/null
  rm -rf "$T"
  say "  secret openshell-jwt-keys created"
fi

# --- gateway ---

say "Installing the OpenShell gateway (chart ${OPENSHELL_CHART_VERSION})"
helm upgrade --install openshell oci://ghcr.io/nvidia/openshell/helm-chart \
  --version "$OPENSHELL_CHART_VERSION" \
  --namespace "$NS" \
  -f "${M}/10-gateway-values.yaml" >/dev/null
# The StatefulSet mounts gateway.toml from a ConfigMap, and Helm rewriting that
# ConfigMap does not restart the pod. Restart unconditionally: it is ~20s and
# it is the difference between the auth setting being live or not.
oc -n "$NS" rollout restart statefulset/openshell >/dev/null
oc -n "$NS" rollout status statefulset/openshell --timeout=300s >/dev/null \
  || die "the openshell gateway did not become ready"
say "  gateway ready"

say "Applying the gateway NetworkPolicy and the workbench RBAC"
oc apply -f "${M}/40-gateway-netpol.yaml" >/dev/null
oc apply -f "${M}/25-workbench-rbac.yaml" >/dev/null

# --- openshell CLI onto the workbench PVC ---

# The CLI Job mounts the workbench's PVC to drop the binary on it. Two things
# have to be resolved from the live cluster first, or the Job never starts:
#
#  1. The image tag. A tag pinned in the manifest (3.6) does not exist on a 3.5
#     cluster, so the pull fails. Use the ImageStream's recommended tag.
#  2. The NODE. The PVC is ReadWriteOnce on block storage (gp3-csi here, and
#     there is no RWX class), so it can only attach to one node at a time and
#     the workbench pod already holds it. On a single-node cluster this is moot,
#     which is the assumption the manifest was written under - on a multi-node
#     cluster the Job lands elsewhere and sits in
#     "FailedAttachVolume ... Volume is already used by pod(s) lenora-workbench-0"
#     until the 300s wait gives up. Pin the Job to the workbench's own node.
WB_NODE=$(oc get pod "$WORKBENCH_POD" -n "$NS" -o jsonpath='{.spec.nodeName}' 2>/dev/null)
CLI_TAG=${CLI_TAG:-$(oc get imagestream code-server-notebook -n redhat-ods-applications -o json 2>/dev/null \
  | jq -r '[.spec.tags[]? | select(.annotations["opendatahub.io/workbench-image-recommended"]=="true") | .name] | last // empty')}
say "Installing the openshell CLI into the workbench"
say "  image tag ${CLI_TAG:-<manifest default>}, pinned to node ${WB_NODE:-<any>} (RWO PVC)"
oc delete job lenora-openshell-cli -n "$NS" --ignore-not-found >/dev/null 2>&1
{ sed -e "s|code-server-notebook:3\.6|code-server-notebook:${CLI_TAG:-3.6}|g" \
      "${M}/30-workbench-openshell-cli.yaml"; } \
  | { if [ -n "$WB_NODE" ]; then \
        sed -e "s|^      restartPolicy: Never|      nodeSelector:\n        kubernetes.io/hostname: ${WB_NODE}\n      restartPolicy: Never|"; \
      else cat; fi; } \
  | oc apply -f - >/dev/null
oc wait --for=condition=complete job/lenora-openshell-cli -n "$NS" --timeout=300s >/dev/null \
  || die "the openshell CLI install Job did not complete - check: oc logs -n ${NS} job/lenora-openshell-cli"
say "  $(oc logs -n "$NS" job/lenora-openshell-cli 2>/dev/null | grep -E 'installed|already present' | head -1)"

# --- rendered policies, published as a ConfigMap ---

say "Rendering the sandbox policies for ${DOMAIN}"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
for f in policy-open policy-secured policy-exfil-open; do
  sed "s/__OCP_APPS_DOMAIN__/${DOMAIN}/g" "${M}/${f}.yaml.template" > "${T}/${f}.yaml"
done
# Published as a ConfigMap so the workbench can fetch the exact file a sandbox
# is running with a plain `oc get configmap` - no shared volume, no copying
# policies around by hand. One key per policy, named after the file.
oc create configmap openshell-policies -n "$NS" \
  --from-file=policy-open.yaml="${T}/policy-open.yaml" \
  --from-file=policy-secured.yaml="${T}/policy-secured.yaml" \
  --from-file=policy-exfil-open.yaml="${T}/policy-exfil-open.yaml" \
  --dry-run=client -o yaml | oc apply -f - >/dev/null
say "  ConfigMap openshell-policies: policy-open.yaml, policy-secured.yaml, policy-exfil-open.yaml"

# --- MaaS API key for the agents ---

say "Minting a MaaS API key for ${MAAS_USER}"
MAAS_KEY=$(oc -n "$NS" get secret "$KEY_SECRET" -o jsonpath='{.data.api-key}' 2>/dev/null | base64 -d 2>/dev/null || true)
if [ -n "$MAAS_KEY" ]; then
  say "  reusing the key in secret ${KEY_SECRET}"
else
  API=$(oc whoami --show-server)
  KT=$(mktemp -d)
  KUBECONFIG="${KT}/kc" oc login -u "$MAAS_USER" -p "$DEMO_PASSWORD" \
    --server="$API" --insecure-skip-tls-verify=true >/dev/null 2>&1 \
    || die "could not log in as ${MAAS_USER} - is DEMO_PASSWORD right and ./setup-demo.sh run?"
  UTOK=$(KUBECONFIG="${KT}/kc" oc whoami -t)
  rm -rf "$KT"
  MAAS_KEY=$(curl -sk --max-time 30 -H "Authorization: Bearer ${UTOK}" \
    -H "Content-Type: application/json" -X POST \
    -d '{"name":"openshell-sandbox","description":"OpenShell agent sandboxes","expiresIn":"720h"}' \
    "https://maas.${DOMAIN}/maas-api/v1/api-keys" | jq -r '.key // empty')
  [ -n "$MAAS_KEY" ] || die "the maas-api did not return a key"
  # Kept in a Secret so re-running this script does not mint a new key every
  # time (each one counts against the user's credentials, and the demo makes a
  # point about a cap being per-user, not per-key).
  oc -n "$NS" create secret generic "$KEY_SECRET" \
    --from-literal=api-key="$MAAS_KEY" >/dev/null
  say "  key minted and stored in secret ${KEY_SECRET}"
fi

# --- stage the agent config into the workbench ---

say "Staging the OpenCode config into the workbench"
C="${M}/config"
sed -e "s|__MAAS_BASE_URL__|${MAAS_BASE_URL}|g" \
    -e "s|__MAAS_MODEL__|${MAAS_MODEL}|g" \
    "${C}/opencode-config.json.template" > "${T}/opencode.jsonc"
for entry in $SANDBOXES; do
  S="${entry%%:*}"
  case "$S" in
    opencode-open)    DIVISION="Developers (open: GitHub read-only + GitLab)" ;;
    opencode-secured) DIVISION="Credit (secured: GitLab only)" ;;
    *)                DIVISION="$S" ;;
  esac
  sed -e "s|__MAAS_BASE_URL__|${MAAS_BASE_URL}|g" \
      -e "s|__MAAS_API_KEY__|${MAAS_KEY}|g" \
      -e "s|__SANDBOX_NAME__|${S}|g" \
      -e "s|__SANDBOX_DIVISION__|${DIVISION}|g" \
      "${C}/sandbox-init.sh.template" > "${T}/init-${S}.sh"
done
wb 'rm -rf /tmp/osh-stage' >/dev/null 2>&1 || true
oc cp "$T" "${NS}/${WORKBENCH_POD}:/tmp/osh-stage" -c "$WORKBENCH_CTR" >/dev/null

# --- register the gateway from inside the workbench ---

say "Registering the gateway inside the workbench (http://openshell:8080)"
wb 'openshell gateway remove openshift >/dev/null 2>&1; openshell gateway add http://openshell:8080 --name openshift --local' >/dev/null
wb 'openshell sandbox list' >/dev/null || die "the workbench cannot reach the gateway"

# --- sandboxes ---

for entry in $SANDBOXES; do
  S="${entry%%:*}"; POLICY="${entry##*:}"
  # jsonpath treats an unescaped dot as a field separator, so a ConfigMap key
  # like `policy-open.yaml` has to be queried as `policy-open\.yaml` or the
  # lookup silently returns nothing and the gateway rejects the empty file
  # with `YAML parse error: .: null is not an object`.
  POLICY_JP=$(printf '%s' "$POLICY" | sed 's/\./\\./g')
  say "Sandbox ${S} (policy ${POLICY})"

  EXISTS=$(wb "openshell sandbox list 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | awk '{print \$1}' | grep -qx ${S} && echo yes || echo no" | tr -d '\r')
  if [ "$EXISTS" = "yes" ] && [ "${FORCE_RECREATE:-false}" = "true" ]; then
    say "  FORCE_RECREATE=true - deleting it"
    wb "openshell sandbox delete ${S}" >/dev/null 2>&1 || true
    sleep 5
    EXISTS=no
  fi

  if [ "$EXISTS" = "yes" ]; then
    say "  already exists, reusing it"
  else
    # The policy is read from the ConfigMap inside the workbench, the same way
    # a human would fetch it - so the file the sandbox is created with is
    # provably the file this repo published.
    wb "cd /tmp/osh-stage && oc get configmap openshell-policies -o jsonpath='{.data.${POLICY_JP}}' > ${POLICY} \
        && openshell sandbox create --name ${S} --from ${SANDBOX_IMAGE} --policy ${POLICY}" \
      || die "could not create sandbox ${S}"
  fi

  say "  waiting for Ready"
  for i in $(seq 1 30); do
    PHASE=$(wb "openshell sandbox list 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | awk '\$1==\"${S}\"{print \$NF}'" | tr -d '\r')
    [ "$PHASE" = "Ready" ] && break
    [ "$i" -eq 30 ] && die "sandbox ${S} never reached Ready (last phase: ${PHASE:-unknown})"
    sleep 5
  done

  # Re-apply the policy even on reuse: it is idempotent, it proves the policy
  # the sandbox is RUNNING matches the policy in this repo, and it exercises
  # the hot-load path.
  say "  applying policy ${POLICY}"
  wb "cd /tmp/osh-stage && oc get configmap openshell-policies -o jsonpath='{.data.${POLICY_JP}}' > ${POLICY} \
      && openshell policy set --policy ${POLICY} --wait --timeout 120 ${S}" >/dev/null \
    || warn "policy set reported a problem for ${S}"

  say "  uploading the OpenCode config and login environment"
  wb "openshell sandbox exec --name ${S} -- mkdir -p /sandbox/.config/opencode" >/dev/null 2>&1 || true
  wb "openshell sandbox upload ${S} /tmp/osh-stage/opencode.jsonc /sandbox/.config/opencode/opencode.jsonc" >/dev/null
  wb "openshell sandbox upload ${S} /tmp/osh-stage/init-${S}.sh /sandbox/.sandbox-init.sh" >/dev/null
  # Source the init from both rc files: `exec --tty -- bash -l` reads
  # .profile, an interactive non-login shell reads .bashrc.
  wb "openshell sandbox exec --name ${S} -- sh -c '
        for f in /sandbox/.bashrc /sandbox/.profile; do
          grep -q sandbox-init.sh \$f 2>/dev/null || printf \"\n[ -f /sandbox/.sandbox-init.sh ] && . /sandbox/.sandbox-init.sh\n\" >> \$f
        done'" >/dev/null 2>&1 || warn "could not wire the init script for ${S}"
done

# The staged key must not outlive setup: it is a live MaaS credential sitting
# in a world-readable /tmp inside the workbench. The copy the agents need is
# already inside each sandbox, and the Secret holds the recoverable one.
say "Removing the staged credentials from the workbench /tmp"
wb 'rm -rf /tmp/osh-stage' >/dev/null 2>&1 || true

# --- summary ---

echo
echo "Sandboxes:"
wb 'openshell sandbox list' 2>/dev/null | sed 's/^/  /'
echo
echo "Kubernetes Sandbox objects (RHOAI dashboard: AI hub > Agents > Deployments):"
oc get sandboxes.agents.x-k8s.io -n "$NS" --no-headers 2>/dev/null | awk '{printf "  %s\n", $1}'
echo
cat <<EOF
Egress policy, the one variable that differs:

  opencode-open      GitLab full + GitHub read-only
                     GET  api.github.com  -> 200
                     POST api.github.com/gists -> 403 policy_denied (layer l7)
  opencode-secured   GitLab full only
                     GET  api.github.com  -> connect() Permission denied

Model: ${MAAS_MODEL} via ${MAAS_BASE_URL} (key: ${MAAS_USER}, secret ${KEY_SECRET})

Drive it from the workbench, which is where the demo happens:

  RHOAI dashboard > Data Science Projects > lenora-dev > Lenora workbench
  File > New Terminal, then:

    openshell sandbox list
    openshell sandbox exec --name opencode-open --tty -- bash -l
    opencode

Verify: ./verify-openshell.sh
Docs:   manifests/openshell/README.md
EOF
