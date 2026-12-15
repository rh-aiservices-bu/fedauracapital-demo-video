# Fed Aura Capital demo — shoot cheatsheet

One-page reference for the video shoot on cluster-6bsfv. URLs verified live
2026-10-08. Users from `setup-demo.sh`; ALL users share one password.

## URLs

Pages to open in a browser (verified 2026-10-08):

| Page | URL | Expected |
|------|-----|----------|
| RHOAI dashboard | https://rh-ai.apps.cluster-6bsfv.dyn.redhatworkshops.io | Canonical host — 302 → OpenShift login. The legacy `rhods-dashboard-redhat-ods-applications.apps...` URL 301-redirects here; both land on the same login. |
| MaaS consumer portal | https://rh-ai.apps.cluster-6bsfv.dyn.redhatworkshops.io/maas-portal | Self-service page: a division signs in and sees the models it is entitled to and mints its own keys. `setup-demo.sh` turns it on, but only after checking the operator's route template - on RHOAI 3.6.0-ea.2 and older the portal route carried a hostname and enabling it made the WHOLE dashboard 404, `/oauth2` included (RHOAIENG-101883, fixed in 3.6.0 GA). |
| Dinesh's workbench | https://rh-ai.apps.cluster-6bsfv.dyn.redhatworkshops.io/notebook/lenora-dev/lenora-workbench | 302 → OpenShift login (the dashboard's own OAuth flow) → code-server after login. |
| Usage route (Loki API, not a UI) | https://usage-redhat-ods-monitoring.apps.cluster-6bsfv.dyn.redhatworkshops.io | The LokiStack gateway: `fake-consumption.sh` writes records here, the root answers the API path list. NOT a dashboard page — the Perses dashboards (operator + the Fed Aura `apply-usage-dashboards.sh` ones) render in the RHOAI console under *Observe & monitor > Dashboard*. Cloud spend reads `claude-opus-5-1` — the upstream `glm-53-flash` name is relabeled off. The Fed Aura dashboard CR names end in `-admin`, so non-admin users (no cluster-monitoring-view) never see the tabs — the console filters by name suffix, not RBAC. |

API endpoints — paste or curl, NOT browser pages. Clicking them reads as
"broken" but is expected: each answers with an auth error until a key is
attached.

| Endpoint | URL | Without a key |
|----------|-----|---------------|
| MaaS gateway (API base) | https://maas.apps.cluster-6bsfv.dyn.redhatworkshops.io | 404 on the bare root — normal for an API base |
| Model list (per user) | `GET /maas-api/v1/models` + the user's API key | 401 |
| Scene-5 provider base URL | https://maas.apps.cluster-6bsfv.dyn.redhatworkshops.io/v1 | paste into the IDE provider; don't click |
| On-prem model call | `POST /self-hosted-models/<name>/v1/chat/completions` + key (`gpt-oss-120b`, `kimi-k3`, `nemotron-lightning`) | 401 |
| Cloud model call | `POST /v1/chat/completions` + key with the plain name (`claude-opus-5-1`, `gemini-3-pro`, `terra-large-context`) | 401 |

Known flakes — both surface as "Error loading API keys" on the API-keys page,
with different signatures:

- 2026-09-29, INTERMITTENT, plain-text body: "invalid character ..." — the
  gateway's 200ms auth timeout under load (RHOAIENG-71638, the guide's Issue 7).
  Fixed with `AUTH_SERVICE_TIMEOUT=2s` on the rhcl-operator subscription + a
  gateway restart. If it recurs: refresh the page (maas-ui retries); if it
  persists, re-check that env var and restart the gateway and
  `deploy/authorino -n kuadrant-system`.
- 2026-10-02, CONSISTENT, empty body: "unexpected end of JSON input", EVERY
  `/maas-api/*` call 503s at ~250ms — the gateway's WASM shim failed to load.
  The kuadrant-operator pod serves `plugin.wasm` on :8082 and liveness-flaps on
  its 1s probes; a gateway restart in a dead window exhausts Envoy's ~20s fetch
  retry limit and gives up permanently. Fixed/verified with
  `./gateway-wasm-watchdog.sh` (waits for an operator up-window, restarts the
  gateway, verifies 200). Run `./gateway-wasm-watchdog.sh --watch` on a shoot
  day to self-heal.

`./run-demo.sh` prints these live (mints one key per division, fires one
inference per allowed model, prints the workbench URL when the pod is Running).

## Users + password

ALL 14 users share ONE password — the value is in gitignored
`ignore/fedaura-demo.env` (`DEMO_PASSWORD`; never commit it into this file).
It is the `DEMO_PASSWORD` from the last `setup-demo.sh` regen. Forgot it?
Reset with `DEMO_PASSWORD='new' ./setup-demo.sh` — regenerates the htpasswd;
oauth pods restart (~1 min) before the new password works.

