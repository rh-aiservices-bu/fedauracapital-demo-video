#!/usr/bin/env bash
# Fed Aura Capital: register the demo's MCP servers in the RHOAI MCP registry.
#
# The registry is MLflow-backed and lives behind the dashboard, so this is HTTP,
# not kubectl. Everything below was worked out against RHOAI 3.6 on 2026-11-16;
# the shapes are fussy, so they are spelled out:
#
#   POST   /mcp-servers                        {"data":{"name","display_name","description"}}
#   POST   /mcp-servers/<name>/versions        {"name","version","server_json":{...}}
#   PATCH  /mcp-servers/<name>/versions/<ver>  {"tools":[...]}      <- tool list lives on the VERSION
#   PATCH  /mcp-servers/<name>/versions/<ver>  {"status":"active"}  <- so does status
#   PATCH  /mcp-servers/<name>                 {"display_name": ...}
#
# Gotchas found the hard way:
#   - `name` must be sent inside a "data" envelope or you get "name is required".
#   - status is NOT settable on the server, only on a version. PATCHing the
#     server with {"status":"active"} returns 200 and silently keeps "draft".
#   - the workspace is a HEADER (x-mlflow-workspace), not a path segment, and it
#     must equal an existing namespace or you get RESOURCE_DOES_NOT_EXIST.
#   - GET /mcp-servers without include_all=true hides draft servers, which is
#     why the Registry tab can look empty while entries exist.
#
# ACCESS ENDPOINTS: an entry only appears in the Gen AI playground's MCP list
# once it has an access endpoint, and the resolved tool list the playground
# shows comes from that record. The REST path for creating one was not
# identified, so this script stops short of it and prints the UI steps, which
# are verified to work:
#   AI hub > MCP servers > Registry > <server> > Access endpoints > Add endpoint
#     Endpoint URL : http://<svc>.<ns>.svc.cluster.local:<port>/mcp
#     Version      : the version you registered
#     Transport    : Streamable HTTP
#
# Usage:
#   ./register-mcp-servers.sh [namespace]      # default: lenora-dev
set -uo pipefail

NS=${1:-${NS:-lenora-dev}}
HERE=$(cd "$(dirname "$0")" && pwd)

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }
DOMAIN=$(oc get ingresses.config/cluster -o jsonpath='{.spec.domain}')
DASH=${DASH:-"https://rh-ai.${DOMAIN}"}
API="${DASH}/mlflow/ajax-api/3.0/mlflow"
TOKEN=$(oc whoami -t)

hdr=(-H "Authorization: Bearer ${TOKEN}" -H 'Content-Type: application/json' -H "x-mlflow-workspace: ${NS}")

api() { # api <method> <path> [body]
  local m=$1 p=$2 body=${3:-}
  if [ -n "$body" ]; then
    curl -sk -X "$m" "${hdr[@]}" -d "$body" "${API}${p}"
  else
    curl -sk -X "$m" "${hdr[@]}" "${API}${p}"
  fi
}

# Fail fast and loudly if the token is not accepted, rather than emitting a
# string of confusing 403s further down.
probe=$(curl -sk -o /dev/null -w '%{http_code}' "${hdr[@]}" "${API}/mcp-servers?max_results=1")
if [ "$probe" != "200" ]; then
  echo "ERROR: the MCP registry API answered ${probe} for this token."
  echo "  The dashboard sits behind an oauth-proxy; if it will not take a bearer"
  echo "  token, register through the UI instead:"
  echo "    AI hub > MCP servers > Registry > Create MCP server"
  echo "  and paste the server.json from ${HERE}/server-json/."
  exit 1
fi

