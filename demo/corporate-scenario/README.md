# Fed Aura Capital: division-level model governance

> **Full step-by-step guide**: see the [Fed Aura Capital Scenario guide](corporate-scenario.md) in this repo.

A realistic scenario showing how a CIO might roll out MaaS across an
organization: 80,000 people, seven divisions, one gateway. Every division gets
differentiated access to a mix of on-prem and cloud models, each with hourly
token caps that encode the cost model.

This goes beyond the "free tier / premium tier" pattern and into how you would
actually structure model governance for a company: who can see what, who pays
for what, and how the platform enforces it all through policy.

Requires MaaS deployed with the `simulator` model - from the repository root,
`./scripts/setup-maas.sh --model simulator`. ~200m CPU and 512Mi memory per
model - the whole scenario runs on one CPU node.

## The scenario

The CIO assigns seven divisions access to six fake models. The philosophy, and
the line to say out loud: *caps are a property of cost, not of capability.*
On-prem models run on GPUs the bank already bought - CAPEX - so their caps
are generous. Cloud models are rented per token - so their caps are tight. IT
gets roughly five times the standard caps because it runs the platform and the
pilots.

| Division | gpt-oss 120B | Kimi K3 | Nemotron 30B | Claude Opus 5.1 | Gemini 3 Pro | Terra |
|----------|--------------|---------|------------------------|-----------------|--------------|-------|
| **Sales** | 2M/h · 1B/mo | - | 1M/h · 500M/mo | 250K/h · 10M/mo | - | 100K/h · 20M/mo |
| **Local Branches** | - | - | - | - | - | 100K/h · 20M/mo |
| **Credit / Loans** | 2M/h · 1B/mo | - | 1M/h · 500M/mo | - | - | - |
| **Developers** | - | 1M/h · 500M/mo | - | 250K/h · 10M/mo | - | - |
| **IT** | 10M/h · 1B/mo | 5M/h · 1B/mo | 5M/h · 1B/mo | 1.25M/h · 50M/mo | 250K/h · 10M/mo | 500K/h · 100M/mo |
| **Risk** | - | - | - | - | - | - |
| **Marketing** | - | - | - | 250K/h · 10M/mo | 50K/h · 2M/mo | - |

Risk has no subscription: every model is hidden from its catalog and 403s at the API.

Every division but Risk gets ONE `MaaSSubscription` covering all of its allowed
models - Risk has none, so every model is hidden from its catalog.
Users mint their own API keys; every key a user holds carries the division tier.

## Models

Three on-prem "models" are backed by the CPU-only `llm-d-inference-sim`; the
three cloud display names are `ExternalModel`s backed by real GLM 5.3 on
rhai-tmm.dev - no pods, no GPUs. The display name comes from the
`MaaSModelRef` annotation. On-prem models get a namespace URL path; the
external cloud models serve the plain model name at the root
`/v1/chat/completions`:

- On-prem: `https://maas.<domain>/self-hosted-models/kimi-k3/v1/chat/completions`
- Cloud:   `https://maas.<domain>/v1/chat/completions` with `"model":"claude-opus-5-1"`

| Display name | Role | Namespace | Resource | Served name / upstream |
|--------------|------|-----------|----------|------------------------|
| gpt-oss 120B | General purpose | `self-hosted-models` (on-prem) | `gpt-oss-120b` | `gpt-oss/120b` |
| Kimi K3 | Code | `self-hosted-models` (on-prem) | `kimi-k3` | `kimi/k3` |
| Nemotron 30B | General purpose, lighter/faster | `self-hosted-models` (on-prem) | `nemotron-lightning` | `nemotron/3.5-lightning` |
| Claude Opus 5.1 | General purpose | `external-models` (external) | `ExternalModel claude-opus-5-1` | GLM 5.3 on rhai-tmm.dev |
| Gemini 3 Pro | General purpose, multimodal | `external-models` (external) | `ExternalModel gemini-3-pro` | GLM 5.3 on rhai-tmm.dev |
| Terra | Large-context general | `external-models` (external) | `ExternalModel terra-large-context` | GLM 5.3 on rhai-tmm.dev |

