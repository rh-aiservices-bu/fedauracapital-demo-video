#!/usr/bin/env bash
# Install the OpenShell dashboard (ai-openshell/console) next to the gateway
# that setup-openshell.sh installs, so the two sandboxed OpenCode agents are
# visible in a browser instead of only through `openshell sandbox` in the
# workbench terminal.
#
# On screen this is the payoff shot: one page listing
#   opencode-open      READY
#   opencode-secured   READY
# side by side, same image, same gateway, different egress policy.
#
# WHAT THIS NEEDS THAT THE REST OF THE DEMO DOES NOT: an OIDC provider. The
# chart runs oauth2-proxy as a second container in the same pod and there is no
# authProxy.enabled=false, so the dashboard is ALWAYS behind a sign-in. This
# script uses the cluster's RHBK (Red Hat build of Keycloak) and imports a
# SEPARATE realm named `openshell`. The realm backing the cluster's own
# identity provider is left untouched.
#
# Why the gateway is not reconfigured: the upstream guide also adds OIDC to the
# gateway's Helm values, which changes which tokens the gateway accepts and can
# break the CLI flow that verify-openshell.sh exercises. The Fed Aura gateway
# runs server.auth.allowUnauthenticatedUsers=true, so it serves the dashboard's
# calls without that change. Leave it alone unless the dashboard reports
# permission errors, and re-run verify-openshell.sh if you ever add it.
#
# Prerequisites:
#   - ./setup-openshell.sh has run (needs the `openshell` gateway release and
#     its Service in NS, plus the two sandboxes to actually show something)
#   - RHBK running, with a route, in the keycloak namespace
#   - oc (cluster-admin), helm, jq, openssl
#   - DEMO_PASSWORD, used for the dashboard login so it matches every other
#     demo credential
#
# Usage:
#   ./setup-openshell-console.sh
#   DEMO_PASSWORD='s3cret' ./setup-openshell-console.sh
#   CONSOLE_CHART_VERSION=0.1.6 ./setup-openshell-console.sh
#
# Reverse with:
#   helm -n lenora-dev uninstall console
#   oc -n lenora-dev delete secret console-oidc
#   (and delete realm `openshell` in Keycloak if you want it gone)
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
C="${DIR}/manifests/openshell/console"

NS="${NS:-lenora-dev}"
KC_NS="${KC_NS:-keycloak}"
REALM="${REALM:-openshell}"
CONSOLE_USER="${CONSOLE_USER:-dinesh-from-developers}"

# The dashboard and the gateway are versioned together: pick the newest
# dashboard whose first two numbers match the gateway's. The gateway that
# setup-openshell.sh installs is 0.1.x, so this is a 0.1.N.
CONSOLE_CHART_VERSION="${CONSOLE_CHART_VERSION:-0.1.6}"
CONSOLE_CHART="${CONSOLE_CHART:-oci://quay.io/ai-openshell/charts/console}"

for b in oc helm jq openssl; do
  command -v "$b" >/dev/null 2>&1 || { echo "missing $b"; exit 1; }
done

if [ -z "${DEMO_PASSWORD:-}" ]; then
  if [ -t 0 ]; then
    read -rsp "Password for the dashboard login (${CONSOLE_USER}): " DEMO_PASSWORD; echo
  else
    echo "ERROR: DEMO_PASSWORD not set and stdin is not a TTY (background/non-interactive run) — pass the DEMO_PASSWORD env" >&2
    exit 1
  fi
fi
[ -n "$DEMO_PASSWORD" ] || { echo "empty password"; exit 1; }

echo "==> Checking the OpenShell gateway is there"
if ! oc get svc openshell -n "$NS" >/dev/null 2>&1; then
  echo "  no Service/openshell in ${NS} - run ./setup-openshell.sh first" >&2
  exit 1
fi
echo "  Service/openshell found in ${NS}"

