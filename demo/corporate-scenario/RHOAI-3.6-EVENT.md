# RHOAI 3.6 demo event - state and gaps

Prep notes for the Fed Aura Capital demo on RHOAI **3.6.0-ea.2**, cluster
`ocp.7wzjt.sandbox2233`. Everything below was checked against that live cluster
on **2026-11-18**; where something is unverified it says so.

Read `manifests/mcp/README.md` and `manifests/autorag/README.md` for the detail.
This file is the shoot-day summary and the honest list of what is still missing.

## Added for 3.6

| Piece | Where |
|-------|-------|
| `bge-m3` as a real MaaS embedding model | `manifests/model-embeddings-bge-m3.yaml` |
| AutoRAG evaluation-dataset repair | `manifests/autorag/` |
| MCP gateway broker wiring | `manifests/mcp/mcp-gateway/02-broker/` |
| MCP gateway test UI with MLflow tracing | `manifests/mcp/test-ui/` |
| Prometheus TSDB cap (cluster prereq) | `manifests/cluster-monitoring-retention.yaml` |

## Three traps that cost real time

**The Keycloak `groups` scope.** A default RHBK realm defines no `groups` client
scope and no group-membership mapper, so asking for it returns
`400 invalid_scope`. The gateway was *publishing* `groups` in its
`/.well-known/oauth-protected-resource/mcp` metadata, and the AuthPolicy's
`WWW-Authenticate` header points clients at that document - so the trap was not
just the test UI's default, it was anything doing proper OAuth discovery. Fixed
in both places; the gateway now advertises `["openid","roles"]`. Nothing needs
the claim: the AuthPolicy has no authorization rules.

**The AutoRAG dataset keys.** The shipped `autorag-test-data.json` uses
`correct_answer_document_ids` with bare basenames. RHOAI 3.6 wants
`correct_answer_document_keys` with full S3 object keys (`docs/fha.pdf`). The
rename is a hard failure, which is fine. The basenames are the dangerous half:
the pipeline runs to completion and scores **0 on every retrieval**. A silent
wrong result is worse than a crash.

**Prometheus filling a node.** Cluster monitoring runs on an `emptyDir` with 15d
retention and no size cap. After ~13 days each replica hit 47G, the node went
`DiskPressure=True`, and the eviction cascade killed the AutoRAG run plus pgvector
in two workspaces, nemo-guardrails, mariadb, ds-pipeline and model-catalog. The
pipeline error says `ephemeral-storage`, nothing about Prometheus.

## Verified working

- AutoRAG run `FedAuraAutoRAG` in `wksp-user1` **Succeeded** in 30 min. Winner
  Pattern 3, `claude-opus-5-1` + `bge-m3`, overall score 0.962.
- `POST /v1/embeddings` on `bge-m3` through the MaaS gateway: 200, 1024 dims.
- MCP gateway: Keycloak JWT **and** `oc whoami -t` both reach `/mcp`; no token
  gives 401; `tools/call risk_calculate_dti` returns 26.7 / "Low".
- Test UI in `lenora-dev` with MLflow spans landing in the `mcp-gateway`
  experiment.
- All nine `02-broker/` manifests are `oc diff`-clean against the cluster.
- All four `showroom-userdata` ConfigMaps are **in sync** with the qwen provider
  secret. See the open item below though: that key is now revoked upstream, so
  "in sync" currently means "all 21 copies are equally dead".

## Still open

**`fedaura-maas` and `fedaura-vectordb` exist only in `wksp-user1`.** `user2`,
`user3` and `user4` have `automl`, `autorag`, `eval-s3-credentials` and
`pipeline` but not the MaaS or vector-DB connections, so AutoRAG cannot be run in
those workspaces. Fine for a single-presenter demo, blocking for a workshop.
Note the AutoRAG BFF classifies these by **data key names**, not by the
`opendatahub.io/dashboard` label, so they do not show up in a label-filtered
listing.

**The qwen3 Free and Premium tiers were never removed.** The ask was that qwen3
be available to Fed Aura developers only, but `qwen3-235b-a22b-free`
("Free Tier") and `qwen3-235b-a22b-premium` ("Premium Tier") still exist and
still reference the model. Both have **no subjects**, so they grant nothing to
anyone and the 403 behaviour is correct - but they still render as tiers in the
dashboard. To finish it:

```bash
oc delete maassubscription qwen3-235b-a22b-free qwen3-235b-a22b-premium \
  -n models-as-a-service
```

Left undone deliberately rather than deleted as a side effect of a commit.

**The qwen3 upstream key is revoked (2026-11-18).** The upstream LiteLLM proxy
rejects it with

```
401 token_not_found_in_db - Invalid proxy server token passed.
Received API Key = sk-...ht0g ... Unable to find token in cache or
`LiteLLM_VerificationTokenTable`
```

