# Fed Aura Capital: The Enterprise AI Gateway Scenario

A bank, a CIO mandate, and six models - three CPU simulators, three real GLM 5.3 upstream. This page is the production guide for the Models as a Service 3.6 product video: how the video is cut, what is said over it, the artwork it needs, and - after the curtain - exactly what was built on the cluster to make every frame possible.

This is the [draft slide deck](https://docs.google.com/presentation/d/18ZJmN1ODdxcgmFw_c5fIAH31gmwD7pEs8A5xGyE-S1s/edit?slide=id.h486fdf07637d8de7_1_10#slide=id.h486fdf07637d8de7_1_10) I have for brainstorming.

The story: Fed Aura Capital, a bank with 80,000 employees, decides to kill shadow AI. No more personal Claude subscriptions, no more ad-hoc Cursor keys, no more Gemini in a browser tab. Every employee, every application, every agent reaches every model through one gate - the Red Hat AI Gateway, powered by Models as a Service. The on-prem models are self-hosted on Red Hat AI Enterprise. What each department sees, and how much it can spend, is decided by policy, not code.

This document is ordered from lowest complexity to highest. First the video, then the words over the video, then the artwork, then the demo environment that makes it all true.

> **TIP:** All file paths and `oc apply` commands in this guide are relative to the `fedauracapital-demo-video` repository root (`demo/corporate-scenario/`). The [rhoai-maas-guide](https://github.com/rh-aiservices-bu/rhoai-maas-guide) submodule is referenced via `../../maas-guide/` links (see [Getting Started](../../maas-guide/content/modules/ROOT/pages/index.adoc)) - initialize it once with `git submodule update --init`.

## The video

**Target: ~4:35, ceiling 5:00. Two presenters in role, in discussion - the CIO's mandate voice and the platform engineer's proof voice. Not voice-of-god narration. Screen recordings of the live environment on a real cluster; no re-enactments of the UI.**

The video runs six scenes. Each scene lists what is on screen, what the cut should feel like, and who carries the dialogue (see the talk track).

### Scene 1 - The bank and the mandate (0:00-0:45)

On screen: the Fed Aura Capital org chart (asset M3) full-screen at open - 80,000 employees, seven divisions. Mid-scene, a 3-second B-roll flash of the shadow AI being killed - a browser chatbot tab, a personal provider in an IDE - stamped with the CIO email (asset M1) as the verdict.

The scale is the hook. Open on the number, not on prose: 80,000 people, seven divisions, every one of them already reaching for AI. The mandate lands in dialogue; the email flash is the evidence, not the opening.

| Division | Employees |
|----------|-----------|
| Sales | 30,000 |
| Local Branches | 20,000 |
| Credit / Loans | 10,000 |
| Developers | 8,000 |
| IT | 5,000 |
| Risk | 4,000 |
| Marketing | 3,000 |

### Scene 2 - One gate for everything (0:45-1:15)

On screen: the architecture diagram (asset M2): 80,000 employees on the left, the Red Hat AI Gateway in the middle, the two model estates on the right - cloud models (general, large-context, multimodal) in external clouds, and on-prem models on the company's own GPUs served by Red Hat AI Enterprise.

The engineer owns this beat: one gateway in front of everything, and nothing bypasses it. The CIO lands the "single pane of glass" line.

### Scene 3 - The model list is the policy (1:15-1:55)

On screen: the MaaS model list. One full login as a developer, then a three-way split-screen card (~8s): the developer's model list (coding models + general purpose), the marketer's (general purpose, cloud), the credit officer's (two on-prem general models).

One login establishes the mechanic; the split screen carries the comparison. No repeated logins - login cycles are dead air.

The platform hides what a user cannot access. No "request access" button, no greyed-out rows. The model list is the policy.

### Scene 4 - The admin view (1:55-2:45)

On screen: admin side of the dashboard. Two cuts:

- The subscription list - six of the seven divisions (Risk has none), human-readable names, visible per-model hourly and monthly limits, and a description of what the tier is for.
- The usage dashboard - consumption per model across the bank. Tokens first; dollars where the platform reports model pricing (see the [branch](#the-dollar-display) below).

The CIO owns this beat: caps encode the cost model, on-prem is CAPEX (hardware already paid for), cloud is rented - and spend is visible in dollars.

### Scene 5 - The developer's day (2:45-3:15)

On screen: split screen, one cut, ~30 seconds. Left: the Red Hat OpenShift AI Dashboard endpoints page - model name, base URL, the freshly generated API key. Right: a VS Code workbench with the Zoo Code extension and the OpenCode CLI.

Copy URL and key, add the "Red Hat AI" OpenAI-compatible provider, the dropdown populates with only the division's allowed models, the token meter climbs in real time - input and output counted. No hello world on camera: the populated dropdown and the live meter are the proof.

This is the payoff: the whole integration is copy-and-paste. The developer never sees a cluster.

### Scene 6 - Guardrails and the scoreboard (3:15-4:35)

On screen: the "55 minutes later..." cut card (asset M5), then the IT admin mid-generation: the request is rate-limited on Claude Opus 5.1. The dropdown switches to the on-prem gpt-oss 120B and generation continues, uninterrupted.

Then the closing beat, and the frame the video ends on: the usage dashboard across all seven divisions - tokens and dollars. The scoreboard: who is using what, what it costs, one gate.

The video ends on the mandate's promise. Closing line: "One gateway. Policy decides. The work keeps moving."

## The dollar display

Scene 4 and the scene 6 scoreboard ending want cost on screen, not just tokens. Resolved (2026-10-05) - the display is the live **Fed Aura · Estimated cost** Perses dashboard (dashboard-fedaura-usage-cost-admin, in the RHOAI console's Observe & monitor > Dashboard), fed by the MaaSSubscription `billingRate.perToken` field: dollars = tokens x the per-token price on each modelRef. Rates live in demo/corporate-scenario/manifests/subscriptions.yaml; ./apply-usage-dashboards.sh reads them from the cluster at apply time and bakes them into the dashboard queries.

   Rescreened 2026-10-07: the dashboard is a 4-stat row (Total estimated cost,
   Est. cost / hour run rate, Total requests, Avg cost / request) over three
   charts - Estimated cost by division, by model and a full-width Est. cost by
   user (top spenders). Layout aligns with the other Fed Aura dashboards; the
   run-rate stat prices the trailing 1h window and regenerates with the live
   rates like the rest.

## Talk track

Two presenters in role, in discussion - not narrators reading lines:

- **CIO (Erwan)** - carries the why: the mandate, the cost model, the policy.
- **Platform engineer (Roberto)** - carries the how: enforcement, integration, proof.

Total dialogue budget: ~5 minutes, ~700 spoken words. Lines below are cues, not a verbatim script; keep the exchanges natural. The role assignment is swappable.

### Scene 1 - The bank and the mandate

**CIO:** 80,000 people. Seven divisions. Last quarter, every one of them had an AI subscription we paid for and could not see.

**Engineer:** So no memo. One email - starting next month, every AI conversation in this bank goes through one gateway.

**CIO:** Who sees what - and what they can spend - lives in one place I control. Not buried in application code nobody can audit.

### Scene 2 - One gate for everything

**Engineer:** The whole architecture. On the left, the bank - all users, apps, and agents. On the right, two estates: models we rent from external clouds, and models we own on our own GPUs.

**CIO:** And in the middle, the only path. One place to see, control, and bill for all AI usage.

**Engineer:** Nothing reaches a model without passing through it.

### Scene 3 - The model list is the policy

**Engineer:** Watch the policy become visible. I log in as a developer: Kimi K3 and Claude Opus 5.1. Nothing else exists from this seat.

**CIO:** Different work, different models. A marketer sees Claude and Gemini. A credit officer gets two on-prem models - gpt-oss and Nemotron - customer data never leaves. The policy is per division, and it lives in the platform, not in a wiki page.

**Engineer:** No greyed-out rows, no request-access button. The model list is the policy - and the same login that opens the dashboard authorizes every API call.

### Scene 4 - The admin view

**CIO:** My view. Six of the seven divisions have one subscription with per-model hourly and monthly caps. The risk department thought AI was too risky, so they don't get any access to AI. The caps encode the cost model, not the technology.

**Engineer:** On-prem is CAPEX - hardware already paid for, we own the GPUs - so those caps are generous. Cloud is rented, so they are tight. IT runs the platform, so it gets roughly five times the standard hourly caps.

**CIO:** And spend shows in dollars, not just tokens.

### Scene 5 - The developer's day

**Engineer:** Integration is copy-and-paste. Base URL, API key, done. The dropdown only lists what the division is allowed - the model list follows them into the IDE.

**CIO:** And the meter is live. The gateway counts every token of every request.

### Scene 6 - Guardrails and the scoreboard

**Engineer:** Fifty-five minutes of real work later: Claude's hourly budget is gone. That 429 is earned, not staged.

**CIO:** So the work moves. On-prem is CAPEX - the fallback has room to run.

**Engineer:** (switches the dropdown to gpt-oss 120B; generation continues)

**CIO:** (on the scoreboard) One gateway. Policy decides. The work keeps moving.

## Materials

Five assets go into the video. Each is a hand-editable SVG under `demo/corporate-scenario/materials/` plus this content spec. Render to PNG at 1920x1080 for the edit.

- M1 - CIO email: `cio-email.svg`
- M2 - Architecture diagram: `architecture.svg`
- M3 - Org chart and headcount: `org-chart.svg`
- M4 - Access matrix (division x model): `access-matrix.svg`
- M5 - "55 minutes later..." cut card: `cut-card.svg`

### M1 - The CIO email

A mock email client window, from the CIO of Fed Aura Capital to all employees. Style: a real mailbox (sender, subject, date), not a poster. Appears in scene 1 as a ~3-second B-roll flash - the verdict, not the opening.

Content (2-line TL;DR up top as a highlighted block; the detail below can run longer):

```
From:    CIO Office <cio@fedauracapital.example>
Subject: One gateway for all AI - effective next month

Team,

TL;DR: We're going with Red Hat AI - one login gets you every approved model through
the Red Hat AI Gateway, and on-prem models are self-hosted on Red Hat AI Enterprise.

Starting next month, every AI tool in Fed Aura Capital runs through the Red Hat
AI Gateway. No more personal subscriptions to external chatbots or coding
assistants - we cannot see them, we cannot control them, and we are paying for them twice.

What you get: the models your division is allowed, one login, an API key that
works for all of them, and a fair share of our capacity. IT will contact each
division with its model list.

How: the models run on Red Hat AI Enterprise, on our own hardware. On-prem models
have room to run and data never leaves the bank; cloud models are budgeted.

If it isn't in the gateway, it isn't company AI.
```

![M1 - the CIO email announcing the gateway](materials/cio-email.svg)

### M2 - Architecture diagram

Three columns, left to right:

- **Left**: Fed Aura Capital - 80,000 employees, seven division icons, one label: "all users, apps, and agents".
- **Middle**: the Red Hat AI Gateway, drawn as the only path between left and right. One arrow in, one arrow to each estate.
- **Right**: two estates. Cloud: Claude Opus 5.1, Gemini 3 Pro, Terra - "external SaaS, pay-per-use". On-prem: gpt-oss 120B, Kimi K3, Nemotron 30B - served by Red Hat AI Enterprise, "company GPUs, data never leaves".

The visual rule: there is exactly one line between the bank and any model, and it goes through the gateway.

![M2 - architecture - one gate for everything](materials/architecture.svg)

### M3 - Org chart and headcount

A hierarchical org chart: the bank, then all seven divisions at the same level, with per-division headcounts and percentages from the scene 1 table (Sales 30,000 / Local Branches 20,000 / Credit 10,000 / Developers 8,000 / IT 5,000 / Risk 4,000 / Marketing 3,000). Total labeled 80,000. This is the opening asset.

Each box carries its data-sensitivity class: **public-facing** (Sales, Marketing, Local Branches), **sensitive** (Credit, Risk), **technical** (Developers, IT).

![M3 - Fed Aura Capital org chart (hierarchy and headcount split)](materials/org-chart.svg)

### M4 - Access matrix

A 7x6 grid: divisions as rows, the six models as columns, a filled cell where access exists, plus the hourly and monthly cap in each filled cell. Source of truth: [the access matrix](#the-access-matrix) below - keep the two in sync.

This is the "policy at a glance" frame; it can also serve as the style reference for the scene 4 cost overlay and the scene 6 scoreboard ending.

![M4 - the access matrix - hourly and monthly caps per division](materials/access-matrix.svg)

### M5 - Cut card

Full-frame, dark, three words with ellipsis: "55 minutes later...". Matches the video's title-card typography. No logo, no other text.

![M5 - the 55 minutes later cut card](materials/cut-card.svg)

## The demo environment

This is what it took to build the thing: a working replica of the Fed Aura Capital setup - three CPU-only simulators on-prem (no GPUs), and the three cloud display names defined as `ExternalModel`s backed by real GLM 5.3 on rhai-tmm.dev. The manifests in this repo apply the exact same governance a customer would configure; a real deployment swaps the simulator containers for real serving stacks on Red Hat AI Enterprise and leaves every policy, subscription, and user untouched.

### Prerequisites

- Models as a Service installed through [Phase 5](../../maas-guide/content/modules/ROOT/pages/05-maas-models.adoc) of this guide
- `oc` logged in as cluster-admin
- `htpasswd`, `curl`, `jq` on PATH
- ~200m CPU and 512Mi memory per model - the whole scenario runs on one CPU node

### The model roster

Three on-prem `LLMInferenceService`s served by `llm-d-inference-sim` (CPU-only), plus three `ExternalModel`s backed by real GLM 5.3 on rhai-tmm.dev. The display name comes from the `MaaSModelRef` annotation; on-prem models get a namespace URL path, the external cloud models serve the plain model name at the root `/v1/chat/completions`.

| Display name | Role | Namespace | Resource | Served name / upstream |
|--------------|------|-----------|----------|------------------------|
| gpt-oss 120B | General purpose | `self-hosted-models` (on-prem) | `gpt-oss-120b` | `gpt-oss/120b` |
| Kimi K3 | Code | `self-hosted-models` (on-prem) | `kimi-k3` | `kimi/k3` |
| Nemotron 30B | General purpose, lighter/faster | `self-hosted-models` (on-prem) | `nemotron-lightning` | `nemotron/3.5-lightning` |
| Claude Opus 5.1 | General purpose | `external-models` (external) | `ExternalModel claude-opus-5-1` | GLM 5.3 on rhai-tmm.dev |
| Gemini 3 Pro | General purpose, multimodal | `external-models` (external) | `ExternalModel gemini-3-pro` | GLM 5.3 on rhai-tmm.dev |
| Terra | Large-context general | `external-models` (external) | `ExternalModel terra-large-context` | GLM 5.3 on rhai-tmm.dev |

On-prem display names are real open-weight models published at [huggingface.co/RedHatAI](https://huggingface.co/RedHatAI) - `gpt-oss-120b`, `Kimi-K3`, `NVIDIA-Nemotron-3.5-Lightning-30B-A3B` - so a real deployment serves exactly these repos.

The `external-models` namespace hosts the `ExternalProvider`, the three `ExternalModel`s, and their Secret; the on-prem trio lives in `self-hosted-models` (moved out of the shared `llm` namespace the base guide creates). The namespaces are what make each side visible in the model IDs and the URL paths.

URL scheme: on-prem models live at `https://maas.<domain>/<namespace>/<name>/v1/chat/completions` - e.g. Kimi K3 at `https://maas.<domain>/self-hosted-models/kimi-k3/v1/chat/completions`. The external cloud models serve the plain model name at the root: `https://maas.<domain>/v1/chat/completions`.

### The organization

Seven OpenShift groups, one per division, each with two htpasswd users (the second user in each division is what makes the workshop's key-multiplication exercise possible). Identity provider: the same additive `htpasswd` setup the guide uses elsewhere - it does not touch existing providers.

Character names used fictitiously; no affiliation.

| Group | Users | Data class |
|-------|-------|------------|
| `fedaura-sales` | `dwight-from-sales`, `jim-from-sales` | Public-facing |
| `fedaura-branch` | `andy-from-branch`, `pete-from-branch` | Public-facing |
| `fedaura-credit` | `lane-from-credit`, `oscar-from-credit` | Sensitive |
| `fedaura-developers` | `richard-from-developers`, `dinesh-from-developers` | Technical |
| `fedaura-it` | `gilfoyle-from-it`, `jared-from-it` | Technical |
| `fedaura-risk` | `toby-from-risk`, `angela-from-risk` | Sensitive |
| `fedaura-marketing` | `don-from-marketing`, `peggy-from-marketing` | Public-facing |

### The access matrix

Auth policies grant, per division, exactly the models in the matrix. Everything else is hidden from the model list - and 403 at the API if addressed directly.

| Division | gpt-oss 120B | Kimi K3 | Nemotron 30B | Claude Opus 5.1 | Gemini 3 Pro | Terra |
|----------|--------------|---------|--------------|-----------------|--------------|-------|
| Sales | 2M/h · 1B/mo | - | 1M/h · 500M/mo | 250K/h · 10M/mo | - | 100K/h · 20M/mo |
| Local Branches | - | - | - | - | - | 100K/h · 20M/mo |
| Credit / Loans | 2M/h · 1B/mo | - | 1M/h · 500M/mo | - | - | - |
| Developers | - | 1M/h · 500M/mo | - | 250K/h · 10M/mo | - | - |
| IT | 10M/h · 1B/mo | 5M/h · 1B/mo | 5M/h · 1B/mo | 1.25M/h · 50M/mo | 250K/h · 10M/mo | 500K/h · 100M/mo |
| Risk | - | - | - | - | - | - |
| Marketing | - | - | - | 250K/h · 10M/mo | 50K/h · 2M/mo | - |

The philosophy, and the line to say out loud: **caps are a property of cost, not of capability.** On-prem models run on GPUs the bank already bought - CAPEX - so their caps are generous. Cloud models are rented per token - so their caps are tight. Monthly the gap is starker: on-prem gets about a hundred times the cloud budget. IT gets roughly five times the standard hourly caps because it runs the platform and the pilots.

Every division but Risk gets ONE `MaaSSubscription` covering all of its models - Risk has none, so nothing is authorized for it - and priority 30 so the division tier outranks any shipped default subscription (see the [appendix](#workshop-extensions-not-in-the-video) for how the shipped tiers interact). Users mint their own API keys.

### The scripts

All under `demo/corporate-scenario/`:

| Script | What it does |
|--------|--------------|
| `setup-demo.sh` | Builds the whole environment: 14 users, 7 groups, the `htpasswd` identity provider, the `self-hosted-models` and `external-models` namespaces, three on-prem LLMInferenceServices, the three external cloud models (sourced from `ignore/fedaura-cloud.env`), and the MaaS CRDs (model refs, auth policies, subscriptions). It also enables the MaaS consumer portal at `/maas-portal`, but only after reading the operator's own HTTPRoute template: builds up to RHOAI 3.6.0-ea.2 set a hostname there and enabling the portal took the whole dashboard down with a 404 (RHOAIENG-101883). `DEMO_PASSWORD='...'` skips the interactive prompt. |
| `run-demo.sh` | Walks the video beats from the CLI: per-division model-list visibility, one inference request per allowed model, and prints the exact base URL + API key the IDE scene needs (scene 5). |
| `warmup-cloud-quota.sh` | Burns down the cloud model's hourly quota until the next rate-limit window boundary. This is what makes scene 6 true: the 429 on camera is a real, earned exhaustion of a real cap. |
| `verify-fa-cap.sh` | The Fed Aura Capital test suite: the full 7x6 access matrix (allow/deny per cell), rate-limit behavior on the one burned cloud model (Marketing's Gemini 3 Pro, 50K/h), key multiplication (limits are per user, not per credential, and not pooled per division), and config-drift checks that subscription caps match the matrix above (hourly and monthly windows). |
| `fake-consumption.sh` | Backfills synthetic consumption into the usage LokiStack so the scene 6 scoreboard renders without burning real quota or warming pods. Needs the observability stack (`setup-maas.sh --from-phase 7 --with-observability`). Pushed records are immutable - to start over, drop the LokiStack or wait out retention. |
| `cleanup-demo.sh` | Tears everything down - CRDs, services, namespace, groups, users, identity provider. Nothing from the base guide is touched. |

Setup, then the video sequence:

```bash
cd demo/corporate-scenario
./setup-demo.sh

# the video, in order:
./run-demo.sh                 # scenes 3-5 (model lists, admin view, IDE config)
./warmup-cloud-quota.sh       # prepare scene 6 before the "55 minutes later" cut
./verify-fa-cap.sh            # prove the whole matrix holds
./fake-consumption.sh         # scene 6 scoreboard data - needs the observability stack (phase 7)
./cleanup-demo.sh             # when done
```

NOTE: The oauth pods restart after the identity provider is added. Wait about a minute before logging in as the demo users.

### What gets created

Verify after setup:

```bash
# Six models registered with MaaS
oc get maasmodelref -A

# Six subscriptions - one per division (Risk has none; this also lists the two shipped simulator tiers)
oc get maassubscription -n models-as-a-service

# Six auth policies - one per division (Risk has none)
oc get maasauthpolicy -n models-as-a-service

# Simulator pods (on-prem; the external models have no pods)
oc get pods -n self-hosted-models -l app.kubernetes.io/part-of=llminferenceservice
```

## Workshop extensions (not in the video)

For live workshops where the audience gets their hands in. None of this appears in the 5-minute cut; it is here so the same environment can carry a longer session.

### How the shipped tiers interact

Every Fed Aura subscription uses priority 30 to outrank the base guide's shipped
`simulator-free` (10) and `simulator-premium` (20) tiers, both targeting
`system:authenticated`. Without that, the shipped tier would win and the
division caps would not apply.

### Prove the denial

The video hides unauthorized models; a workshop can also prove the enforcement. As `dwight-from-sales`, call the on-prem code model endpoint directly:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $SALES_KEY" \
  https://maas.<domain>/self-hosted-models/kimi-k3/v1/chat/completions
```

Hidden from the model list, denied at the API - the same policy, two faces.

### Change a limit live

Governance is policy, not deployment:

```bash
oc patch maassubscription fedaura-developers -n models-as-a-service --type=json \
  -p '[{"op":"replace","path":"/spec/modelRefs/1/tokenRateLimits/0/limit","value":10000000}]'
```

Re-run `./run-demo.sh` - the new cap is in effect immediately, no redeploy. Restore it the same way.

### Key multiplication does not help

As `richard-from-developers`, mint two keys and exhaust the shared quota with key one: key two is rate-limited the instant key one is. The limit is per user, not per credential. (`verify-fa-cap.sh` runs this automatically.)
