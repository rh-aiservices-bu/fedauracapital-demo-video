# MCP for the Fed Aura demo

Four things, often confused with each other. This is the order they have to
happen in, and what each one actually buys you.

| # | Thing | Lives in | Without it |
|---|-------|----------|------------|
| 1 | **Deployment** | `MCPServer` CRs | nothing is running |
| 2 | **Catalog** | a custom catalog source | servers are invisible in AI hub > Catalog |
| 3 | **Registry** | MLflow-backed entries + access endpoints | server does not appear in the playground |
| 4 | **Gateway** | MCP Gateway operator (Tech Preview) | no single broker in front of the servers |

Run the lot with `../../setup-mcp.sh` (add `--with-gateway` for 4).

## 1. Deployment

`mcpserver-risk.yaml`, `weather-streamable-http/mcpserver-weather.yaml`.

The RHOAI MCPServer controller does not just start a pod. It proves the endpoint
by running an MCP **streamable-http** handshake against it - POST `initialize`,
take the `Mcp-Session-Id`, then `tools/list` - and only then reports Ready. Two
consequences bit us:

**The image needs its command spelled out.** `mortgage-ai-api:latest` has no
ENTRYPOINT and its Cmd is `uvicorn src.main:app` (the REST API, not the MCP
server). Deploy it as-is and the pod dies with `CreateContainerError`. It needs:

```yaml
config:
  arguments: [python, -m, src.mcp_server]
```

**A legacy SSE server can never go Ready.** `mcp-weather:0.1.0-amd64` only
implements the old SSE transport (`GET /sse` to open the stream, `POST /message`
to send). The controller POSTs `initialize` to the endpoint URL itself, there is
no POST route there, and you get:

```
MCP endpoint is not serving a valid MCP protocol: calling "initialize":
sending "initialize": failed to connect (session ID: ): session not found
```

No `path` value fixes that: `/sse` has no POST, `/mcp` does not exist, and
`/message` has no session without the GET stream first. It is also why the
gateway broker rejects that image as "likely a legacy SSE server".

The fix in `weather-streamable-http/` keeps the image (node is already in it, so
no new pull) and runs `server.js` from a ConfigMap instead of `index.js`. Same
`getforecast` tool, same NWS source, same output, zero npm dependencies - just
streamable-http. Result: Ready in ~5s with 0 handshake retries.

## 2. Catalog (custom)

`fedaura-mcp-servers-catalog.yaml` + `apply-mcp-catalog.sh`.

The schema is the same one the shipped "Community MCP" source uses. Required per
server: `name`, `provider`, `description`, `version`. The ones that earn their
keep:

- `runtimeMetadata.defaultArgs` / `defaultPort` - what the **Deploy MCP server**
  dialog prefills. This is what makes deploy-from-catalog produce a working pod
  instead of `CreateContainerError`.
- `tools[].accessType: read_only` - renders the "Read only tools" badge.
- `securityIndicators` - the Verified source / Secure endpoint badges.
- `logo` - a `data:image/svg+xml;base64,...` URI. Both entries use the same
  house icon so the source reads as one family.

Two traps:

- **Versions accumulate.** Bump a server's `version` and the catalog keeps the
  old record too, so you get two cards for one server. Disable/enable does not
  prune it. The only clean fix found was deleting the source and re-adding it -
  which reassigns catalog ids, so any registry entry whose icon URL points at
  `/mcp_catalog/mcp_servers/<id>/logo` needs repointing afterwards.
- The UI stores the source with `id` derived from the name and
  `yamlCatalogPath` as a bare filename (`fed_aura_capital_mcp_servers.yaml`).
  `apply-mcp-catalog.sh` uses those same values so it updates that source rather
  than creating a second one.

UI equivalent, which is verified to work:
Settings > MCP resources > MCP catalog sources > **Add source** -> name +
paste/upload the YAML -> **Preview** (expect "2 of 2 MCP servers included") ->
**Add**.

## 3. Registry

`registry/register-mcp-servers.sh`, payloads in `registry/server-json/`
(generated from the catalog file, so there is one source of truth).

MLflow-backed, so HTTP rather than kubectl, and the shapes are fussy:

```
POST   /mcp-servers                        {"data":{"name",...}}   <- "data" envelope required
POST   /mcp-servers/<name>/versions        {"name","version","server_json"}
PATCH  /mcp-servers/<name>/versions/<ver>  {"tools":[...]}
PATCH  /mcp-servers/<name>/versions/<ver>  {"status":"active"}
```

- **Status lives on the version, not the server.** PATCHing the server with
  `{"status":"active"}` returns 200 and silently stays `draft`.
- The workspace is the header `x-mlflow-workspace`, and it must equal a real
  namespace.
- `GET /mcp-servers` without `include_all=true` hides drafts, so the Registry
  tab can look empty while entries exist.
- **An access endpoint is what makes a server usable.** Until one exists the
  server does not show up in the Gen AI playground's MCP list, and the tool
  count the playground displays comes from that record. Deploying *from the
  registry* creates it for you; a hand-applied CR does not. No REST path for
  creating one was identified - do it in the UI:
  Registry > server > Access endpoints > **Add endpoint**.
- Link a deployment to its registry entry with these annotations on the
  MCPServer, or the Deployments tab shows "-" for name and version:

```yaml
mcp.opendatahub.io/display-name: Weather Forecast
mcp.opendatahub.io/registry-server: com.redhat.aiservices/mcp-weather
mcp.opendatahub.io/registry-version: 1.1.0
```

