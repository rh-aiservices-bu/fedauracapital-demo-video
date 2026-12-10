# MCP Gateway test UI, traced into MLflow

The guide's Streamlit protocol tester, deployed on this cluster and wired so
every MCP call lands in RHOAI's MLflow as a trace.

Upstream: `scripts/mcp-gateway-test-ui/` in
<https://github.com/rh-aiservices-bu/mcp-gateway-guide>
(page: <https://rh-aiservices-bu.github.io/mcp-gateway-guide/modules/main/test-ui.html>)

```bash
./build-and-deploy.sh          # build (linux/amd64), push, deploy
SKIP_BUILD=1 ./build-and-deploy.sh
```

| | |
|---|---|
| UI | `https://mcp-gateway-ui-lenora-dev.apps.<domain>` |
| Image | `quay.io/rcarrata/mcp-gateway-ui:fedaura-mlflow` |
| Namespace | `lenora-dev` |
| Experiment | `mcp-gateway` in MLflow workspace `lenora-dev` |

## What was added on top of upstream

**MLflow tracing.** `mcp_post` is wrapped, so every JSON-RPC request becomes a
span with the real HTTP duration, the request body as span inputs and the parsed
response as outputs. `run_discovery` and `call_tool` add parent spans, giving a
trace shaped like the protocol:

```
mcp.discovery                 CHAIN  210.8ms
  mcp.initialize              TOOL    55.4ms
  mcp.notifications/initialized TOOL  33.1ms
  mcp.tools/list              TOOL    30.5ms
  mcp.tools/call              TOOL    51.4ms
```

Tracing is best-effort: if MLflow is unreachable, unauthorised or absent, the
sidebar reports "Tracing off" with the reason and the tester keeps working.

**A client secret field.** Upstream only sends `client_id`. This cluster's only
Keycloak client, `idp-4-ocp`, is confidential (`publicClient: false`), so a
password grant without the secret returns `401 unauthorized_client`.

**A paste-a-bearer-token box.** The gateway's AuthPolicy also accepts
`kubernetesTokenReview`, which is how the Fed Aura users authenticate - they
live in the `fedaura-demo` HTPasswd IdP and have no Keycloak account. Paste the
output of `oc whoami -t`.

**`imagePullPolicy: Always`.** The tag is mutable; with the default
`IfNotPresent` a node that cached an earlier build silently keeps serving it.
This cost a debugging cycle: the plugin below appeared "missing" in a pod that
was running stale layers.

## Four things that had to be true for tracing to work

**1. The tracking URI needs the `/mlflow` path prefix.**

```
https://mlflow.redhat-ods-applications.svc.cluster.local:8443/mlflow
```

Without it `/health` 404s and the REST endpoints are not routed. (The
`mlflow-on-rhoai` reference reaches the same server through the data-science
gateway as `https://<ds-gateway>/mlflow`, which works too.)

**2. `MLFLOW_WORKSPACE` cannot be used, so a header plugin replaces it.**

RHOAI's MLflow is multi-tenant: every request needs `x-mlflow-workspace` naming
a namespace labelled `opendatahub.io/dashboard=true`, else the server answers
`400 Workspace context is required for this request`. The upstream client has a
workspace feature, but it first probes `/server-info` and `/server-features` to
confirm support; this server does not expose them (404), so setting
`MLFLOW_WORKSPACE` makes the client refuse outright:

```
Active workspace 'lenora-dev' cannot be used. MLflow could not determine
whether the server supports workspaces...
```

`rhoai_ws_plugin/` registers a `mlflow.request_header_provider` entry point that
adds the header from `RHOAI_MLFLOW_WORKSPACE`, and the app deliberately unsets
`MLFLOW_WORKSPACE` so the probe never runs. This keeps a stock
`mlflow>=3.11` client - no forked build needed.

**3. The ServiceAccount needs MLflow RBAC.**

The server authorises with a SelfSubjectAccessReview
(`MLFLOW_K8S_AUTH_AUTHORIZATION_MODE=self_subject_access_review`) against
`mlflow.kubeflow.org` resources. Without a binding every call is
`PERMISSION_DENIED`. `deployment.yaml` binds the same ClusterRole the workbench
ServiceAccounts use:

```yaml
roleRef: { kind: ClusterRole, name: mlflow-operator-mlflow-integration }
```

**4. It must run in a workspace namespace.**

Hence `lenora-dev` and not `mcp-gateway`: the latter has no
`opendatahub.io/dashboard=true` label, so MLflow rejects it as a workspace. The
gateway is reached over its public route, so the namespace only affects tracing.

## Verified on cluster 7wzjt, 2026-11-17

- UI reachable, `/_stcore/health` 200, sidebar shows
  `Tracing on - workspace lenora-dev - experiment mcp-gateway - mlflow 3.18.0`
- Discovery against the **authenticated** gateway: Initialize 200, Notify 202,
  List Tools 200, Call Tool 200 - 4/4, 8 tools, server "Kuadrant MCP Gateway"
- Trace id surfaced in the UI and present in MLflow with 5 spans and real
  durations; experiment visible in the dashboard under
  Develop & train > MLflow > Experiments
