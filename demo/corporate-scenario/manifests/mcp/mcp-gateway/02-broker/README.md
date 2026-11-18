# MCP Gateway broker wiring

Captured from the working demo cluster (ocp.7wzjt.sandbox2233, RHOAI 3.6.0-ea.2)
on 2026-11-18. Every file here was checked with `oc diff` against the live object
and showed no drift.

`deploy-mcp-gateway.sh` applies them in filename order and substitutes
`CHANGE_ME_DOMAIN` with the cluster's ingress domain.

| File | Object |
|------|--------|
| `10-mcpgatewayextension.yaml` | `MCPGatewayExtension` - attaches the broker to the Gateway |
| `20-referencegrant.yaml` | `ReferenceGrant` - lets the extension reference the Gateway |
| `30-gateway-listeners.yaml` | `Gateway` - the `mcp` and `*.mcp.local` listeners |
| `40-httproute-risk.yaml` | `HTTPRoute` for the federated risk server |
| `50-mcpserverregistration.yaml` | `MCPServerRegistration` - federates tools under `risk_` |
| `60-mcpvirtualservers.yaml` | two `MCPVirtualServer` tool subsets |
| `70-authpolicy.yaml` | `AuthPolicy` - dual IdP (Keycloak JWT + OpenShift) |
| `80-envoyfilter-authn-ssl.yaml` | `EnvoyFilter` - TLS to Authorino |
| `90-route.yaml` | `Route` - external access, edge TLS |

## Prerequisite this directory does NOT create

The risk server itself - `Deployment` and `Service` `mcp-risk-server` in
`mcp-servers` - is owned by the workshop GitOps application
`openshift-gitops/admin-mcp`, which runs with `selfHeal: true`. Anything this
repo applied over it would be reverted, so it is left alone deliberately.

Check it is there before applying:

```bash
oc get deploy,svc mcp-risk-server -n mcp-servers
```

If the cluster has no workshop GitOps, you need an equivalent streamable-http
MCP server on `mcp-servers/mcp-risk-server:8081` serving `/mcp`, plus the
`command: ["python","-m","src.mcp_server"]` override - the
`quay.io/rh-ai-quickstart/mortgage-ai-api` image has no ENTRYPOINT and the pod
exits immediately without it.

## Where this departs from the upstream guide

The guide (<https://rh-aiservices-bu.github.io/mcp-gateway-guide/>) assumes an
Istio gateway. This demo runs `gatewayClassName: openshift-default`, and that
single difference broke things in three separate places, each found the hard way:

| Thing | Guide | Here |
|-------|-------|------|
| Route `spec.to.name` | `mcp-gateway-istio` | `mcp-gateway-openshift-default` |
| Authorino namespace in the SSL filter | `istio-system` | `kuadrant-system` |
| Broker `privateHost` | istio gateway service | `mcp-gateway-openshift-default.mcp-gateway.svc.cluster.local:8080` |

And one fix the guide does not mention at all: **`80-envoyfilter-authn-ssl.yaml`**.
Without it every `/mcp` request returns a bare `500 Internal Server Error.`, the
gateway logs `gRPC status code is not OK`, and the AuthPolicy still reports
`Accepted=True` / `Enforced=True` - so nothing in Kuadrant's status points at
the cause. The generated auth cluster has no transport socket on this build,
while Authorino serves gRPC over TLS on 50051.

## Two things worth knowing before a demo

**The scope trap.** `10-mcpgatewayextension.yaml` publishes
`scopesSupported` at `/.well-known/oauth-protected-resource/mcp`, and the
AuthPolicy's `WWW-Authenticate` header points clients there. A default RHBK realm
has **no `groups` client scope and no group-membership mapper**, so advertising
`groups` makes every discovery-driven client fail with
`400 invalid_scope`. It is set to `["openid","roles"]` here for that reason. The
long comment in that file has the detail.

**There is no tool-level RBAC.** The AuthPolicy authenticates and defines no
`authorization` rules, and `MCPVirtualServer` has no role fields - its whole spec
is `description`, `prompts`, `tools`. Verified live: `user1` (realm role `user`),
`admin` (realm role `admin`) and an OpenShift token all get the identical 8
tools. The virtual servers are curation, not permission. Do not present them as
access control.

## Verify after applying

```bash
# unauthenticated -> 401 (not 500, not 200)
curl -sk -o /dev/null -w '%{http_code}\n' -X POST https://mcp.$DOMAIN/mcp \
  -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"p","version":"1"}}}'

# discovery must be reachable WITHOUT a token, and must not advertise groups
curl -sk https://mcp.$DOMAIN/.well-known/oauth-protected-resource/mcp | jq .scopes_supported

oc get mcpserverregistration -A
```

A 500 instead of a 401 means the SSL filter is missing or pointed at the wrong
Authorino namespace. `tools/list` returning 404 is normal if you skipped
`initialize` - MCP is session-based and the `Mcp-Session-Id` header from
`initialize` is required on every later call.
