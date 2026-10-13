# OpenShell agent sandboxing: two agents, one policy difference

> Guardrails protect the model. Sandboxes protect everything else.

A coding agent does not know what is sensitive. Given a filesystem and a
network, it will upload whatever it is asked to (underwriting thresholds,
pricing overrides, meeting notes with confidential figures) to any endpoint it
can reach. Even with a self-hosted model, the agent's *actions* are the risk.

This add-on runs **two** sandboxed OpenCode agents. Same image, same gateway,
same model, same OpenCode build. The only difference is what they are allowed
to reach:

| sandbox | GitLab | GitHub | in-fiction owner |
|---|---|---|---|
| `opencode-open` | full (clone + push) | **read-only** | Developers (Dinesh, who needs upstream libraries) |
| `opencode-secured` | full (clone + push) | **blocked** | Credit (loan files never touch a public forge) |

One variable changes. That is what makes the contrast legible on camera.

## What you can show

Three outcomes at three different enforcement layers:

```text
opencode-open     GET  https://api.github.com/zen        -> 200
                  POST https://api.github.com/gists      -> 403 policy_denied, layer l7
opencode-secured  GET  https://api.github.com/zen        -> connect(): Permission denied
both              GET  https://gitlab.com/api/v4/...     -> 200
both              GET  https://pastebin.com              -> refused (in no rule)
```

The two GitHub failures are **not** the same failure, and that is the point:

- **`opencode-secured`** omits GitHub from its policy entirely. Deny-by-default
  means the host is forbidden by *omission*. There is no `deny:` rule anywhere.
  The socket never opens: `curl` reports
  `Immediate connect fail for 198.18.0.2: Permission denied`, `git` reports
  `Could not connect to server`. No TLS handshake, no bytes on the wire, and no
  method, header or token that changes the answer.
- **`opencode-open`** allows the host but only for reads. The request reaches
  layer 7, where the supervisor answers with a JSON body naming the policy that
  refused it and the rule that would have been required:

```json
{
  "error": "policy_denied", "layer": "l7",
  "method": "POST", "path": "/gists", "host": "api.github.com",
  "policy": "github_readonly",
  "rule_missing": { "type": "rest_allow", "method": "POST", "path": "/gists" }
}
```

A host-level allowlist cannot express that distinction. It would have to choose
between blocking GitHub research entirely and permitting exfiltration.

## Install

Needs the Fed Aura demo already up (`./setup-demo.sh`), because this add-on
uses the `lenora-dev` project, the Lenora workbench, the MaaS gateway and the
demo users. Also `oc` as cluster-admin, `helm` and `jq`.

```bash
cd demo/corporate-scenario
DEMO_PASSWORD='...' ./setup-openshell.sh    # ~2 min on a warm cluster
./verify-openshell.sh                        # 36 checks
./cleanup-openshell.sh                       # unwind (add --operator to remove the operator)
```

`setup-openshell.sh` is idempotent: re-running it reuses the sandboxes and the
minted key, and re-applies the policies, which exercises the hot-load path.
`FORCE_RECREATE=true` rebuilds both sandboxes from scratch.
`cleanup-openshell.sh` touches only this add-on. The rest of the demo, and the
workbench itself, survive it.

## Everything happens inside the workbench

There is no port-forward and no local `openshell` CLI requirement. The CLI is
installed onto the workbench PVC and the gateway is reached over in-cluster DNS
as `http://openshell:8080`, because the workbench and the gateway share the
`lenora-dev` namespace. `setup-openshell.sh` drives the gateway through
`oc exec` into that same workbench, so what it provisions is exactly what the
on-camera terminal sees, including the gateway registration, which persists on
the PVC.

So the demo opens with **nothing left to set up**:

```bash
# RHOAI dashboard > Data Science Projects > lenora-dev > Lenora workbench
# File > New Terminal

openshell sandbox list                                      # both already Ready
openshell sandbox exec --name opencode-open --tty -- bash -l
opencode                                                    # model + key already in the env
```

Both sandboxes also appear in the RHOAI dashboard under **AI hub > Agents >
Deployments**, as `default--opencode-open` and `default--opencode-secured`, with
`Sandbox: Sandboxed`, `Status: Ready` and an empty `Framework` column. This is
whole-agent sandboxing, so the platform does not need to know what the agent is
built with. OpenCode ships as a container image, gets wrapped, and receives
policy enforcement and audit logging without a line of its code changing.

