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
still reference the model, and they still render as tiers in the dashboard
next to Fed Aura's own.

> Correction (2026-12-14, verified on sandbox3524): both DO have subjects -
> `spec.owner.groups` is `system:authenticated` on each, not empty. The 403
> behaviour was still correct because visibility is governed by the
> MaaSAuthPolicy, not by the subscription, and `setup-demo.sh` removes that.

`setup-demo.sh` now deletes them as part of the base-model hide: the same
`system:authenticated` matcher runs over MaaSSubscription `spec.owner` as well
as MaaSAuthPolicy `spec.subjects`. On a workshop GitOps cluster they are owned
by `admin-maas`, so pause that app first or selfHeal puts them straight back.

Done by hand on a cluster where the script already ran:

```bash
oc delete maassubscription qwen3-235b-a22b-free qwen3-235b-a22b-premium \
  -n models-as-a-service
```

qwen3 itself is now granted to the developers division (`fedaura-developers`
auth policy and subscription, 250K/h and 10M/720h), so Dinesh and Richard see it
and the other six divisions still do not.

> Correction (2026-12-14, sandbox3524): the key below is live again on this
> cluster. `qwen3-235b-a22b` answers 200 through the gateway with a real
> completion and drives tool calls (`finish_reason: tool_calls`). Re-test before
> assuming the revocation still holds.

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

## Do not scale odh-notebook-controller-manager up (RHOAIENG-104015)

`odh-notebook-controller-manager` is deliberately kept at **0 replicas**. That is
workaround 1 from RHOAIENG-104015: on RHOAI 3.6 the per-workbench HTTPRoute
`nb-<ns>-<name>` is created with no `spec.hostnames`, while `rhods-dashboard` has
one, so the two land in different Envoy virtual hosts and `/notebook/<ns>/<name>`
is only ever matched against the dashboard's `PathPrefix /`. The browser shows
the dashboard's own "We can't find that page" while the workbench is perfectly
healthy. The fix is to put the hostname on the `nb-*` routes, and the controller
reverts that in ~20s unless it is paused.

Scaling it up therefore breaks every workbench URL. Confirmed the hard way on
2026-11-18 while bumping the workbench image.

The cost of leaving it at 0: workbench lifecycle does not reconcile - start,
stop and image changes do nothing. So any workbench change is a four-step loop:

```bash
# 1. let the controller run so the Notebook write is admitted
oc scale deploy/odh-notebook-controller-manager -n redhat-ods-applications --replicas=1
# 2. make the change (the mutating webhook is failurePolicy: Fail, so this is
#    rejected outright while the controller is at 0 - including the dashboard's
#    own "Update to the latest version" button)
# 3. pause it again
oc scale deploy/odh-notebook-controller-manager -n redhat-ods-applications --replicas=0
# 4. re-apply the hostnames it just wiped
H=$(oc get route data-science-gateway -n openshift-ingress -o jsonpath='{.spec.host}')
for r in $(oc get httproute -n redhat-ods-applications -o name | grep '/nb-'); do
  oc patch $r -n redhat-ods-applications --type=merge -p "{\"spec\":{\"hostnames\":[\"$H\"]}}"
done
```

Verify by which upstream serves the path, not by the HTTP code - unauthenticated
curl gets a 302 either way:

```bash
oc logs -n openshift-ingress <data-science-gateway-pod> -c istio-proxy | grep /notebook/
# good: upstream ...-kube-rbac-proxy.<ns>.svc     bad: upstream rhods-dashboard...
```

Workaround 2 in the ticket (drop `spec.hostnames` from `rhods-dashboard`) is NOT
available on this cluster: `maas-consumer-portal` now carries the hostname too,
so removing the dashboard's would re-trigger RHOAIENG-101883 and 404 the
dashboard instead. The ticket records that route as having no hostname, so this
is a change since it was filed.

While it is paused the `Workbenches` CR reports `Degraded=True` with
"deployment odh-notebook-controller-manager is scaled to zero". That is expected,
not a second fault.

## Workbench image

The Lenora workbench runs `code-server-notebook:3.6` (code-server 4.122.1).
Bumping the tag alone is not enough to clear the dashboard's "Deprecated" badge:
`notebooks.opendatahub.io/last-image-version-git-commit-selection` must also match
the tag's `opendatahub.io/notebook-build-commit` (3.6 = `473b65d`), because that
is what `getImageStatus` compares.

Two things to know before changing it again:

- Patch the container with a **JSON** patch, not `--type merge`. A merge patch
  replaces the whole `containers` array; the controller re-injects its own mounts
  and env but NOT the user-defined PVC mount, so `/opt/app-root/src` silently
  disappears and the workbench comes up with an empty home.
- The PVC tooling survives an image change because `$HOME/bin` is the second
  entry of the image's default PATH. Verified on 3.6: openshell CLI resolves,
  its gateway registration persists, Zoo Code 3.94.0 and OpenCode are still in
  place.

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