Reproduced straight against `https://maas-rhdp.apps.maas.redhatworkshops.io/v1/models`
with no gateway involved, so nothing on this cluster is at fault - the token is
simply gone from the upstream's database (revoked, or the proxy's DB was reset).
The upstream itself is healthy (`/health/liveliness` 200) and every other model
still answers 200 through the gateway: `claude-opus-5-1`, `gemini-3-pro`,
`terra-large-context`, `bge-m3`.

Two traps that come with it:

- **The CRs still report `Ready=True`.** `ExternalModel` and `MaaSModelRef`
  readiness checks reachability, not authentication, so the dashboard shows
  qwen3 as healthy while every call fails. Do not trust the green status here.
- **Through the gateway the failure is a 60s hang, not a clean 401.** The
  dashboard playground gets the 401 propagated in ~260ms, but a direct
  `curl` to `/v1/chat/completions` sits for ~60s and ends in
  `401 DC downstream_remote_disconnect` with no body. Budget for the pause if
  you demo it before rotating.

Rotating means **21 locations**, which must move together or the workspaces
disagree with the gateway:

| Where | Count |
|-------|-------|
| `external-models/qwen3-235b-a22b-api-key` (the provider secret) | 1 |
| secrets in `wksp-user1`..`user4` | 4 each = 16 |
| `showroom-userdata` ConfigMap (`user_data.yml`) in `showroom-7wzjt-user1`..`user4` | 4 |

The provider secret is the one that unblocks inference:

```bash
oc create secret generic qwen3-235b-a22b-api-key -n external-models \
  --from-literal=api-key='<NEW_KEY>' --dry-run=client -o yaml | oc apply -f -
# keep the labels the controller needs
oc label secret qwen3-235b-a22b-api-key -n external-models --overwrite \
  inference.llm-d.ai/ipp-managed=true inference.networking.k8s.io/bbr-managed=true
```

**`admin-all-models` is not repo-managed.** The subscription and its
`admin-all-models-access` AuthPolicy exist only on the cluster, so the two
patches that grant `bge-m3` to the admin tier live as comments in
`manifests/model-embeddings-bge-m3.yaml` rather than as applied manifests.
Without them the model is `Ready` but every caller gets 403.

**Scripts not yet run end to end.** `manifests/mcp/mcp-gateway/deploy-mcp-gateway.sh`,
`manifests/mcp/apply-mcp-catalog.sh`,
`manifests/mcp/registry/register-mcp-servers.sh`,
`manifests/mcp/weather-streamable-http/apply-weather-mcp.sh` and `setup-mcp.sh`
were written after the objects already existed. Syntax-checked, unrun.
`build-and-deploy.sh` and `manifests/autorag/fix-autorag-test-data.sh` *have*
been run.

**MaaS does not type its models.** `/maas-api/v1/models` returns no `model_type`,
so the AutoRAG picker lists all models under both Foundation and Embedding. The
separation is naming convention only - `bge-m3` still appears as a selectable
foundation model, and chat models still appear as selectable embedders. Worth a
RHOAIENG ticket.

**The broker Service is unauthenticated.** `mcp-gateway:8080` (the broker, not
the Envoy proxy) serves `tools/list` and tool calls with no token, from any pod
in the cluster. A NetworkPolicy limiting it to the gateway pods is the fix; not
written here because it was never tested and the broker also serves gRPC on
50051 to its controller.

**Prometheus still has no PVC.** The retention cap stops it filling the node but
the TSDB is still an `emptyDir`, so every restart loses all history. A
`volumeClaimTemplate` is the real fix.

## Credentials

Nothing secret is in this repo, and nothing secret should be added to it. The
demo values all come off the cluster:

```bash
# Keycloak admin console  https://sso.$DOMAIN/admin/  (realm "keycloak", not master)
oc get secret keycloak-initial-admin -n keycloak \
  -o go-template='{{.data.username|base64decode}} / {{.data.password|base64decode}}{{"\n"}}'

# idp-4-ocp client secret (confidential client, so it is required)
oc get secret openid-client-secret-bb6zw -n openshift-config \
  -o jsonpath='{.data.clientSecret}' | base64 -d

# realm users and passwords (admin, user1..user4)
oc get keycloakrealmimport keycloak -n keycloak -o json \
  | jq -r '.spec.realm.users[] | "\(.username) / \(.credentials[0].value)"'

# pgvector / vector-DB and MaaS connection values in a workspace
oc get secret fedaura-vectordb fedaura-maas -n wksp-user1 -o json \
  | jq -r '.items[] | .metadata.name, (.data | map_values(@base64d))'
```

The upstream provider keys live in `ignore/fedaura-cloud.env` and
`ignore/fedaura-upstreams.env`, which `.gitignore` excludes.

The test UI prefills the issuer, client ID, username and scope from its
Deployment env, but **not** the client secret or the password - those stay typed
in, so they are never in a manifest or in git.