| Division | Model list user (run-demo.sh) | Second user (spare) | Group |
|----------|----------------------------|---------------------|-------|
| Sales | dwight-from-sales | jim-from-sales | fedaura-sales |
| Local Branches | andy-from-branch | pete-from-branch | fedaura-branch |
| Credit / Loans | lane-from-credit | oscar-from-credit | fedaura-credit |
| Developers | richard-from-developers | **dinesh-from-developers** (owns the Lenora workbench) | fedaura-developers |
| IT | gilfoyle-from-it | jared-from-it | fedaura-it |
| Risk | toby-from-risk | angela-from-risk | fedaura-risk |
| Marketing | don-from-marketing | peggy-from-marketing | fedaura-marketing |

- API keys are minted PER USER (`POST /v1/api-keys` with that user's OpenShift
  token as bearer); `./run-demo.sh` mints + prints one per division.
- The cap is per USER: a second key for the same user shares one bucket; the
  second user in the division gets a fresh bucket (key-multiplication beat).

Shoot decision (2026-10-02): film BOTH as **dinesh** — mint dinesh's key on
camera and walk his Developers model list (scene 3: Kimi K3 and Claude Opus
5.1), then the workbench (scene 5). One character across both scenes; same
division tier either way. The scene-3 split-screen card shows the marketer's
list as Claude + Gemini (cloud only) after the access reshuffle.

## Dinesh's workbench (scene 5 right pane)

- Project `lenora-dev`, workbench `lenora-workbench` (Notebook CR), PVC 5Gi;
  `lenora-prod` exists as an empty sibling project (the dev/prod split).
- Login as `dinesh-from-developers` — `richard-from-developers` works too
  (group grant, clusterrole `edit` on the project).
- **Zoo Code and OpenCode v2 are pre-installed**: the seed Job installs the
  pinned 3.84.0 Zoo Code by ID from Open VSX and the OpenCode v2 CLI via the
  opencode.ai installer (~204MB). Both live on the PVC, so they survive pod
  restarts; only `./cleanup-demo.sh` (PVC delete) loses them, and the next
  `./setup-demo.sh` re-installs. OpenCode binary:
  `/opt/app-root/src/.opencode/bin/opencode`.
- OpenChamber (the OpenCode web UI) is NOT deployed — it binds localhost and
  has no Route, so it would be off camera; the on-camera surface is the
  terminal CLI.
- Lenora starter at `/opt/app-root/src/lenora/` — `assistant.py` reads
  `GATEWAY_URL` / `GATEWAY_KEY` / `LENORA_MODEL` from the environment at
  runtime.