The on-prem display names are real open-weight models published at
[huggingface.co/RedHatAI](https://huggingface.co/RedHatAI) - `gpt-oss-120b`,
`Kimi-K3`, `NVIDIA-Nemotron-3.5-Lightning-30B-A3B` - so a real deployment swaps
the simulator containers for real serving stacks on Red Hat AI Enterprise and leaves every policy,
subscription, and user untouched.

## Users

14 htpasswd users across seven groups (two per division - the second user is
what makes the workshop's key-multiplication exercise possible). Identity
provider: `fedaura-demo`, additive - existing providers are untouched.

Character names used fictitiously; no affiliation.

| Group | Users | Data class |
|-------|-------|------------|
| fedaura-sales | dwight-from-sales, jim-from-sales | Public-facing |
| fedaura-branch | andy-from-branch, pete-from-branch | Public-facing |
| fedaura-credit | lane-from-credit, oscar-from-credit | Sensitive |
| fedaura-developers | richard-from-developers, dinesh-from-developers | Technical |
| fedaura-it | gilfoyle-from-it, jared-from-it | Technical |
| fedaura-risk | toby-from-risk, angela-from-risk | Sensitive |
| fedaura-marketing | don-from-marketing, peggy-from-marketing | Public-facing |

## Run it

```bash
cd demo/corporate-scenario

# 1. Build the environment: 14 users, 7 groups, htpasswd IdP, the
#    self-hosted-models + external-models namespaces, three on-prem
#    LLMInferenceServices, the three external cloud models (the provider Secret
#    is sourced from ignore/fedaura-cloud.env),
#    MaaS CRDs (model refs, auth policies, subscriptions) - plus the tech
#    preview dashboard features (Gen AI Studio playground, AI assets, agents
#    catalog, guardrails, MCP) and the playground backend ConfigMap.
#    DEMO_PASSWORD='...' skips the interactive prompt. Also hides the base
#    guide's simulator model by deleting the shipped simulator-access policy
#    (cleanup restores it).

# 2. Walk the video beats from the CLI (scenes 3-5)
./run-demo.sh

# 3. Prepare scene 6: burn IT's Claude Opus 5.1 hourly quota until a real 429
./warmup-cloud-quota.sh

# 4. Prove the whole 7x6 matrix holds
./verify-fa-cap.sh

# 5. (optional, from the repo root) observability: Loki + tracing + the usage
#    dashboards (tokens, and dollars where the platform reports pricing)
cd ../.. && ./scripts/setup-maas.sh --from-phase 7 --with-observability && cd demo/corporate-scenario

# 6. Fill the scoreboard and add the Fed Aura dashboards: relabel the upstream
#    model name off the usage dashboards (cloud calls log as glm-53-flash),
#    backfill synthetic consumption into the usage LokiStack, then apply the
#    three Fed Aura usage dashboards (division + user + cost - the
#    fedaura-usage-{division,user,cost}.yaml CRs). They render in the RHOAI console under
#    Observe & monitor > Dashboard. HOURS/DENSITY/USERS knobs on the backfill.
./relabel-usage-dashboard.sh
./fake-consumption.sh
./apply-usage-dashboards.sh

# 7. Tear everything down
./cleanup-demo.sh
```

NOTE: the oauth pods restart after the identity provider is added. Wait about a
minute before logging in as the demo users.
If dashboard pages throw "Error loading API keys / unexpected end of JSON
input" and every `/maas-api/*` call 503s with an empty body, the gateway's WASM
shim failed to load — `./gateway-wasm-watchdog.sh` diagnoses and heals it
(restarts the gateway during a kuadrant-operator up-window). `--watch`
self-heals on a shoot day; `--check` is diagnose-only.

The dashboard features `setup-demo.sh` enables are tech preview / dev preview
surfaces: Gen AI Studio (the playground), AI assets with custom endpoints, the
agents catalog and agent ops, guardrails configuration, MCP catalog and
registry, external models and vector stores, tool calling, observability
dashboard, llm-d templates, vLLM deployment on MaaS, prompt management and the
connection test. The dashboard restarts once if any flag changed - the oauth
and dashboard pods need about a minute before the Playground works. The flags
and the playground ConfigMap are RHOAI configuration: `cleanup-demo.sh` leaves
them in place.

Representative output from `run-demo.sh`:

```
=== dwight-from-sales (fedaura-sales) ===
  Visible models:
    claude-opus-5-1
    publishers/self-hosted-models/models/gpt-oss/120b
    publishers/self-hosted-models/models/nemotron/3.5-lightning
    terra-large-context
  Resolved subscription: fedaura-sales
  One inference per allowed model:
    claude-opus-5-1        200 OK  (21 tokens)
    gpt-oss-120b           200 OK  (4 tokens)
    nemotron-lightning     200 OK  (3 tokens)
    terra-large-context    200 OK  (21 tokens)

=== andy-from-branch (fedaura-branch) ===
  Visible models:
    terra-large-context
  Resolved subscription: fedaura-branch
  One inference per allowed model:
    terra-large-context    200 OK  (21 tokens)

=== lane-from-credit (fedaura-credit) ===
  Visible models:
    publishers/self-hosted-models/models/gpt-oss/120b
    publishers/self-hosted-models/models/nemotron/3.5-lightning
  Resolved subscription: fedaura-credit
  One inference per allowed model:
    gpt-oss-120b           200 OK  (2 tokens)
    nemotron-lightning     200 OK  (3 tokens)

=== richard-from-developers (fedaura-developers) ===
  Visible models:
    claude-opus-5-1
    publishers/self-hosted-models/models/kimi/k3
  Resolved subscription: fedaura-developers
  One inference per allowed model:
    kimi-k3                200 OK  (7 tokens)
    claude-opus-5-1        200 OK  (21 tokens)

=== gilfoyle-from-it (fedaura-it) ===
  Visible models:
    claude-opus-5-1
    gemini-3-pro
    publishers/self-hosted-models/models/gpt-oss/120b
    publishers/self-hosted-models/models/kimi/k3
    publishers/self-hosted-models/models/nemotron/3.5-lightning
    terra-large-context
  Resolved subscription: fedaura-it
  One inference per allowed model:
    gpt-oss-120b           200 OK  (3 tokens)
    kimi-k3                200 OK  (9 tokens)
    nemotron-lightning     200 OK  (9 tokens)
    claude-opus-5-1        200 OK  (21 tokens)
    gemini-3-pro           200 OK  (21 tokens)
    terra-large-context    200 OK  (21 tokens)

=== toby-from-risk (fedaura-risk) ===
  Visible models:
    (none - Risk has no subscription, every model is hidden)
  Resolved subscription: simulator-premium
  One inference per allowed model:
    (no models to call)

=== don-from-marketing (fedaura-marketing) ===
  Visible models:
    claude-opus-5-1
    gemini-3-pro
  Resolved subscription: fedaura-marketing
  One inference per allowed model:
    claude-opus-5-1        200 OK  (21 tokens)
    gemini-3-pro           200 OK  (21 tokens)

=== Scene 4 - the admin view: caps are a property of cost ===
  One subscription per division, per-model limits (hourly + monthly):
  fedaura-developers:
    kimi-k3 (self-hosted-models): 1000000 tokens / 1h + 500000000 tokens / 720h
    claude-opus-5-1 (external-models): 250000 tokens / 1h + 10000000 tokens / 720h
  fedaura-marketing:
    claude-opus-5-1 (external-models): 250000 tokens / 1h + 10000000 tokens / 720h
    gemini-3-pro (external-models): 50000 tokens / 1h + 2000000 tokens / 720h
  ...

=== Scene 5 - the developer's day: copy URL + key ===
  Provider name:        Red Hat AI
  Base URL:             https://maas.<domain>/v1
  API key (richard-from-developers): sk-oai-...
  Kimi K3 endpoint:     https://maas.<domain>/self-hosted-models/kimi-k3/v1/chat/completions
  Live token meter (input and output counted):
    prompt=7 completion=1 total=8 tokens

=== Scene 5 - Dinesh's workbench ===
  Dinesh's Lenora workbench is running:
  https://rh-ai.<domain>/notebook/lenora-dev/lenora-workbench
  (login as dinesh-from-developers; Zoo Code and the OpenCode CLI are pre-installed)
```

**Two model-ID details the IDE scene depends on:**

- On-prem model IDs are tenancy-prefixed
  (`publishers/<namespace>/models/<served-name>`); the three cloud models list
  as plain `ExternalModel` names. Requests to the root `/v1/chat/completions`
  use the exact model ID - the prefixed form for on-prem, the plain name for
  the external models.
- The base guide's simulator model (`facebook/opt-125m`) stays deployed - it is
  the `setup-maas.sh` health proxy - but `setup-demo.sh` deletes the shipped
  `simulator-access` policy, so it never appears in a division's model list.
  Division keys calling it directly get a clean 403 - no auth policy grants it -
  so the matrix at the API level stays exact. Re-running `setup-maas.sh` or the
  base guide's `verify.sh` re-creates the policy; re-run `./setup-demo.sh` to
  hide it again. `cleanup-demo.sh` restores the policy.

## OpenShell agent sandboxing (optional add-on)

Two sandboxed OpenCode agents in `lenora-dev`. Same image, same gateway, same
model. The only difference is what they are allowed to reach on the network.
Full detail in [manifests/openshell/README.md](manifests/openshell/README.md).

| sandbox | GitLab | GitHub |
|---|---|---|
| `opencode-open` | full | read-only: `GET` 200, `POST /gists` 403 at `layer: l7` |
| `opencode-secured` | full | blocked: `connect()` refused, no socket |

```bash
DEMO_PASSWORD='...' ./setup-openshell.sh   # ~3 min, idempotent
DEMO_PASSWORD='...' ./setup-openshell-console.sh   # optional web dashboard, ~2 min
./verify-openshell.sh                       # 44 checks
```

Everything on camera happens in the Lenora workbench terminal: the `openshell`
CLI is installed on the workbench PVC and the gateway is registered already, so
the demo opens with nothing left to set up.

```bash
openshell sandbox list                                      # both already Ready
openshell sandbox exec --name opencode-open --tty -- bash -l
opencode                                                    # model + key already in the env
```

The two GitHub refusals are different failures at different layers, and that is
the point: `opencode-secured` omits the host from its policy, so deny-by-default
stops the socket from ever opening; `opencode-open` allows the host but not the
method, so the supervisor answers at layer 7 with a JSON body naming
`github_readonly` and the `rule_missing` that would have been required. A
host-level allowlist could express neither. Use `exec --tty` rather than
`sandbox connect`; the add-on README explains why a wedged `connect` cannot be
cleared without deleting the sandbox.

## MCP servers, catalog, registry and gateway (optional add-on)

Two MCP servers in `lenora-dev` - the mortgage risk server (6 tools) and a
weather server (1 tool) - listed in a custom catalog source, registered in the
MCP registry, and optionally fronted by the MCP Gateway. Full detail, including
why the weather server needs a streamable-http shim, in
[manifests/mcp/README.md](manifests/mcp/README.md).

| stage | what it gives you |
|---|---|
| deployment | `MCPServer` CRs, both reporting Ready |
| catalog | both servers in AI hub > MCP servers > Catalog, with the runtime args the Deploy dialog prefills |
| registry | registry entries + versions; an access endpoint is what makes a server show up in the playground |
| gateway | one broker in front of the servers (Tech Preview, its own operator, works on RHCL 1.4) |

```bash
./setup-mcp.sh                    # deployment + catalog + registry
./setup-mcp.sh --with-gateway     # also install the MCP Gateway operator
./setup-mcp.sh --only registry    # one stage at a time
```

The RHOAI MCPServer controller only reports Ready after a streamable-http
`initialize` handshake succeeds, so a server that speaks legacy SSE stays red no
matter what `path` you give it - that is the one thing worth knowing before the
shoot.

## Talk track

1. **Start with the CIO's problem.** 80,000 people, seven divisions. Last
   quarter, every one of them had an AI subscription the bank paid for and
   could not see. *Who sees what - and what they can spend - lives in one
   place I control. Not buried in application code nobody can audit.*

2. **Show the manifests.** Open `auth-policies.yaml` and `subscriptions.yaml`.
   `MaaSAuthPolicy` controls visibility (who can see which models);
   `MaaSSubscription` controls consumption (how much each division can spend,
   per model, per hour). The combination is the full governance picture.

3. **Show the model list per user** (scene 3). The developer sees Kimi K3 and
   Claude Opus 5.1. The marketer sees Claude and Gemini (cloud only). The
   credit officer gets two on-prem models. The platform hides
   what you cannot access - no "request access" button, no greyed-out rows.
   The model list is the policy.

   <!-- screenshots go here once captured -->

4. **Show the admin view** (scene 4). One subscription per division,
   human-readable names, per-model hourly limits. Caps are a property of cost:
   on-prem is CAPEX (hardware already paid for, generous), cloud is rented per token (tight).

5. **Run the developer's day** (scene 5). Copy the base URL and key, add the
   "Red Hat AI" OpenAI-compatible provider, the dropdown populates with only the
   division's allowed models, the token meter climbs in real time. The whole
   integration is copy-and-paste - the developer never sees a cluster.

6. **Prove the guardrail** (scene 6). `./warmup-cloud-quota.sh` burns IT's
   Claude Opus 5.1 hourly quota until the gateway rate-limits - the 429 on
   camera is real, earned exhaustion of a real cap. The dropdown switches to the
   on-prem gpt-oss 120B and generation continues, uninterrupted: the cloud cap
   does not touch on-prem.

7. **Key multiplication does not help.** `verify-fa-cap.sh` proves minting a
   second API key does not reset the quota: the cap is per user - all of a
   user's keys share one bucket - not per credential. (A second user in the
   same division gets their own budget; the cap is not pooled per division.)

8. **Change a limit live.** Governance is policy, not deployment:

   ```bash
   oc patch maassubscription fedaura-developers -n models-as-a-service --type=json \
     -p '[{"op":"replace","path":"/spec/modelRefs/1/tokenRateLimits/0/limit","value":10000000}]'
   ```

   Re-run `./run-demo.sh` - the new cap is in effect immediately. No code ships.
   Nothing redeploys.

## How it works

### MaaSAuthPolicy - who can see what

Each `MaaSAuthPolicy` grants access to one or more models for specific groups.
If a user is not covered by any auth policy for a model, the model does not
appear in their model list and API calls return 403. There is one policy per
division but Risk (Risk's was deleted - its models stay hidden), granting
exactly the models in the matrix above.

The base guide's shipped `simulator-access` policy grants `system:authenticated`
access to `facebook-opt-125m-simulated`. `setup-demo.sh` deletes it so the base
simulator never shows in a Fed Aura model list; the Fed Aura policies add
group-specific access to the six models (the on-prem trio is simulated, the
cloud trio are real GLM-backed external models), and `cleanup-demo.sh` restores
the shipped policy.

### MaaSSubscription - how much they can spend

Every division but Risk gets ONE `MaaSSubscription` covering all of its models,
with per-model token rate limits with hourly (`window: 1h`) and monthly (`window: 720h`)
windows. Risk has no subscription, so nothing resolves for a Risk user. When a
user mints an API key, the platform resolves the highest-priority subscription
they match and attaches it - so every key they hold gives access to all models
in the subscription.

### Priority resolution

- Subscriptions are **selected**, not accumulated. A user gets ONE subscription
  - the highest priority match.
- All Fed Aura subscriptions use priority 30 to outrank the shipped
  `simulator-free` (10) and `simulator-premium` (20), both targeting
  `system:authenticated`. Without this, the shipped tier would win and the
  division caps would not apply.
- A single subscription covers multiple models with different limits per model.

### Quota scope - per user, not per credential

The hourly cap applies per user: all of a user's API keys share one bucket.
Minting a second key does not reset the quota. A different user in the same
division gets their own budget against the same subscription cap - quotas are
not pooled per division. (`verify-fa-cap.sh` proves both behaviors.)

## What the verify script checks

| Test | What it proves |
|------|----------------|
| Access control (42 tests) | Full 7x6 matrix: 17 allow, 25 deny (Risk: 0 allow - no subscription) |
| Rate limiting (1 test) | Marketing's Gemini 3 Pro hits 429 at its 50K/h cap - real exhaustion, not a mock |
| Key multiplication (2 tests) | A second key shares the user's exhausted quota; a second user in the same division gets their own budget |
| Config drift (18 tests) | All 17 subscription caps match the matrix; every modelRef has hourly + monthly windows |

`SKIP_RATE_LIMIT=1` skips the ~1-2 minute quota burn (the rate-limit and
key-multiplication tests then report SKIP).

## Fake consumption data

The scene 6 scoreboard (the Perses usage dashboards on the `usage` route)
reads the `usage` LokiStack - Perses has no database of its own; consumption
IS log records. `fake-consumption.sh` pushes records shaped exactly like real
gateway usage logs (same stream labels: service_name, log_name, log_type,
model, subscription, user_id, tokens_prompt/tokens_completion/tokens_total,
response_code/response_type) straight through the usage route's Loki push API
(`/api/logs/v1/application/loki/api/v1/push`) - no real quota burned, no pods
to warm. Every token count is a stream label, so each record is its own Loki
stream; records are batched 200 per push call.

Knobs: `HOURS` (backfill window, default 1 - Loki rejects records older than
~7 days, so keep it under 160), `DENSITY` (max records per user-model-hour,
default 3), `USERS` (default: 8 demo users - Risk pair + spares excluded). The script ends with the
same `sum_over_time` query the dashboard runs, printing the scoreboard Perses
will render.

Pushed data is immutable: the Loki delete API is not routed through the usage
gateway, so records age out with retention. To start clean, drop the LokiStack
(`oc delete lokistack usage -n redhat-ods-monitoring` - setup re-creates it)
or just re-run with different knobs to add more.

The dashboards never show the upstream name: cloud spend renders as
`claude-opus-5-1`. `relabel-usage-dashboard.sh` patches the three
operator-created Perses dashboards - the two Loki-fed ones get a LogQL
`label_format` remap in every model-grouping query (covers records already
in the LokiStack, so it fixes history without dropping anything), and the
Prometheus-fed `dashboard-3-maas-usage-admin` gets a PromQL `label_replace`
merging `glm-53-flash` into `claude/opus-5.1` (the name the routed metrics
use). Raw records and counters are untouched - they must stay shaped exactly
like real gateway logs. The script is idempotent; re-run it after any fresh
observability setup, because the operator recreates the dashboards without
the relabel.

Two caveats:

- `dashboard-3-maas-usage-admin` is fed by the gateway's Limitador/Prometheus
  metrics, not Loki - fake records do not move it. The Loki-fed
  `dashboard-5-maas-usage-logs` (tokens per division/user/model) is the
  scoreboard this script fills.
- The dashboard's `rate_limit` panel only shows real 429s -
  `warmup-cloud-quota.sh` produces those.

## Files

```
demo/corporate-scenario/
  README.md              # this file
  CHEATSHEET.md          # shoot-day cheatsheet (scripts, shots, console URLs)
  corporate-scenario.md  # the story - scenes, talk track, materials spec
  BACKLOG.md             # open items + dated Done records
  setup-demo.sh          # create users, groups, IdP, models, MaaS CRDs, MaaS consumer portal
  run-demo.sh            # video beats CLI - model lists, admin view, IDE config
  fake-consumption.sh   # backfill synthetic consumption into the usage LokiStack
  relabel-usage-dashboard.sh  # keep the upstream model name off the usage dashboards
  apply-usage-dashboards.sh  # apply the three Fed Aura usage dashboards + usage-logs-all secret
  warmup-cloud-quota.sh  # burn a cloud model's hourly quota for a real 429
  verify-fa-cap.sh       # automated verification (63 tests)
  cleanup-demo.sh        # tear down all demo resources
  setup-mcp.sh           # MCP add-on: server deployments, custom catalog, registry, gateway
  setup-openshell.sh     # OpenShell add-on: operator, gateway, 2 sandboxed OpenCode agents
  setup-openshell-console.sh  # OpenShell add-on: the web dashboard (Keycloak realm + console chart)
  verify-openshell.sh    # OpenShell add-on verification (44 tests)
  cleanup-openshell.sh   # unwind the OpenShell add-on (leaves the rest of the demo alone)
  gateway-wasm-watchdog.sh  # diagnose/restart the gateway on the wasm-shim failure signature
  screenshot.sh           # console screenshot runner (drives screenshots.mjs)
  screenshots.mjs         # shot registry + Playwright console captures
  manifests/
    namespace-external-models.yaml  # self-hosted-models + external-models namespaces
    models-onprem.yaml       # gpt-oss-120b, kimi-k3, nemotron-lightning (self-hosted-models)
    models-cloud-external.yaml  # ExternalProvider + 3 ExternalModels (cloud trio -> GLM 5.3)
    maas-models.yaml         # 6 MaaSModelRefs with display names
    auth-policies.yaml       # one MaaSAuthPolicy per division
    subscriptions.yaml       # one MaaSSubscription per division, hourly + monthly caps
    lenora/                  # dev/prod split - workbench project + empty prod sibling
      00-namespace.yaml      # lenora-dev + lenora-prod namespaces
      10-workbench.yaml      # Notebook CR + PVC
      20-rolebinding.yaml    # dev edit / prod view-only RoleBindings
      30-seed.yaml           # starter-seed Job (Zoo Code + OpenCode)
    mcp/                     # MCP add-on - see manifests/mcp/README.md
      README.md              # the four MCP pieces: deployment, catalog, registry, gateway
      fedaura-mcp-servers-catalog.yaml  # custom catalog source: risk server + weather
      apply-mcp-catalog.sh   # register that source in cm/mcp-catalog-sources
      mcpserver-risk.yaml    # risk MCPServer (arguments are mandatory: image has no ENTRYPOINT)
      weather-streamable-http/  # weather over streamable-http so it can reach Ready
        server.js            # zero-dependency shim, same getforecast tool over NWS
        mcpserver-weather.yaml  # MCPServer mounting the shim from a ConfigMap
        apply-weather-mcp.sh    # ConfigMap + CR, waits for the handshake
      registry/
        register-mcp-servers.sh  # MLflow registry: servers, versions, tools, status
        server-json/         # payloads generated from the catalog file
      mcp-gateway/
        deploy-mcp-gateway.sh  # install the TP operator, then apply 02-broker/
        01-operator/         # namespace, OperatorGroup, Subscription (channel preview)
        02-broker/           # drop the guide's broker manifests here
    openshell/               # agent-sandboxing add-on - see manifests/openshell/README.md
      README.md              # the OpenShell beat: two agents, one policy difference
      00-operator.yaml       # Agent Sandbox operator Subscription
      10-gateway-values.yaml # OpenShell gateway Helm values (OpenShift overrides + auth)
      25-workbench-rbac.yaml # named-resource Role: workbench SA reads the policy ConfigMap
      30-workbench-openshell-cli.yaml  # Job: openshell CLI onto the workbench PVC
      40-gateway-netpol.yaml # ingress fence - only lenora-dev pods reach the gateway
      policy-open.yaml.template        # GitLab full + GitHub read-only
      policy-secured.yaml.template     # GitLab full only - GitHub unreachable
      policy-exfil-open.yaml.template  # api.github.com widened, for the exfiltration demo
      config/                # OpenCode provider config + sandbox login environment
  dashboards/            # the three Fed Aura Perses dashboards (division + user + cost)
  materials/             # video assets M1-M5 (email, architecture, org chart, access matrix, cut card)
  screenshots/           # captured after setup on a live cluster
```
