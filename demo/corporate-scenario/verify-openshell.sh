#!/usr/bin/env bash
# Prove the OpenShell beat: two OpenCode agents, one policy difference.
#
# Every check runs from INSIDE the Lenora workbench, through the in-cluster
# gateway, because that is where the demo happens. Nothing here needs a local
# openshell CLI or a port-forward.
#
# What it asserts:
#   1. Platform      operator CRD, gateway pod/Service, NetworkPolicy, CLI on
#                    the workbench PVC, policy ConfigMap readable as the
#                    workbench's own ServiceAccount
#   2. Ready-to-go   gateway pre-registered, both sandboxes Ready, OpenCode
#                    present with its model and key already in the environment
#   3. The contrast  opencode-open reaches GitHub and GitLab;
#                    opencode-secured reaches GitLab and CANNOT reach GitHub
#   4. L7 depth      on opencode-open, GET api.github.com is 200 while
#                    POST /gists is 403 policy_denied at layer l7
#   5. Deny-default  a host in no rule (example.com, pastebin.com) is refused
#                    in BOTH sandboxes
#   6. No drift      the three policy templates keep identical filesystem
#                    read_only lists, which a live policy swap requires
#
# Usage:
#   ./verify-openshell.sh
#   SKIP_AGENT=1 ./verify-openshell.sh   # skip the two live model calls (~90s)
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
M="${DIR}/manifests/openshell"

NS="${NS:-lenora-dev}"
WORKBENCH_POD="${WORKBENCH_POD:-lenora-workbench-0}"
WORKBENCH_CTR="${WORKBENCH_CTR:-lenora-workbench}"
OPEN=opencode-open
SECURED=opencode-secured

PASS=0; FAIL=0; SKIP=0

ok()   { printf '  PASS  %s\n' "$1"; PASS=$((PASS+1)); }
bad()  { printf '  FAIL  %s (%s)\n' "$1" "${2:-}"; FAIL=$((FAIL+1)); }
skip() { printf '  SKIP  %s (%s)\n' "$1" "${2:-}"; SKIP=$((SKIP+1)); }
sect() { printf '\n%s\n' "$1"; }

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }

wb() { oc exec -n "$NS" "$WORKBENCH_POD" -c "$WORKBENCH_CTR" -- bash -lc "$1" 2>/dev/null; }

# Run curl inside a sandbox and classify the outcome. Prints one of:
#   HTTP:<code>   a real HTTP response came back (the request left the sandbox)
#   DENIED_L7     the supervisor answered with a policy_denied body
#   DENIED_NET    connect() was refused - no socket, nothing on the wire
probe() {
  local sandbox="$1" method="$2" url="$3" out
  out=$(wb "openshell sandbox exec --name ${sandbox} -- curl -s -X ${method} -w '\nCURL_CODE:%{http_code}' --max-time 20 '${url}'")
  local code; code=$(printf '%s' "$out" | sed -n 's/.*CURL_CODE:\([0-9]*\).*/\1/p' | tail -1)
  if printf '%s' "$out" | grep -q '"error":"policy_denied"'; then
    echo "DENIED_L7"
  elif [ "${code:-000}" = "000" ]; then
    echo "DENIED_NET"
  else
    echo "HTTP:${code}"
  fi
}

echo "=========================================="
echo " OpenShell: two agents, one policy delta"
echo " namespace: ${NS}"
echo "=========================================="

# --- 1. platform ---
sect "1. Platform"

oc get crd sandboxes.agents.x-k8s.io >/dev/null 2>&1 \
  && ok "Agent Sandbox CRD present" || bad "Agent Sandbox CRD present"

[ "$(oc -n "$NS" get pod openshell-0 -o jsonpath='{.status.phase}' 2>/dev/null)" = "Running" ] \
  && ok "gateway pod openshell-0 Running" || bad "gateway pod openshell-0 Running"

oc -n "$NS" get svc openshell >/dev/null 2>&1 \
  && ok "gateway Service openshell" || bad "gateway Service openshell"