APPS_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}')
DASHBOARD_HOST="${DASHBOARD_HOST:-openshell.${APPS_DOMAIN}}"
KC_HOST=$(oc get route -n "$KC_NS" -o jsonpath='{.items[0].spec.host}' 2>/dev/null)
[ -n "$KC_HOST" ] || { echo "  no route in namespace ${KC_NS} - is RHBK installed?" >&2; exit 1; }
ISSUER="https://${KC_HOST}/realms/${REALM}"
echo "  dashboard host: ${DASHBOARD_HOST}"
echo "  issuer:         ${ISSUER}"

# ---------------------------------------------------------------- Keycloak ---
echo "==> Keycloak: admin token"
KC_USER=$(oc get secret keycloak-initial-admin -n "$KC_NS" -o jsonpath='{.data.username}' | base64 -d)
KC_PASS=$(oc get secret keycloak-initial-admin -n "$KC_NS" -o jsonpath='{.data.password}' | base64 -d)
kc_token() {
  curl -sk --max-time 30 -X POST "https://${KC_HOST}/realms/master/protocol/openid-connect/token" \
    -d grant_type=password -d client_id=admin-cli \
    --data-urlencode "username=${KC_USER}" --data-urlencode "password=${KC_PASS}" \
    | jq -r '.access_token // empty'
}
TOK=$(kc_token)
[ -n "$TOK" ] || { echo "  could not get a Keycloak admin token" >&2; exit 1; }
echo "  got one"

echo "==> Keycloak: realm ${REALM}"
if curl -sk --max-time 30 "https://${KC_HOST}/admin/realms/${REALM}" \
     -H "Authorization: Bearer ${TOK}" | jq -e '.realm' >/dev/null 2>&1; then
  echo "  already present, leaving it alone"
else
  # The shipped realm file points the console client at dashboard.example.com;
  # rewrite both URL attributes to this cluster's route before importing, or
  # Keycloak answers "Invalid parameter: redirect_uri" at sign-in.
  TMP_REALM=$(mktemp)
  python3 -I -c "
import json,sys
d=json.load(open('${C}/openshell-realm.json'))
host='${DASHBOARD_HOST}'
for c in d['clients']:
    if c.get('clientId')=='console':
        c['redirectUris']=[f'https://{host}/oauth2/callback']
        c.setdefault('attributes',{})['post.logout.redirect.uris']=f'https://{host}/*'
json.dump(d,open('${TMP_REALM}','w'))
"
  CODE=$(curl -sk --max-time 60 -o /dev/null -w '%{http_code}' \
    -X POST "https://${KC_HOST}/admin/realms" -H "Authorization: Bearer ${TOK}" \
    -H "Content-Type: application/json" --data-binary @"${TMP_REALM}")
  rm -f "$TMP_REALM"
  [ "$CODE" = "201" ] || { echo "  realm import failed (http ${CODE})" >&2; exit 1; }
  echo "  imported (clients openshell-api/console/openshell-cli, groups openshell-admins/openshell-users)"
fi

echo "==> Keycloak: user ${CONSOLE_USER}"
USERID=$(curl -sk --max-time 30 "https://${KC_HOST}/admin/realms/${REALM}/users?username=${CONSOLE_USER}" \
  -H "Authorization: Bearer ${TOK}" | jq -r '.[0].id // empty')
if [ -n "$USERID" ]; then
  echo "  already present (${USERID})"
else
  # emailVerified MUST be true: oauth2-proxy refuses the sign-in of a user
  # whose email is not verified, and the failure shows up as a 500.
  BODY=$(jq -n --arg u "$CONSOLE_USER" --arg p "$DEMO_PASSWORD" '{
    username:$u, email:($u + "@fedauracapital.com"), emailVerified:true, enabled:true,
    groups:["openshell-admins"],
    credentials:[{type:"password", value:$p, temporary:false}]}')
  CODE=$(curl -sk --max-time 30 -o /dev/null -w '%{http_code}' \
    -X POST "https://${KC_HOST}/admin/realms/${REALM}/users" \
    -H "Authorization: Bearer ${TOK}" -H "Content-Type: application/json" -d "$BODY")
  [ "$CODE" = "201" ] || { echo "  user create failed (http ${CODE})" >&2; exit 1; }
  USERID=$(curl -sk --max-time 30 "https://${KC_HOST}/admin/realms/${REALM}/users?username=${CONSOLE_USER}" \
    -H "Authorization: Bearer ${TOK}" | jq -r '.[0].id')
  echo "  created in openshell-admins, email verified"