register() { # register <name> <display> <description> <server_json_file> <tools_file> <version>
  local name=$1 display=$2 desc=$3 sj=$4 tools=$5 ver=$6
  local enc; enc=$(python3 -c "import urllib.parse,sys;print(urllib.parse.quote(sys.argv[1],safe=''))" "$name")
  echo "  ${name}"

  # 1. the server record (idempotent: RESOURCE_ALREADY_EXISTS is fine)
  local out
  out=$(api POST /mcp-servers "$(python3 - "$name" "$display" "$desc" <<'PY'
import json,sys
print(json.dumps({"data":{"name":sys.argv[1],"display_name":sys.argv[2],"description":sys.argv[3]}}))
PY
)")
  case "$out" in
    *RESOURCE_ALREADY_EXISTS*) echo "    server: already present" ;;
    *'"name"'*)                echo "    server: created" ;;
    *)                         echo "    server: unexpected -> $(echo "$out" | head -c 160)" ;;
  esac

  # display_name is ignored on create in some builds, so set it explicitly
  api PATCH "/mcp-servers/${enc}" "{\"display_name\":\"${display}\"}" >/dev/null

  # 2. the version, carrying server.json
  out=$(api POST "/mcp-servers/${enc}/versions" "$(python3 - "$name" "$ver" "$sj" <<'PY'
import json,sys
name,ver,path=sys.argv[1],sys.argv[2],sys.argv[3]
print(json.dumps({"name":name,"version":ver,"server_json":json.load(open(path))}))
PY
)")
  case "$out" in
    *ALREADY_EXISTS*) echo "    version ${ver}: already present" ;;
    *'"version"'*)    echo "    version ${ver}: created" ;;
    *)                echo "    version ${ver}: unexpected -> $(echo "$out" | head -c 160)" ;;
  esac

  # 3. tools on the version (this is what the catalog/playground renders)
  if [ -f "$tools" ]; then
    out=$(api PATCH "/mcp-servers/${enc}/versions/${ver}" "{\"tools\":$(cat "$tools")}")
    echo "    tools: $(echo "$out" | python3 -c "import json,sys;print(len(json.load(sys.stdin).get('tools') or []))" 2>/dev/null || echo '?') registered"
  fi

  # 4. activate the VERSION (not the server)
  out=$(api PATCH "/mcp-servers/${enc}/versions/${ver}" '{"status":"active"}')
  echo "    status: $(echo "$out" | python3 -c "import json,sys;print(json.load(sys.stdin).get('status'))" 2>/dev/null || echo '?')"
}

echo "Registering MCP servers in workspace ${NS}"
register io.fedauracapital/risk-server "MCP Risk Server" \
  "Underwriting risk tools for mortgage applications, federated through the Red Hat AI MCP Gateway under the risk_ prefix." \
  "${HERE}/server-json/risk-server.json" "${HERE}/server-json/risk-tools.json" 1.0.0
register com.redhat.aiservices/mcp-weather "Weather Forecast" \
  "Real-time US weather forecasts by coordinates (National Weather Service). Served over streamable-http by a zero-dependency shim." \
  "${HERE}/server-json/mcp-weather.json" "${HERE}/server-json/weather-tools.json" 1.1.0

echo
echo "Registered servers:"
curl -sk "${hdr[@]}" "${API}/mcp-servers?max_results=50&include_all=true" \
  | python3 -c "
import json,sys
for s in (json.load(sys.stdin).get('mcp_servers') or []):
    print('  %-34s %-20s %-7s v%s' % (s['name'], s.get('display_name'), s.get('status'), s.get('latest_version')))
" 2>/dev/null || echo "  (could not list)"

echo
echo "LAST STEP, in the UI (no REST path identified for this):"
echo "  AI hub > MCP servers > Registry > <server> > Access endpoints > Add endpoint"
echo "    risk   : http://mcp-risk-server.${NS}.svc.cluster.local:8081/mcp  (Streamable HTTP, v1.0.0)"
echo "    weather: http://mcp-weather.${NS}.svc.cluster.local:3001/mcp      (Streamable HTTP, v1.1.0)"
echo "  Without it the server will NOT appear in the Gen AI playground MCP list."