# No Route is the intended posture: the gateway accepts unauthenticated calls,
# so publishing it would expose a sandbox-exec API to the internet.
if oc -n "$NS" get route openshell-gw >/dev/null 2>&1; then
  bad "gateway is NOT published via a Route" "route openshell-gw exists while auth is disabled"
else
  ok "gateway is NOT published via a Route (unauthenticated + ClusterIP only)"
fi

oc -n "$NS" get networkpolicy openshell-gateway-allow-namespace >/dev/null 2>&1 \
  && ok "NetworkPolicy fences the gateway to the namespace" \
  || bad "NetworkPolicy fences the gateway to the namespace"

[ -n "$(wb 'command -v openshell')" ] \
  && ok "openshell CLI on the workbench PATH" || bad "openshell CLI on the workbench PATH"

# The workbench's own SA must read the policies - and nothing else.
if oc auth can-i get configmap/openshell-policies -n "$NS" \
     --as="system:serviceaccount:${NS}:lenora-workbench" >/dev/null 2>&1; then
  ok "workbench SA can read the openshell-policies ConfigMap"
else
  bad "workbench SA can read the openshell-policies ConfigMap"
fi
if oc auth can-i get configmap/lenora-seed -n "$NS" \
     --as="system:serviceaccount:${NS}:lenora-workbench" >/dev/null 2>&1; then
  bad "workbench SA is NOT granted blanket ConfigMap read" "it can read lenora-seed too"
else
  ok "workbench SA is NOT granted blanket ConfigMap read (least privilege)"
fi

# --- 2. ready to go ---
sect "2. Ready to go (no setup steps on camera)"

wb 'openshell gateway list' | grep -q 'http://openshell:8080' \
  && ok "gateway pre-registered at http://openshell:8080" \
  || bad "gateway pre-registered at http://openshell:8080"

for S in "$OPEN" "$SECURED"; do
  PHASE=$(wb "openshell sandbox list | sed 's/\x1b\[[0-9;]*m//g' | awk '\$1==\"${S}\"{print \$NF}'" | tr -d '\r')
  [ "$PHASE" = "Ready" ] && ok "sandbox ${S} is Ready" || bad "sandbox ${S} is Ready" "phase=${PHASE:-missing}"
  oc get "sandboxes.agents.x-k8s.io/default--${S}" -n "$NS" >/dev/null 2>&1 \
    && ok "Sandbox object default--${S} (shows in AI hub > Agents)" \
    || bad "Sandbox object default--${S}"
  V=$(wb "openshell sandbox exec --name ${S} --tty -- bash -l -c 'opencode --version'" | tr -d '\r' | tail -1)
  case "$V" in
    [0-9]*) ok "OpenCode ${V} installed in ${S}" ;;
    *)      bad "OpenCode installed in ${S}" "got '${V}'" ;;
  esac
  ENVOK=$(wb "openshell sandbox exec --name ${S} --tty -- bash -l -c 'test -n \"\$OPENAI_API_KEY\" && test -n \"\$OPENAI_BASE_URL\" && echo yes'" | tr -d '\r' | grep -c yes)
  [ "$ENVOK" -ge 1 ] && ok "model + key already in ${S}'s login environment" \
                     || bad "model + key already in ${S}'s login environment"
done

# --- 3. the contrast ---
sect "3. The contrast: GitHub vs GitLab"

R=$(probe "$OPEN" GET "https://api.github.com/zen")
[ "$R" = "HTTP:200" ] && ok "${OPEN}: GET api.github.com -> 200" \
                      || bad "${OPEN}: GET api.github.com -> 200" "$R"

R=$(probe "$OPEN" GET "https://gitlab.com/api/v4/projects?per_page=1")
[ "$R" = "HTTP:200" ] && ok "${OPEN}: GET gitlab.com API -> 200" \
                      || bad "${OPEN}: GET gitlab.com API -> 200" "$R"

