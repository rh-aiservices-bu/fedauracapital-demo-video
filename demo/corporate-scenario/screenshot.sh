#!/usr/bin/env bash
# Fed Aura Capital demo - RHOAI console screenshots.
#
# Bootstraps playwright-core (one-time, into the gitignored ignore/ dir), finds
# a Chromium binary, then drives demo/corporate-scenario/screenshots.mjs:
# logs in as a demo user (or the cluster admin), walks the console pages the
# video needs, and captures screenshots into screenshots/.
#
# Usage:
#   ./screenshot.sh                     # all screens (demo users + admin)
#   ./screenshot.sh --user dinesh       # only dinesh's screens
#   ./screenshot.sh --screen workbench  # one screen
#   ./screenshot.sh --list              # print the screen registry
#
# Env:
#   FEDAURA_HOST            console host (default rh-ai.apps.cluster-6bsfv.dyn.redhatworkshops.io)
#   FEDAURA_DEMO_PASSWORD   demo users' password (default: DEMO_PASSWORD in ignore/fedaura-demo.env)
#   FEDAURA_ADMIN_PASSWORD  cluster admin password (default: parsed from ../../.creds)
#   FEDAURA_SHOT_RANGE      dashboards' time range (default 1h; 7d panels 504 through the console BFF)
#   FEDAURA_SHOT_OUT        output dir relative to this dir (default screenshots)
#   FEDAURA_CHROME          Chromium executable override
#   FEDAURA_SHOT_SCALE      deviceScaleFactor (default 1; 2 => 4K png)
#   FEDAURA_SHOT_FULLPAGE   1 => full-page captures
set -euo pipefail
cd "$(dirname "$0")"

export FEDAURA_SHOT_DEPS="${FEDAURA_SHOT_DEPS:-../../ignore/shots-node}"   # repo-root ignore/ is gitignored (ignore/*)

# One-time playwright-core bootstrap (the library only - no browser download).
if [ ! -d "$FEDAURA_SHOT_DEPS/node_modules/playwright-core" ]; then
  echo "[shots] bootstrapping playwright-core into $FEDAURA_SHOT_DEPS (one-time)..."
  npm install --prefix "$FEDAURA_SHOT_DEPS" --no-fund --no-audit playwright-core >/dev/null
fi

# Find a Chromium executable: env override > managed playwright cache > system Chrome.
find_chrome() {
  local c
  for c in \
    "$HOME/Library/Caches/ms-playwright"/chromium-*/chrome-mac*/Google\ Chrome\ for\ Testing.app/Contents/MacOS/Google\ Chrome\ for\ Testing \
    /Applications/Google\ Chrome.app/Contents/MacOS/Google\ Chrome \
    "$HOME/Library/Caches/ms-playwright"/chromium-*/chrome-linux/chrome \
    /usr/bin/google-chrome /usr/bin/chromium-browser /usr/bin/chromium
  do
    if [ -x "$c" ]; then
      echo "$c"
      return
    fi
  done
  echo ""
}

export FEDAURA_CHROME="${FEDAURA_CHROME:-$(find_chrome)}"
if [ -z "$FEDAURA_CHROME" ]; then
  echo "[shots] no Chromium found - set FEDAURA_CHROME=/path/to/chrome" >&2
  exit 1
fi
echo "[shots] browser: $FEDAURA_CHROME"

exec node screenshots.mjs "$@"
