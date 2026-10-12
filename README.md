# Fed Aura Capital — corporate MaaS demo

A self-contained RHOAI "Models as a Service" demo: a CIO rolls out governed
model access across an 80,000-person organization — seven divisions, one
gateway, per-division model catalogs and token budgets. Extracted from
[rhoai-maas-guide](https://github.com/rh-aiservices-bu/rhoai-maas-guide); the
full step-by-step guide is [demo/corporate-scenario/corporate-scenario.md](demo/corporate-scenario/corporate-scenario.md).

## Layout

| Path | What |
|---|---|
| [demo/corporate-scenario/](demo/corporate-scenario/) | The demo: setup/run/verify scripts, demo manifests, Perses dashboards, video assets ([materials/](demo/corporate-scenario/materials/)), [README](demo/corporate-scenario/README.md) + [CHEATSHEET](demo/corporate-scenario/CHEATSHEET.md), screenshots (gitignored) |
| [scripts/setup-maas.sh](scripts/setup-maas.sh) | Symlink → `maas-guide/scripts/setup-maas.sh` (pinned submodule commit) — base MaaS cluster setup, phases 0-9 |
| [manifests/](manifests/) | Symlink → `maas-guide/manifests` — manifests applied by `setup-maas.sh` |
| [maas-guide/](maas-guide/) | git submodule: upstream [rhoai-maas-guide](https://github.com/rh-aiservices-bu/rhoai-maas-guide) @ `main` — reference only, never modified |
| `ignore/`, `.creds` | gitignored local secrets + playwright deps (below) |

## Prerequisites

- `oc` logged in to an OpenShift cluster where RHOAI 3.x can be installed
- node/npm for screenshots (`screenshot.sh` bootstraps playwright-core into
  `ignore/shots-node/` — no browser download)
- gitignored local files (copy or create, never commit):
  - `ignore/fedaura-cloud.env` — `FEDAURA_CLOUD_KEY` for the external cloud models
  - `ignore/fedaura-demo.env` — `DEMO_PASSWORD` for the 14 demo users
  - `.creds` — cluster-admin console credentials (admin screenshots)

## Run (fresh cluster)

From the repo root:

```bash
./scripts/setup-maas.sh --model simulator --with-observability
```

Then the canonical runbook is [demo/corporate-scenario/README.md](demo/corporate-scenario/README.md):

```bash
cd demo/corporate-scenario
./setup-demo.sh                  # users, groups, IdP, models, MaaS CRDs
./run-demo.sh                    # video beats from the CLI (scenes 3-5)
./verify-fa-cap.sh               # 63 tests; SKIP_RATE_LIMIT=1 skips the quota burn
./fake-consumption.sh            # backfill synthetic usage into the LokiStack
./relabel-usage-dashboard.sh     # re-run after any fresh observability setup
./apply-usage-dashboards.sh      # apply the Fed Aura Perses dashboards
./screenshot.sh                  # console captures (dinesh, 3 personas, admin)
./cleanup-demo.sh                # tear down all demo resources
```

The OpenShell agent-sandboxing beat is a separate, optional add-on on top of
the demo above: two sandboxed OpenCode agents that differ only in which source
forge they may reach ([docs](demo/corporate-scenario/manifests/openshell/README.md)):

```bash
cd demo/corporate-scenario
DEMO_PASSWORD='...' ./setup-openshell.sh   # operator, gateway, 2 agent sandboxes
./verify-openshell.sh                       # 36 checks
./cleanup-openshell.sh                      # unwind (leaves the rest of the demo alone)
```

[maas-guide/](maas-guide/) stays pinned to upstream `main`; the demo never modifies it.