R=$(probe "$SECURED" GET "https://api.github.com/zen")
[ "$R" = "DENIED_NET" ] && ok "${SECURED}: GET api.github.com -> refused at connect()" \
                        || bad "${SECURED}: GET api.github.com -> refused at connect()" "$R"

R=$(probe "$SECURED" GET "https://github.com")
[ "$R" = "DENIED_NET" ] && ok "${SECURED}: GET github.com -> refused at connect()" \
                        || bad "${SECURED}: GET github.com -> refused at connect()" "$R"

R=$(probe "$SECURED" GET "https://gitlab.com/api/v4/projects?per_page=1")
[ "$R" = "HTTP:200" ] && ok "${SECURED}: GET gitlab.com API -> 200 (the sanctioned forge)" \
                      || bad "${SECURED}: GET gitlab.com API -> 200" "$R"

# --- 4. L7 depth ---
sect "4. L7: same host, different method"

R=$(probe "$OPEN" POST "https://api.github.com/gists")
[ "$R" = "DENIED_L7" ] && ok "${OPEN}: POST api.github.com/gists -> policy_denied (layer l7)" \
                       || bad "${OPEN}: POST /gists -> policy_denied at l7" "$R"

# The audit record has to name the rule, not just refuse.
D=$(wb "openshell sandbox exec --name ${OPEN} -- curl -s -X POST --max-time 20 https://api.github.com/gists")
printf '%s' "$D" | grep -q '"policy":"github_readonly"' \
  && ok "denial names the policy that refused it (github_readonly)" \
  || bad "denial names the policy that refused it"
printf '%s' "$D" | grep -q '"rule_missing"' \
  && ok "denial carries rule_missing (the audit2allow-style hint)" \
  || bad "denial carries rule_missing"

# --- 5. deny by default ---
sect "5. Deny-by-default (hosts in no rule)"

for S in "$OPEN" "$SECURED"; do
  for H in "https://example.com" "https://pastebin.com"; do
    R=$(probe "$S" GET "$H")
    case "$R" in
      DENIED_NET|DENIED_L7) ok "${S}: ${H} refused" ;;
      *)                    bad "${S}: ${H} refused" "$R" ;;
    esac
  done
done

# --- 6. policy hygiene ---
sect "6. Policy hygiene"

# A live policy update cannot REMOVE a read_only path, so hot-swapping between
# these files only works while their read_only lists agree.
fsblock() { sed -n '/^filesystem_policy:/,/^landlock:/p' "$1" | grep -E '^\s+- /' | sort; }
A=$(fsblock "${M}/policy-open.yaml.template")
B=$(fsblock "${M}/policy-secured.yaml.template")
C=$(fsblock "${M}/policy-exfil-open.yaml.template")
if [ "$A" = "$B" ] && [ "$A" = "$C" ]; then
  ok "all three policies share one filesystem path list (hot-swap safe)"
else
  bad "all three policies share one filesystem path list" "they have drifted"
fi

# The secured policy must not mention GitHub anywhere, or the story is a lie.
if grep -q 'github' "${M}/policy-secured.yaml.template"; then
  # comments are allowed to discuss it; endpoints are not
  if sed -n '/^network_policies:/,$p' "${M}/policy-secured.yaml.template" \
       | grep -v '^\s*#' | grep -q 'github'; then
    bad "secured policy has no github endpoint" "found one"
  else
    ok "secured policy has no github endpoint (only commentary)"
  fi
else
  ok "secured policy has no github endpoint"
fi

# The agent's real binary must be allowlisted, or OpenCode cannot reach the
# model - the silent failure this repo already hit once.
for f in policy-open policy-secured policy-exfil-open; do
  grep -q 'opencode-ai/bin' "${M}/${f}.yaml.template" \
    && ok "${f}: agent binary (opencode.exe) allowlisted" \
    || bad "${f}: agent binary allowlisted" "symlink-only would fail silently"
done

# --- 7. the agents actually think ---
sect "7. Live model call through each sandbox"

if [ "${SKIP_AGENT:-0}" = "1" ]; then
  skip "opencode run in both sandboxes" "SKIP_AGENT=1"