fi

# An admin sees every workspace. A standard user would also need a per-workspace
# membership (its subject ID pasted into Members), which is not worth doing on a
# shoot day - so the demo login is an admin.
echo "  groups: $(curl -sk --max-time 30 "https://${KC_HOST}/admin/realms/${REALM}/users/${USERID}/groups" \
  -H "Authorization: Bearer ${TOK}" | jq -r '[.[].name]|join(",")')"

echo "==> Keycloak: check the token the gateway will see"
CID=$(curl -sk --max-time 30 "https://${KC_HOST}/admin/realms/${REALM}/clients?clientId=console" \
  -H "Authorization: Bearer ${TOK}" | jq -r '.[0].id')
EVAL=$(curl -sk --max-time 30 \
  "https://${KC_HOST}/admin/realms/${REALM}/clients/${CID}/evaluate-scopes/generate-example-access-token?userId=${USERID}&scope=" \
  -H "Authorization: Bearer ${TOK}")
AUD=$(jq -r '.aud // "none"' <<<"$EVAL")
ROLES=$(jq -r '.resource_access["openshell-api"].roles // [] | join(",")' <<<"$EVAL")
echo "  aud=${AUD} roles=${ROLES:-none}"
if [ "$AUD" != "openshell-api" ] || [ -z "$ROLES" ]; then
  echo "  WARNING: the access token is missing the audience or the role - sign-in will fail with an 'aud' error" >&2
fi

# ------------------------------------------------------------------ Secret ---
echo "==> Secret console-oidc in ${NS}"
CLIENT_SECRET=$(curl -sk --max-time 30 "https://${KC_HOST}/admin/realms/${REALM}/clients/${CID}/client-secret" \
  -H "Authorization: Bearer ${TOK}" | jq -r '.value // empty')
[ -n "$CLIENT_SECRET" ] || { echo "  could not read the console client secret" >&2; exit 1; }
if oc get secret console-oidc -n "$NS" >/dev/null 2>&1; then
  # Keep the existing cookie-secret: replacing it logs everyone out.
  COOKIE=$(oc get secret console-oidc -n "$NS" -o jsonpath='{.data.cookie-secret}' | base64 -d)
  echo "  exists, refreshing client-secret and keeping the cookie-secret"
else
  COOKIE=$(openssl rand -hex 16)   # 32 chars, which oauth2-proxy reads as 32 bytes
  echo "  creating"
fi
oc create secret generic console-oidc -n "$NS" \
  --from-literal=client-secret="$CLIENT_SECRET" \
  --from-literal=cookie-secret="$COOKIE" \
  --dry-run=client -o yaml | oc apply -f - >/dev/null

# ------------------------------------------------------------------- Chart ---
echo "==> helm upgrade --install console (chart ${CONSOLE_CHART_VERSION})"
VALUES=$(mktemp)
sed -e "s|__ISSUER__|${ISSUER}|g" \
    -e "s|__DASHBOARD_HOST__|${DASHBOARD_HOST}|g" \
    "${C}/console-values.yaml.template" > "$VALUES"
helm upgrade --install console "$CONSOLE_CHART" \
  --version "$CONSOLE_CHART_VERSION" --namespace "$NS" -f "$VALUES" --timeout 5m >/dev/null
rm -f "$VALUES"
oc -n "$NS" rollout status deploy/console --timeout=180s

echo
echo "OpenShell dashboard: https://${DASHBOARD_HOST}"
echo "  sign in as ${CONSOLE_USER} with the demo password"
echo "  it is an openshell-admin, so workspace 'default' and both sandboxes are listed"
echo "  verify with ./verify-openshell.sh"