## 4. Gateway (Tech Preview)

`mcp-gateway/deploy-mcp-gateway.sh`.

It is **its own operator**, not part of RHCL, and it works on RHCL 1.4 - it does
not need 1.5. The operator install is scripted; the broker wiring
(MCPGatewayExtension, ReferenceGrant, Gateway listeners, MCPServerRegistration,
HTTPRoute) comes from the upstream guide, whose manifests are the authority:

<https://rh-aiservices-bu.github.io/mcp-gateway-guide/>

Drop those into `mcp-gateway/02-broker/` and the script applies them in order.
What the guide does not stress:

- the broker is **streamable-http only** (hence the weather shim above);
- a registered server's tools are federated under a prefix, so the risk server
  appears as `risk_calculate_dti`, `risk_calculate_ltv`, `risk_evaluate_credit_risk`,
  `risk_assess_income_stability`, `risk_assess_asset_sufficiency`,
  `risk_generate_risk_recommendation`;
- the HTTPRoute needs the label `mcp-server: "true"` and a hostname under the
  listener suffix (`*.mcp.local`, e.g. `risk-server.mcp.local`).

## Playground wiring, easy to miss

The playground shows MCP servers from two places:

- **Registered** - registry entries that have an access endpoint (see 3).
- **Manual Connection** - the ConfigMap `gen-ai-aa-mcp-servers` in
  `redhat-ods-applications`, one JSON blob per key with `url`, `transport`,
  `description`. If those URLs point at a namespace the servers no longer live
  in, both entries read "0 active".

## Two services, only one of them safe

There are two Services in `mcp-gateway` and they are NOT interchangeable:

| Service | Backs | Use it? |
|---------|-------|---------|
| `mcp-gateway-openshift-default` (LoadBalancer) | the **Envoy proxy** pods, where the AuthPolicy runs | yes |
| `mcp-gateway` (ClusterIP) | the **broker** pod itself | no |

In-cluster callers should use the proxy:

```
http://mcp-gateway-openshift-default.mcp-gateway.svc.cluster.local:8080
```

Plain `http`, because the Route terminates TLS at the edge and Envoy only ever
listens HTTP on 8080. No `Host` header override is needed. Verified with a real
`user1` token: `initialize` 200, `tools/list` 200 (8 tools), `tools/call
risk_calculate_dti` 200, and the same session with the token removed 401 - so
auth is checked on every request, not just at session setup. The broker's own
`privateHost` points here too.

The `mcp-gateway` Service selects the broker directly, which sits **behind** the
enforcement point. With no token at all it answers `initialize` 200 and
`tools/list` 200, handing over all 8 tools. For a demo whose entire point is
governance that is worse than a bug: the UI's own flow panel claims
"3. AuthPolicy validates JWT token", and everything would appear to work on
camera while proving nothing.

That Service is reachable unauthenticated from any pod in the cluster. If that
matters beyond a sandbox it wants a NetworkPolicy limiting `mcp-gateway:8080` to
the gateway pods - not written here because it was never tested, and the broker
also serves gRPC on 50051 to its controller.

## No tool-level RBAC

Tools are not role-gated anywhere in this setup. Four independent checks:

- `mcp-auth-policy` has `authentication` only, no `authorization` section. (The
  MaaS policies `maas-gateway-auth` and `openshift-ai-inference-authn` do have
  one - that is where the per-division 200/403 story lives.)
- `MCPVirtualServer.spec` is `description`, `prompts`, `tools`. No roles.
- `MCPServerRegistration.userSpecificList` is `Disabled`, so the broker caches
  one tool list fetched with its own service account and serves it to everyone.
- empirically, `user1` (realm role `user`), `admin` (realm role `admin`) and an
  OpenShift token all return the identical 8 tools.

So the virtual servers are **curation, not permission**. See
`mcp-gateway/02-broker/README.md` for what adding real per-tool authorization
would involve.

## State of play

| Piece | Verified live on 7wzjt (2026-11-16) |
|-------|--------------------------------------|
| risk + weather deployments | yes, both `Ready=True`, protocol 2025-11-25 |
| catalog source | yes, 2 cards, correct badges and logos |
| registry entries + versions + tools | yes, both `active` |
| access endpoints | yes, via the UI |
| gateway | yes - broker wiring captured in `mcp-gateway/02-broker/`, every object `oc diff`-clean against the live cluster (2026-11-18) |
| gateway auth | yes - Keycloak JWT and `oc whoami -t` both reach `/mcp`; no token gives 401 |
| real tool execution through the gateway | yes - `tools/call risk_calculate_dti` returned 26.7 / "Low" |
| test UI + MLflow tracing | yes - deployed in `lenora-dev`, spans land in the `mcp-gateway` experiment |
| `build-and-deploy.sh` (test UI) | yes - run three times on 7wzjt |
| `../autorag/fix-autorag-test-data.sh` | yes - run against `wksp-user1`, verified by reading the object back out of S3 |
| `deploy-mcp-gateway.sh` end to end | **not yet** - the operator half predates the broker work and has not been re-run from scratch since `02-broker/` was filled in |
| `apply-mcp-catalog.sh`, `registry/register-mcp-servers.sh`, `weather-streamable-http/apply-weather-mcp.sh`, `../../setup-mcp.sh` | **not yet** - written after the objects already existed, so they are syntax-checked but unrun |