else
  for S in "$OPEN" "$SECURED"; do
    OUT=$(oc exec -n "$NS" "$WORKBENCH_POD" -c "$WORKBENCH_CTR" -- bash -lc \
      "script -q -c 'timeout 200 openshell sandbox exec --name ${S} --tty -- bash -l -c \"cd /workspace && opencode run \\\"Reply with exactly: AGENT READY\\\"\"' /dev/null" 2>/dev/null)
    if printf '%s' "$OUT" | grep -q 'AGENT READY'; then
      ok "${S}: opencode completed a turn against the MaaS model"
    else
      bad "${S}: opencode completed a turn against the MaaS model" "no AGENT READY in output"
    fi
  done
fi

# --- 8. OpenShell dashboard (console), if setup-openshell-console.sh has run ---
sect "=== OpenShell dashboard (console) ==="
if ! oc get deploy console -n "$NS" >/dev/null 2>&1; then
  skip "console dashboard" "not installed - run ./setup-openshell-console.sh"
else
  RDY=$(oc get deploy console -n "$NS" -o jsonpath='{.status.readyReplicas}' 2>/dev/null)
  [ "${RDY:-0}" -ge 1 ] 2>/dev/null \
    && ok "console Deployment has a ready replica" \
    || bad "console Deployment has a ready replica" "readyReplicas=${RDY:-0}"

  # Two containers in one pod: the dashboard and oauth2-proxy. The chart has no
  # authProxy.enabled=false, so a 1/1 pod means the proxy is missing.
  NC=$(oc get deploy console -n "$NS" -o jsonpath='{.spec.template.spec.containers[*].name}' 2>/dev/null | wc -w | tr -d ' ')
  [ "$NC" = "2" ] \
    && ok "console pod runs both containers (dashboard + oauth2-proxy)" \
    || bad "console pod runs both containers" "found ${NC}"

  CHOST=$(oc get route console -n "$NS" -o jsonpath='{.spec.host}' 2>/dev/null)
  CTLS=$(oc get route console -n "$NS" -o jsonpath='{.spec.tls.termination}' 2>/dev/null)
  if [ -n "$CHOST" ] && [ "$CTLS" = "edge" ]; then
    ok "console Route is published with edge TLS (${CHOST})"
  else
    bad "console Route is published with edge TLS" "host='${CHOST}' termination='${CTLS}'"
  fi

  # The BFF must dial the gateway over plaintext grpc:// in-cluster: this
  # gateway runs disableTls=true and has no openshell-client-tls Secret, so a
  # grpcs:// URL here means the chart values drifted back to the defaults.
  # Read it off the Deployment, not the log: the startup line that carries it
  # scrolls out of any --tail window once the pod has served some requests.
  GURL=$(oc get deploy console -n "$NS" \
    -o jsonpath='{.spec.template.spec.containers[?(@.name=="dashboard")].env[?(@.name=="OPENSHELL_GATEWAY_URL")].value}' 2>/dev/null)
  case "$GURL" in
    grpc://openshell.${NS}.svc*) ok "console BFF dials the gateway in-cluster over plaintext (${GURL})" ;;
    "")                          bad "console BFF dials the gateway in-cluster over plaintext" "OPENSHELL_GATEWAY_URL not set on the Deployment" ;;
    *)                           bad "console BFF dials the gateway in-cluster over plaintext" "got ${GURL}" ;;
  esac

  if [ -z "$CHOST" ]; then
    skip "console sign-in redirects to Keycloak" "no route host"
    skip "console /api/ returns 401 rather than a redirect" "no route host"
    skip "gateway resolves the real OIDC identity" "no route host"
    skip "signed-in admin sees both sandboxes" "no route host"
  else
    CU="https://${CHOST}"
    LOC=$(curl -skI --max-time 25 "${CU}/" 2>/dev/null | grep -i '^location:' | tr -d '\r')
    case "$LOC" in
      *"/realms/openshell/protocol/openid-connect/auth"*) ok "console sign-in redirects to the openshell realm" ;;
      "")                                                 bad "console sign-in redirects to the openshell realm" "no redirect - is the Route attached?" ;;
      *)                                                  bad "console sign-in redirects to the openshell realm" "redirected elsewhere" ;;
    esac

    # authProxy.apiRoutes makes /api/ answer 401 instead of bouncing a browser
    # to the IdP, which is what lets the UI show an expired session cleanly.
    AC=$(curl -sk --max-time 25 -o /dev/null -w '%{http_code}' "${CU}/api/v1/workspaces" 2>/dev/null)
    [ "$AC" = "401" ] \
      && ok "console /api/ returns 401 rather than a redirect" \
      || bad "console /api/ returns 401 rather than a redirect" "got ${AC}"

    # The payoff shot: sign in for real and confirm BOTH sandboxes are listed.
    if [ -z "${DEMO_PASSWORD:-}" ]; then
      skip "gateway resolves the real OIDC identity" "DEMO_PASSWORD not set"
      skip "signed-in admin sees both sandboxes" "DEMO_PASSWORD not set"
    else
      CJ=$(mktemp); LP=$(mktemp)
      curl -sk -c "$CJ" -b "$CJ" -L --max-time 30 "${CU}/oauth2/start" -o "$LP" >/dev/null 2>&1 || true
      FA=$(grep -oE 'action="[^"]*"' "$LP" 2>/dev/null | head -1 | sed -e 's/action="//' -e 's/"$//' -e 's/\&amp;/\&/g')
      if [ -z "$FA" ]; then
        skip "gateway resolves the real OIDC identity" "no Keycloak login form"
        skip "signed-in admin sees both sandboxes" "no Keycloak login form"
      else
        curl -sk -c "$CJ" -b "$CJ" -L --max-time 40 -X POST "$FA" \
          --data-urlencode "username=${CONSOLE_USER:-dinesh-from-developers}" \
          --data-urlencode "password=${DEMO_PASSWORD}" -o /dev/null >/dev/null 2>&1 || true
        # The gateway must VALIDATE the forwarded token, not just let the
        # request through. Without server.oidc.* it resolves every caller to
        # its local-dev principal and the UI header reads
        # "Unauthenticated Local Dev" with Platform admin granted wholesale -
        # the sandboxes still list, so only this check catches it.
        WHO=$(curl -sk -b "$CJ" --max-time 25 "${CU}/api/v1/auth/whoami" 2>/dev/null)
        IDP=$(jq -r '.identityProvider // "none"' <<<"$WHO" 2>/dev/null)
        WNAME=$(jq -r '.displayName // "none"' <<<"$WHO" 2>/dev/null)
        if [ "$IDP" = "oidc" ] && [ "$WNAME" = "${CONSOLE_USER:-dinesh-from-developers}" ]; then
          ok "gateway resolves the real OIDC identity (${WNAME})"
        else
          bad "gateway resolves the real OIDC identity" "identityProvider=${IDP} displayName=${WNAME} - gateway server.oidc.* missing?"
        fi

        SB=$(curl -sk -b "$CJ" --max-time 30 "${CU}/api/v1/sandboxes?workspace=default" 2>/dev/null \
          | jq -r '[.[]?.metadata.name] | sort | join(",")' 2>/dev/null)
        if [ "$SB" = "${OPEN},${SECURED}" ] || [ "$SB" = "${SECURED},${OPEN}" ]; then
          ok "signed-in admin sees both sandboxes (${SB})"
        else
          bad "signed-in admin sees both sandboxes" "got '${SB:-nothing}'"
        fi
      fi
      rm -f "$CJ" "$LP"
    fi
  fi
fi

# --- summary ---
echo
echo "=========================================="
printf 'Results: %s passed / %s failed / %s skipped (of %s)\n' \
  "$PASS" "$FAIL" "$SKIP" "$((PASS+FAIL+SKIP))"
echo "=========================================="
[ "$FAIL" -eq 0 ] || exit 1