- The gateway provider is NOT pre-configured — Dinesh copies the base URL +
  API key on camera (scene-5 beat: add the "Red Hat AI" provider, the dropdown
  populates with only the division's allowed models).

## Quick commands

```bash
cd demo/corporate-scenario

./setup-demo.sh          # idempotent; safe to re-run (skips completed work)
./run-demo.sh            # walks scenes 3-5; prints the workbench URL
./warmup-cloud-quota.sh  # prepare scene 6: burn IT's cloud quota for a real 429
./verify-fa-cap.sh       # prove the whole 7x6 matrix holds
./relabel-usage-dashboard.sh  # keep glm-53-flash off the usage dashboards (idempotent)
./fake-consumption.sh    # backfill the usage scoreboard (scene 6 dashboard)
                         # ORG_SCALE=1 DAYS=6 ./fake-consumption.sh  # org scale: 76k users (emp- ids, 8 demo users merged (76,008)), 6-day trend, ~536K records
                         #   PREREQ: the LokiStack CR sets maxQuerySeries 100000 (default 500 400s every per-user panel at org scale)
                         #   and MinIO's PVC is 30Gi (~2M inodes — 536K chunk objects exhausted the 10Gi volume's 655K inodes).
                         #   After pushing: POST /flush on the ingester (see the script's GOTCHA) — the scoreboard is stale until chunks upload.
./apply-usage-dashboards.sh  # apply the three Fed Aura usage dashboards (division + user + cost)
                         #   FEDAURA_USAGE_SCALE=9500 multiplies every panel x9500 — the 8 demo
                         #   users read as the 80k org (76,000 active, ~2.3B tokens/h); queries
                         #   still read the same ~48 streams, renders in <1s. Revert: re-run without the env.
./gateway-wasm-watchdog.sh --watch  # keep the gateway API alive on a shoot day (self-heals wasm 503s)
./cleanup-demo.sh        # teardown — WARNING: deletes the workbench PVC
                         # (extensions, OpenCode CLI + Lenora starter gone until next setup)

# OpenShell agent sandboxing add-on (optional, independent of the above)
DEMO_PASSWORD='...' ./setup-openshell.sh  # operator + gateway + 2 sandboxed OpenCode agents (~3 min)
                         #   idempotent; FORCE_RECREATE=true rebuilds both sandboxes
DEMO_PASSWORD='...' ./setup-openshell-console.sh  # web dashboard for the sandboxes (~2 min)
./verify-openshell.sh    # 44 checks; SKIP_AGENT=1 skips the two live model calls (~90s)
./cleanup-openshell.sh   # unwind just this add-on; --operator also removes the operator
```

## OpenShell sandboxes (agent-sandboxing beat)

- Two OpenCode agents in `lenora-dev`, **identical except their egress policy**:
  `opencode-open` (GitLab full + GitHub read-only) and `opencode-secured`
  (GitLab full, GitHub unreachable). Sandbox objects are
  `default--opencode-open` and `default--opencode-secured`. They appear in the
  RHOAI dashboard under **AI hub > Agents > Deployments** as `Sandboxed` and
  `Ready`, with an empty `Framework` column (whole-agent sandboxing).
- **Nothing to set up on camera.** The `openshell` CLI is on the workbench PVC
  at `$HOME/bin/openshell` (already on the image's default PATH) and the
  gateway is pre-registered, so a fresh terminal can go straight in:

  ```bash
  openshell sandbox list                                      # both Ready
  openshell sandbox exec --name opencode-open --tty -- bash -l
  opencode                                                    # key + model already exported
  ```

- Use `exec --tty`, **not** `sandbox connect`. Only one client may own the
  sandbox's original shell and the gateway tracks that ownership, not your
  terminal. A session that ended without `Ctrl-P Ctrl-Q` leaves every later
  `connect` hanging or `attached read-only`, even from a workbench that no
  longer exists. Do NOT try to clear it with `sandbox stop`: a stopped sandbox
  cannot re-bootstrap its gateway token and every later `start` fails with
  `IssueSandboxToken bootstrap exchange failed`. Delete and recreate instead.
- The money shot, run from the workbench terminal:

  ```bash
  # open agent: reads GitHub fine, cannot write to it
  openshell sandbox exec --name opencode-open -- curl -s -o /dev/null -w '%{http_code}\n' https://api.github.com/zen
  openshell sandbox exec --name opencode-open -- curl -s -X POST https://api.github.com/gists
  #   -> {"error":"policy_denied","layer":"l7","policy":"github_readonly",...}

  # secured agent: GitHub does not exist to it, GitLab does
  openshell sandbox exec --name opencode-secured -- curl -sv https://api.github.com/zen
  #   -> Immediate connect fail for 198.18.0.2: Permission denied
  openshell sandbox exec --name opencode-secured -- curl -s -o /dev/null -w '%{http_code}\n' https://gitlab.com/api/v4/projects
  #   -> 200
  ```

- Policy swap is **hot-loaded** (no restart, the agent keeps running):
  `openshell policy set --policy policy-open.yaml --wait --timeout 120 opencode-open`.
  Policies are published rendered in the `openshell-policies` ConfigMap:
  `oc get configmap openshell-policies -o jsonpath='{.data.policy-open\.yaml}'`
  (escape the dot, or it silently returns nothing).
- The agents think with `claude-opus-5-1` by default, or `qwen3-235b-a22b` when
  set up with `MAAS_MODEL=qwen3-235b-a22b ./setup-openshell.sh`, through Fed
  Aura's own MaaS gateway on
  a key minted for `dinesh-from-developers`, so division caps apply to the agent
  as they do to a human. Key lives in secret `openshell-maas-key`.
- Gateway has **no Route** by design (it accepts unauthenticated calls, so it
  stays ClusterIP + NetworkPolicy-fenced to the namespace). Reach it only from
  inside `lenora-dev` as `http://openshell:8080`.
- **Web dashboard** (optional): `setup-openshell-console.sh` installs the
  OpenShell console at `https://openshell.<appsDomain>`, which lists both
  sandboxes on one page. It needs an OIDC provider, so it imports a separate
  `openshell` realm into the cluster's Keycloak and signs in as
  `dinesh-from-developers` (an `openshell-admin`, so every workspace is
  visible). The realm backing the cluster's own login is left alone. It also
  adds `server.oidc.*` to the gateway release, without which the header reads
  "Unauthenticated Local Dev" instead of the real user - the gateway has to
  validate the token the dashboard forwards, not just accept the call.
- Full detail + gotchas: [manifests/openshell/README.md](manifests/openshell/README.md).

## Console screenshots

`./screenshot.sh` logs in as a demo user (or the cluster admin), walks the
console pages the video needs, and captures 1920x1080 PNGs into `screenshots/`.
It drives `screenshots.mjs` with playwright-core (bootstrapped one-time into the
gitignored repo-root `ignore/shots-node/`, no browser download) against the
Chromium in the playwright cache or system Chrome.

```bash
./screenshot.sh                     # all screens: dinesh, 3 personas, admin
./screenshot.sh --user dinesh       # one user's screens
./screenshot.sh --screen workbench  # one screen; comma list OK: --screen dashboard-division,dashboard-cost
```

Screen list (in shoot order; see `--list` for the live registry):

| File | Screen | User |
|------|--------|------|
| `06-login-idp.png` | IdP chooser, captured mid-login | first user |
| `07-home-dinesh.png` | console Home: lenora-dev/lenora-prod cards (dev/prod split) | dinesh |
| `08-keys-dinesh.png` | API keys page | dinesh |
| `09-subscription-dinesh.png` | Subscriptions tab, Subscription view | dinesh |
| `18-subscription-models-dinesh.png` | Subscriptions tab, Model view: models WITH per-model hourly + monthly caps (scene 4) | dinesh |
| `10-playground-dinesh.png` | Gen AI Studio playground | dinesh |
| `11-playground-models-dinesh.png` | Configure-playground modal: Available models = exactly the division catalog, 2 of 2 (scene 3) | dinesh |
| `12/13-catalog-*.png` | subscriptions Model view per persona: don = Claude+Gemini, lane = 2 on-prem (scene 3) | don, lane |
| `14-catalog-toby-no-subscription.png` | Risk: the "Request a subscription" empty state — no models on screen | toby |
| `15-workbench-dinesh.png` | Dinesh's Lenora workbench (code-server, scene 5) — needs `./setup-demo.sh` (deleted by `cleanup-demo.sh`) | dinesh |
| `16-admin-keys-subs.png` | admin API-key inventory (all 14 users' keys) | admin |
| `03/05/02-*.png` | Observe & monitor dashboards (scene 6 scoreboard): division / user / cost | admin |

- Passwords: demo users from `ignore/fedaura-demo.env` (`DEMO_PASSWORD`); the
  admin from `../../.creds` (or `FEDAURA_ADMIN_PASSWORD`). The admin screens
  are skipped when neither is present.
- `FEDAURA_SHOT_RANGE` sets the dashboards' time range (default `1h`; 7d 504s through the console BFF);
  `FEDAURA_SHOT_SCALE=2` => 4K PNGs; `FEDAURA_SHOT_FULLPAGE=1` => full-page
  captures; `FEDAURA_HOST` overrides the cluster host.
- The playground modal is opened but never submitted (nothing is created);
  it needs a project, so it exists for dinesh only — the subscriptions Model
  view is the persona surface.
 - ORG-SCALE CAVEAT (verified live 2026-10-06): after the 76k-user backfill
   (536K records = 536K streams — tokens are stream labels) the dashboards'
   $-range panels CANNOT render in the console: the headline query takes ~8.6
   min and the console BFF's timeouts are HARDCODED (WriteTimeout 60s,
   ResponseHeaderTimeout 30s — odh-dashboard core-bff, no env/ConfigMap knob),
   so every panel 504s at ~60s regardless of the querier's timeout. Raising
   queryTimeout to 15m changed nothing for the console and cascaded a full
   LokiStack roll — back at 3m. WHAT RENDERS: `FEDAURA_SHOT_RANGE=1h` with a
   fresh 8-user wave (`./fake-consumption.sh`, then POST /flush) — every
   panel on all three dashboards renders in <1s. The dashboards are applied
   with `FEDAURA_USAGE_SCALE=9500` — the 8 demo users read as the 80k org
   (76,000 active users, ~2.3B tokens, ~693K requests/h); avg tokens/request
   and avg cost/request stay honest (their ratio forms are never wrapped).
   `screenshots/` holds the
   fresh 16-shot set (re-captured 2026-10-07, 1h range, data-bearing);
   `02b-cost-dashboard-by-user.png` sits outside the screenshots.mjs shot
   registry. The 2026-10-05 `01-dinesh-view-no-fedaura-tabs`
   and `04-division-dashboard-cost-by-division` evidence PNGs are deleted —
   superseded by `02-cost-dashboard-estimated-cost` (per-division spend).
`apply-usage-dashboards.sh` also creates `usage-logs-all-secret` — the maas-controller
provisions the `usage-logs-all` PersesDatasource but never its credential (every Loki
panel 403s without it). The SA token in that secret carries cluster-admin (the gateway's
OPA rejected narrower grants — verified on z4rgm 2026-10-05); it is server-side and
cluster-internal only (read by the Perses proxy), never exposed via any Route.
The cost dashboard prices tokens with `billingRate.perToken` read live from the
MaaSSubscriptions — set rates in `demo/corporate-scenario/manifests/subscriptions.yaml`
and re-run `./apply-usage-dashboards.sh` to bake them into the queries.