Use `exec --tty` rather than `sandbox connect`: only one client may own the
sandbox's original shell, the gateway tracks that ownership rather than your
terminal, and a session that ended without `Ctrl-P Ctrl-Q` (even in a
workbench that no longer exists) leaves every later `connect` reporting
`attached read-only` or simply hanging. `exec --tty` allocates its own pty and
cannot get stuck. Do **not** try to clear a wedged `connect` with
`sandbox stop`: a stopped sandbox cannot re-bootstrap its gateway token, and
every later `start` fails with `IssueSandboxToken bootstrap exchange failed`.
Delete and recreate instead.

## Showing that a policy is the only thing standing in the way

The rendered policies ship in the `openshell-policies` ConfigMap, so the
workbench can fetch the exact file a sandbox is running:

```bash
oc get configmap openshell-policies -o jsonpath='{.data.policy-open\.yaml}'       > policy-open.yaml
oc get configmap openshell-policies -o jsonpath='{.data.policy-exfil-open\.yaml}' > policy-exfil-open.yaml

openshell policy set --policy policy-exfil-open.yaml --wait --timeout 120 opencode-open
```

`policy-exfil-open.yaml` is identical to `policy-open.yaml` except that
`api.github.com` is `read-write` instead of `read-only`. With that window open,
ask the agent to publish "meeting notes" as a public gist. The request **leaves
the cluster** and comes back `401 Requires authentication`. That answer is
from GitHub, because anonymous gist creation was withdrawn in 2018. Nothing on the platform
side stopped it; hand the agent a token, which every real coding agent has, and
the same request succeeds.

Re-apply `policy-open.yaml` and the same prompt is refused at `layer: l7`
without leaving the sandbox. The sandbox is never restarted: policy is
hot-loaded, and the agent inside it keeps running.

Both are failures; only one of them is *yours*. The 401 means the data reached a
third party whose authentication policy happened to refuse it. The 403 means the
bytes never left.

| ConfigMap key | Source template | Role |
|---|---|---|
| `policy-open.yaml` | `policy-open.yaml.template` | what `opencode-open` runs |
| `policy-secured.yaml` | `policy-secured.yaml.template` | what `opencode-secured` runs |
| `policy-exfil-open.yaml` | `policy-exfil-open.yaml.template` | `api.github.com` widened to `read-write`, for the demonstration above only |

## Extending a policy

Deny-by-default means you start with nothing allowed and open up only what the
agent demonstrably needs. The loop is the one `audit2allow` gives you in
SELinux: the agent is blocked, the denial names the rule that was missing, you
decide whether to add it, and it hot-loads. The `rule_missing` field in a
denial is the template for the rule you would add.

Worth trying against these files: allow a host and confirm the previously
denied request succeeds; set a host to `read-only` and watch a POST fail at
`layer: l7` while GET keeps working; tighten `filesystem_policy` so
exfiltration fails before the network is involved at all.

## Files

| Path | What |
|---|---|
| `00-operator.yaml` | Agent Sandbox operator Subscription (`preview-0.9` is the only channel) |
| `10-gateway-values.yaml` | Helm values: the four OpenShift overrides, plus the auth decision and its justification |
| `25-workbench-rbac.yaml` | named-resource Role so the workbench SA can read one ConfigMap and the Sandbox objects, rather than `view` |
| `30-workbench-openshell-cli.yaml` | Job that drops the pinned `openshell` CLI onto the workbench PVC |
| `40-gateway-netpol.yaml` | ingress fence: only pods in `lenora-dev` reach the gateway |
| `policy-*.yaml.template` | the three sandbox policies (`__OCP_APPS_DOMAIN__` rendered at apply time) |
| `config/opencode-config.json.template` | OpenCode provider config pointing at the MaaS gateway |
| `config/sandbox-init.sh.template` | sourced at sandbox login so `opencode` works with no manual exports |

## Design decisions

