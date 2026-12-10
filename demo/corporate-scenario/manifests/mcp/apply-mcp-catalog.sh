#!/usr/bin/env bash
# Fed Aura Capital: register the demo's own MCP catalog source in RHOAI.
#
# The dashboard reads MCP catalogs from cm/mcp-catalog-sources in
# rhoai-model-registries. Its `sources.yaml` lists the catalogs; each catalog is
# a YAML file the pod can open. The shipped "Community MCP" catalog lives at
# /shared-data/..., which is an emptyDir a init container (catalog-data-init)
# fills from the image - so nothing can be ADDED there declaratively.
#
# The same ConfigMap is also mounted at /data/user-mcp-sources, so a catalog
# added as a KEY of this ConfigMap shows up as a file at
#   <key>
# and that is the path we register, as a bare filename - the same convention the
# dashboard's own Add source form uses (verified against
# GET /model-registry/api/v1/settings/mcp_catalog/source_configs/<id>, which
# returns yamlCatalogPath: fed_aura_capital_mcp_servers.yaml). Keeping the same
# id as the form means this script UPDATES that source instead of adding a
# second copy of it.
#
# Usage:
#   ./apply-mcp-catalog.sh            # apply, restart the catalog pod, verify
#   ./apply-mcp-catalog.sh --check    # show what is registered now, change nothing
set -uo pipefail

NS=${NS:-rhoai-model-registries}
CM=${CM:-mcp-catalog-sources}
HERE=$(cd "$(dirname "$0")" && pwd)
CATALOG_FILE=${CATALOG_FILE:-"$HERE/fedaura-mcp-servers-catalog.yaml"}
CAT_NAME=${CAT_NAME:-"Fed Aura Capital MCP Servers"}
CAT_ID=${CAT_ID:-fed_aura_capital_mcp_servers}
KEY=${KEY:-"${CAT_ID}.yaml"}

oc whoami >/dev/null 2>&1 || { echo "not logged in to a cluster"; exit 1; }
[ -f "$CATALOG_FILE" ] || { echo "catalog file not found: $CATALOG_FILE"; exit 1; }

show() {
  echo "=== ${CM} keys ==="
  oc get cm "$CM" -n "$NS" -o jsonpath='{range $k,$v := .data}{"  "}{$k}{"\n"}{end}'
  echo "=== sources.yaml ==="
  oc get cm "$CM" -n "$NS" -o jsonpath='{.data.sources\.yaml}' | sed 's/^/  /'
  echo
}

if [ "${1:-}" = "--check" ]; then show; exit 0; fi

echo "Registering '${CAT_NAME}' in ${NS}/${CM}"
echo "  catalog file: ${CATALOG_FILE}"
echo "  catalog key:  ${KEY}"
echo

# Build the merge patch: the catalog file as a new key, plus the catalog entry
# appended to sources.yaml (idempotent - re-running does not duplicate it).
CUR_SOURCES=$(oc get cm "$CM" -n "$NS" -o jsonpath='{.data.sources\.yaml}' 2>/dev/null)
PATCH=$(CUR="$CUR_SOURCES" CATALOG_FILE="$CATALOG_FILE" KEY="$KEY" \
        CAT_NAME="$CAT_NAME" CAT_ID="$CAT_ID" python3 - <<'PY'
import json, os, yaml
cur = os.environ.get("CUR") or ""
doc = yaml.safe_load(cur) if cur.strip() else None
if not isinstance(doc, dict):
    doc = {}
cats = doc.get("mcp_catalogs")
if not isinstance(cats, list):
    cats = []
entry = {
    "name": os.environ["CAT_NAME"],
    "id": os.environ["CAT_ID"],
    "enabled": True,
    "type": "yaml",
    "properties": {"yamlCatalogPath": os.environ["KEY"]},
}
cats = [c for c in cats if not (isinstance(c, dict) and c.get("id") == entry["id"])]
cats.append(entry)
doc["mcp_catalogs"] = cats
body = open(os.environ["CATALOG_FILE"]).read()
yaml.safe_load(body)  # fail loudly on a broken catalog instead of shipping it
print(json.dumps({"data": {
    "sources.yaml": yaml.safe_dump(doc, sort_keys=False, default_flow_style=False),
    os.environ["KEY"]: body,
}}))
PY
) || { echo "failed to build the patch"; exit 1; }

oc patch cm "$CM" -n "$NS" --type merge -p "$PATCH" || exit 1
echo

# The dashboard's catalog service reads the files at start, so restart it.
DEPLOY=$(oc get deploy -n "$NS" -o name 2>/dev/null \
  | xargs -I{} sh -c "oc get {} -n $NS -o jsonpath='{.metadata.name} {.spec.template.spec.volumes[*].configMap.name}{\"\n\"}'" 2>/dev/null \
  | awk -v cm="$CM" '$0 ~ cm {print $1; exit}')
if [ -n "${DEPLOY:-}" ]; then
  echo "restarting deploy/${DEPLOY} so it re-reads the catalogs"
  oc rollout restart deploy/"$DEPLOY" -n "$NS"
  oc rollout status deploy/"$DEPLOY" -n "$NS" --timeout=180s
else
  echo "WARNING: no deployment mounts ${CM} - restart the catalog pod by hand"
fi
echo

show
SERVERS=$(python3 -c "import yaml,sys;d=yaml.safe_load(open('$CATALOG_FILE'));print(len(d.get('mcp_servers') or []))")
echo "Done. ${SERVERS} server(s) registered under '${CAT_NAME}'."
echo "Check it at: Settings -> MCP resources -> MCP catalog sources"