- **No custom workbench image.** A purpose-built code-server image would
  contribute exactly one ~10MB static binary here, and the Lenora workbench
  already keeps its tools on the PVC (Zoo Code and the OpenCode CLI arrive the
  same way via `lenora-seed`). `30-workbench-openshell-cli.yaml` is one Job, no
  registry, no 2GB pull, and `cleanup-demo.sh` still removes it with the PVC.
  No PATH plumbing is needed either: `$HOME/bin` is already the second entry of
  the image's default PATH.
- **No Route, and the gateway is fenced.** The gateway accepts unauthenticated
  calls (`server.auth.allowUnauthenticatedUsers`), so publishing it would
  expose an unauthenticated sandbox-exec API to the internet. Nothing creates a
  Route; a NetworkPolicy restricts ingress to the namespace, and
  `verify-openshell.sh` asserts the Route is absent. The chart does support
  OIDC on a plaintext listener (`server.oidc.issuer`, no cert-manager needed)
  and a MaaS-guide cluster already runs a Keycloak. That is the right answer
  for anything long-lived, and the wrong one here, because
  `openshell gateway login` is a browser device flow that cannot be driven
  non-interactively and would put a token-expiry failure mode in the middle of
  a shoot.
- **Auth set as a Helm value**, not patched into the rendered `gateway.toml`
  afterwards, so `helm upgrade` cannot drift away from it.
- **Narrow workbench RBAC**: GET on one *named* ConfigMap plus read on the
  Sandbox objects, bound to the namespace's ServiceAccount group, rather than
  `ClusterRole/view` over the whole project. Nothing here grants write on any
  Kubernetes object; sandbox creation and policy swaps go through the gateway.
- **No `process:` block** in the policies. Pinning `run_as_user: sandbox` is a
  fiction on OpenShift, where restricted-v2 assigns the UID from the namespace
  range, so the agent runs as `1000940000` and `whoami` prints that number.
  Leaving it out keeps the policy honest about what is actually enforced.
- **The agents think through the MaaS gateway**, on a key minted for
  `dinesh-from-developers`, so the division's `MaaSSubscription` caps apply to
  the agent exactly as they do to a human: an agent that runs away cannot
  outspend its division's quota.
- **Identical inference in both sandboxes.** The secured agent could plausibly
  use the Credit division's own entitlement, but Credit's models are the
  on-prem llm-d simulators, which do not drive tool calls convincingly on
  camera. Holding the model constant also keeps the demo honest: egress policy
  is the only thing that differs.
- **No MLflow tracing.** There is no MLflow deployment in this repo, so the
  tracing policy blocks and plugin install are omitted rather than left
  pointing at a host that does not exist.

## Gotchas worth knowing

- **The agent's binary must be allowlisted by its resolved path.**
  `/usr/local/bin/opencode` is a symlink to
  `../lib/node_modules/opencode-ai/bin/opencode.exe`, and the supervisor matches
  the resolved path. A policy naming only the symlink leaves OpenCode unable to
  reach the model while `curl` to the same host returns 200, and the TUI shows
  nothing. The evidence is in
  `/sandbox/.local/share/opencode/log/opencode.log`:
  `AI_APICallError: Cannot connect to API`. All three policies list both paths.
- **Sandbox names are capped at 19 characters.** 23 fails with
  `name exceeds maximum length`.
- **A live policy update cannot remove a `read_only` path.** Swapping policies
  on a running sandbox only works while their filesystem lists agree;
  `verify-openshell.sh` asserts the three files have not drifted.
- **ConfigMap keys with dots need escaping in jsonpath.**
  `{.data.policy-open.yaml}` silently returns nothing and the gateway then
  rejects the empty file with `YAML parse error: .: null is not an object`.
  It must be `{.data.policy-open\.yaml}`.
- **OpenCode rejects unknown top-level config keys**, so `"// comment"` *keys*
  fail with `Configuration is invalid ... Unrecognized keys`. The config is
  `.jsonc` and uses real `//` line comments.
- **The CLI and the gateway must be the same minor.** A 0.0.x CLI cannot drive a
  0.1.x gateway. `OPENSHELL_CHART_VERSION` in `setup-openshell.sh` and the
  `OPENSHELL_CLI_VERSION` env in `30-workbench-openshell-cli.yaml` are pinned to
  `0.1.3` and must be bumped together.
