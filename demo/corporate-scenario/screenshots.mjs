#!/usr/bin/env node
/**
 * Fed Aura Capital demo - RHOAI console screenshot driver.
 *
 * Logs in as a demo user (or the cluster admin), walks the console pages the
 * video needs, and captures screenshots into screenshots/.
 *
 * Usage (via ./screenshot.sh, which bootstraps playwright-core + finds a browser):
 *   ./screenshot.sh                     # all screens (demo users + admin)
 *   ./screenshot.sh --user dinesh       # only dinesh's screens
 *   ./screenshot.sh --screen workbench  # one screen (see --list); comma list OK: --screen dashboard-division,dashboard-cost
 *   ./screenshot.sh --list              # print the screen registry
 *
 * Env:
 *   FEDAURA_HOST            console host (default rh-ai.apps.cluster-6bsfv.dyn.redhatworkshops.io)
 *   FEDAURA_SHOT_OUT        output dir relative to this dir (default screenshots)
 *   FEDAURA_DEMO_PASSWORD   demo users' password (default: DEMO_PASSWORD in ignore/fedaura-demo.env)
 *   FEDAURA_ADMIN_PASSWORD  cluster admin password (default: parsed from ../../.creds)
 *   FEDAURA_CHROME          Chromium executable override
 *   FEDAURA_SHOT_RANGE      dashboards' time range (default 1h; 7d panels 504 through the console BFF)
 *   FEDAURA_SHOT_SCALE      deviceScaleFactor (default 1 => 1920x1080 png; 2 => 4K)
 *   FEDAURA_SHOT_FULLPAGE   1 => full-page captures (dashboards are tall)
 */

import { createRequire } from "node:module";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(here, "../..");
const outDir = path.join(here, process.env.FEDAURA_SHOT_OUT || "screenshots");

// ---------------------------------------------------------------------------
// Config
// ---------------------------------------------------------------------------

const HOST = process.env.FEDAURA_HOST || "rh-ai.apps.cluster-6bsfv.dyn.redhatworkshops.io";
const BASE = `https://${HOST}`;
const SCALE = Number(process.env.FEDAURA_SHOT_SCALE || 1);
const FULLPAGE = process.env.FEDAURA_SHOT_FULLPAGE === "1";
const NAV_TIMEOUT = 60000;

function readEnvValue(file, key) {
  try {
    const m = fs.readFileSync(file, "utf8").match(new RegExp(`^${key}=(.*)$`, "m"));
    return m ? m[1].trim() : null;
  } catch {
    return null;
  }
}

// Demo users share ONE password (ignore/fedaura-demo.env, gitignored).
const DEMO_PASSWORD =
  process.env.FEDAURA_DEMO_PASSWORD || readEnvValue(path.join(repoRoot, "ignore/fedaura-demo.env"), "DEMO_PASSWORD");

// Cluster admin password: env override, else the workshop .creds file.
function adminPassword() {
  if (process.env.FEDAURA_ADMIN_PASSWORD) return process.env.FEDAURA_ADMIN_PASSWORD;
  try {
    const creds = fs.readFileSync(path.join(repoRoot, ".creds"), "utf8");
    const m = creds.match(/^Username admin\s*$/m)
      ? creds.match(/^Password (.+)$/m)
      : null;
    return m ? m[1].trim() : null;
  } catch {
    return null;
  }
}

const USERS = {
  dinesh: { name: "dinesh-from-developers", idp: "fedaura-demo", label: "Developers (owns the Lenora workbench)" },
  don: { name: "don-from-marketing", idp: "fedaura-demo", label: "Marketing (cloud only)" },
  lane: { name: "lane-from-credit", idp: "fedaura-demo", label: "Credit / Loans (on-prem only)" },
  toby: { name: "toby-from-risk", idp: "fedaura-demo", label: "Risk (no subscription, no models)" },
  admin: { name: "admin", idp: "rhbk", label: "cluster admin (sees the -admin usage dashboards)" },
};

// ---------------------------------------------------------------------------
// Screen registry - the pages the demo/video needs, in shoot order.
// Each entry: user (USERS key), path, file, and optional prepare(page) steps.
// Screens are grouped by user; the driver logs in once per user in order.
// ---------------------------------------------------------------------------

const SCREENS = [
  // dinesh - scene 3 (the model list is the policy) + scene 5 (developer's day)
  { name: "home", user: "dinesh", path: "/", file: "07-home-dinesh.png" },
  { name: "keys", user: "dinesh", path: "/maas/keys-and-subs", file: "08-keys-dinesh.png" },
  {
    name: "subscription",
    user: "dinesh",
    path: "/maas/keys-and-subs",
    file: "09-subscription-dinesh.png",
    prepare: async (page) => clickTab(page, "Subscriptions", { reloadUrl: `${BASE}/maas/keys-and-subs` }),
  },
  {
    name: "subscription-models",
    user: "dinesh",
    path: "/maas/keys-and-subs",
    file: "18-subscription-models-dinesh.png",
    prepare: openSubscriptionsModelView,
  },
  {
    name: "playground",
    user: "dinesh",
    path: "/gen-ai-studio/playground",
    file: "10-playground-dinesh.png",
  },
  {
    name: "playground-models",
    user: "dinesh",
    path: "/gen-ai-studio/playground",
    file: "11-playground-models-dinesh.png",
    prepare: openPlaygroundModelModal,
  },
  // The other personas' catalogs - scene 3 split-screen card. The playground
  // modal needs a project (dinesh only); the subscriptions Model view works
  // for any user with a subscription and shows the models WITH their caps.
  // Risk has no subscription - its empty Model view IS the shot.
  {
    name: "catalog-don",
    user: "don",
    path: "/maas/keys-and-subs",
    file: "12-catalog-don-models.png",
    prepare: openSubscriptionsModelView,
  },
  {
    name: "catalog-lane",
    user: "lane",
    path: "/maas/keys-and-subs",
    file: "13-catalog-lane-models.png",
    prepare: openSubscriptionsModelView,
  },
  {
    name: "catalog-toby",
    user: "toby",
    path: "/maas/keys-and-subs",
    file: "14-catalog-toby-no-subscription.png",
    // Risk has no subscription: the Subscriptions tab DOES render and switch
    // (verified live 2026-10-06) - the maas-ui's own "Request a subscription"
    // empty state is the Risk catalog shot (4,000 people, zero tooling).
    prepare: openSubscriptionsModelView,
  },
  // Dinesh's Lenora workbench - scene 5 right pane (code-server)
  {
    name: "workbench",
    user: "dinesh",
    path: "/notebook/lenora-dev/lenora-workbench",
    file: "15-workbench-dinesh.png",
    settle: 25000,
  },
  // admin - scene 6 (the scoreboard). The admin's own subscriptions view is
  // the per-user tenancy view ("Request a subscription" empty state) - the
  // caps on screen are the user Model-view shots above.
  { name: "admin-keys-subs", user: "admin", path: "/maas/keys-and-subs", file: "16-admin-keys-subs.png" },
  {
    name: "dashboard-division",
    user: "admin",
    path: "observe",
    file: "03-division-dashboard-top.png",
    dashboard: "Fed Aura · Usage by division",
    settle: 4000,
  },
  {
    name: "dashboard-user",
    user: "admin",
    path: "observe",
    file: "05-user-dashboard.png",
    dashboard: "Fed Aura · Usage by user",
    settle: 4000,
  },
  {
    name: "dashboard-cost",
    user: "admin",
    path: "observe",
    file: "02-cost-dashboard-estimated-cost.png",
    dashboard: "Fed Aura · Estimated cost",
    settle: 4000,
  },
];

// The IdP-chooser shot is captured mid-login (first login of the run).
const LOGIN_SHOT = { file: "06-login-idp.png" };

// ---------------------------------------------------------------------------
// Browser helpers
// ---------------------------------------------------------------------------

async function loginConsole(page, user, password, { idpShotPath = null } = {}) {
  const u = USERS[user];
  await page.goto(`${BASE}/`, { waitUntil: "domcontentloaded", timeout: NAV_TIMEOUT });

  // The console 302s to oauth-openshift. approval_prompt=force can bounce back
  // to the chooser once after a successful login - retry up to 3 times.
  for (let attempt = 1; attempt <= 3; attempt++) {
    await page.waitForLoadState("domcontentloaded").catch(() => {});
    if (!page.url().includes("oauth-openshift")) break;

    const idpLink = page.locator(`a:has-text("${u.idp}")`).first();
    if ((await idpLink.count()) && (await idpLink.isVisible().catch(() => false))) {
      if (attempt === 1 && idpShotPath) {
        await page.waitForTimeout(800);
        await page.screenshot({ path: idpShotPath });
        log(`    shot ${path.basename(idpShotPath)} (IdP chooser)`);
      }
      await idpLink.click();
      await page.waitForLoadState("domcontentloaded").catch(() => {});
    }

    const userField = page.locator('input[name="username"], #inputUsername, #username').first();
    await userField.waitFor({ state: "visible", timeout: 30000 });
    await userField.fill(u.name);
    await page.locator('input[name="password"], #inputPassword, #password').first().fill(password);
    await Promise.all([
      page.waitForNavigation({ waitUntil: "domcontentloaded", timeout: NAV_TIMEOUT }).catch(() => {}),
      page
        .locator('button[type="submit"], #kc-login, input[type="submit"], button:has-text("Log in")')
        .first()
        .click(),
    ]);
    await page.waitForTimeout(2000);
  }

  if (page.url().includes("oauth-openshift")) {
    throw new Error(`login did not complete for ${u.name} (still on ${page.url()})`);
  }
  // Wait for the console shell (user menu in the header).
  await page
    .locator('button:has-text("User menu"), [data-test="user-menu"]')
    .first()
    .waitFor({ state: "visible", timeout: 60000 })
    .catch(() => log("    warn: user menu not detected - continuing"));
  log(`    logged in as ${u.name} (${u.idp})`);
}

async function switchUser(context, page, user, password, opts = {}) {
  await context.clearCookies();
  await page.goto("about:blank");
  await loginConsole(page, user, password, opts);
}

// Dismiss the RHOAI welcome/tour modal (PatternFly 6) that intercepts pointer
// events after a fresh login. Safe to call anywhere; no-op without a modal.
async function dismissModal(page) {
  const backdrop = page.locator(".pf-v6-c-backdrop");
  if (!(await backdrop.count())) return;
  const close = page.locator('.pf-v6-c-modal-box [aria-label="Close"]').first();
  if (await close.count()) await close.click().catch(() => {});
  else await page.keyboard.press("Escape").catch(() => {});
  await page.waitForTimeout(1000);
  if (await backdrop.count()) await page.keyboard.press("Escape").catch(() => {});
  log("    dismissed welcome modal");
}

// Hide the "Take a guided tour" button/link so the tour never appears in a
// shot (it is console chrome, not part of the demo surface).
async function hideTour(page) {
  const hidden = await page
    .evaluate(() => {
      let n = 0;
      const hide = (el) => {
        el.style.display = "none";
        n++;
      };
      document.querySelectorAll('[aria-label="Take a guided tour"]').forEach(hide);
      Array.from(document.querySelectorAll("button, a"))
        .filter((el) => (el.textContent || "").trim() === "Take a guided tour")
        .forEach(hide);
      return n;
    })
    .catch(() => 0);
  if (hidden) log(`    hid ${hidden} tour button(s)`);
}

// Click a console tab. The maas-ui intermittently fails to render its tabs
// (the known "Error loading API keys" flake) - reload once before giving up.
async function clickTab(page, name, { reloadUrl = null } = {}) {
  let tab = page.locator(`[role="tab"]:has-text("${name}")`).first();
  try {
    await tab.waitFor({ state: "visible", timeout: 20000 });
  } catch {
    if (!reloadUrl) throw new Error(`tab "${name}" not found`);
    log(`    tab "${name}" not rendered - reloading once (maas-ui flake)`);
    await page.goto(reloadUrl, { waitUntil: "domcontentloaded", timeout: NAV_TIMEOUT });
    await page.waitForTimeout(6000);
    await dismissModal(page);
    tab = page.locator(`[role="tab"]:has-text("${name}")`).first();
    await tab.waitFor({ state: "visible", timeout: 20000 });
  }
  await tab.click();
  const selected = page.locator(`[role="tab"][aria-selected="true"]:has-text("${name}")`);
  for (let i = 0; i < 2 && !(await selected.isVisible().catch(() => false)); i++) {
    log(`    tab "${name}" click did not switch the view - retrying`);
    await page.waitForTimeout(1500);
    await tab.click();
    await page.waitForTimeout(3000);
  }
  await page.waitForTimeout(1500);
}

// The subscriptions tab's Model view: the models the logged-in user has access
// to, with per-model hourly + monthly token limits. Works for any user with a
// subscription (no project needed - the playground modal needs one). A user
// with no subscription (Risk, and the cluster admin) gets the maas-ui's own
// "Request a subscription" empty state - that shot is the point.
async function openSubscriptionsModelView(page) {
  await clickTab(page, "Subscriptions", { reloadUrl: `${BASE}/maas/keys-and-subs` });
  const mv = page.locator('button:has-text("Model view")').first();
  if (!(await mv.count().catch(() => 0))) {
    log("    no Model view toggle (no subscription) - shooting the empty state");
    return;
  }
  await mv.click();
  await page.waitForTimeout(2500);
  log("    subscriptions Model view");
}

// The user-facing model list: "Create playground" opens the Configure-playground
// modal whose Available-models table lists ONLY the user's allowed models.
// The shot keeps the modal open; the next navigation closes it. Nothing is
// created - the Create button is never clicked. For a user with no models
// (Risk) the button may be absent - the empty playground page is that shot.
async function openPlaygroundModelModal(page) {
  const create = page.locator('button:has-text("Create playground")').first();
  try {
    await create.waitFor({ state: "visible", timeout: 30000 });
  } catch {
    log("    warn: no Create-playground button (no models for this user) - shooting as-is");
    return;
  }
  await create.click();
  await page.locator(".pf-v6-c-modal-box").first().waitFor({ state: "visible", timeout: 20000 });
  await page.waitForTimeout(1200);
  const models = await page.locator(".pf-v6-c-modal-box tbody tr").count().catch(() => 0);
  log(`    configure-playground modal open (${models} model rows)`);
}

// Observe & monitor > Dashboard: the dashboards are a tab row on
// /observe-and-monitor/dashboard. The range param widens the window so the
// backfilled usage data is visible (the console defaults to the last 30m).
async function openObserveDashboard(page, displayName, range) {
  await page.goto(`${BASE}/observe-and-monitor/dashboard?start=${range}&refresh=0`, {
    waitUntil: "domcontentloaded",
    timeout: NAV_TIMEOUT,
  });
  await page.waitForTimeout(8000);
  await dismissModal(page);
  await clickTab(page, displayName);
  await page.waitForTimeout(4000);
  log(`    picked "${displayName}"`);
  if (process.env.FEDAURA_SHOT_DEBUG) {
    const dump = await page.evaluate(() => (document.querySelector("main") || document.body).outerHTML);
    const base = `debug-${displayName.replace(/[^a-z0-9]+/gi, "-").toLowerCase()}`;
    fs.writeFileSync(path.join(outDir, `${base}-loading.html`), dump);
  }
  // Perses panels at org scale take minutes to resolve; the loading state is
  // EMPTY content divs (no skeleton class), so wait for the chart SVGs to
  // stop appearing instead of polling a placeholder class.
  const t0 = Date.now();
  let last = -1, stable = 0;
  while (Date.now() - t0 < 720000 && stable < 3) {
    const n = await page.locator("svg:not([class*='Mui'])").count().catch(() => -1);
    if (n === last) stable++;
    else stable = 0;
    last = n;
    await page.waitForTimeout(3000);
  }
  log(`    panels settled (${((Date.now() - t0) / 1000).toFixed(0)}s, ${last} chart svgs)`);
  if (process.env.FEDAURA_SHOT_DEBUG) {
    const dump2 = await page.evaluate(() => (document.querySelector("main") || document.body).outerHTML);
    const base2 = `debug-${displayName.replace(/[^a-z0-9]+/gi, "-").toLowerCase()}`;
    fs.writeFileSync(path.join(outDir, `${base2}-shot.html`), dump2);
  }
}

function log(msg) {
  console.log(msg);
}

// ---------------------------------------------------------------------------
// Driver
// ---------------------------------------------------------------------------

function parseArgs(argv) {
  const args = { user: null, screen: null, list: false };
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === "--user") args.user = argv[++i];
    else if (argv[i] === "--screen") args.screen = argv[++i];
    else if (argv[i] === "--list") args.list = true;
    else if (argv[i] === "--help" || argv[i] === "-h") args.list = true;
  }
  return args;
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  if (args.list) {
    log("Screens (in shoot order):");
    for (const s of SCREENS) log(`  ${s.name.padEnd(24)} user=${s.user.padEnd(7)} ${s.file}`);
    log(`\nUsers: ${Object.entries(USERS).map(([k, v]) => `${k}=${v.name}`).join(", ")}`);
    return;
  }

  let selected = SCREENS;
  if (args.screen) selected = SCREENS.filter((s) => args.screen.split(",").includes(s.name));
  else if (args.user) selected = SCREENS.filter((s) => s.user === args.user);
  if (!selected.length) {
    console.error(`no screens matched ${args.screen ? `--screen ${args.screen}` : `--user ${args.user}`}`);
    process.exit(1);
  }

  if (!DEMO_PASSWORD) {
    console.error("DEMO_PASSWORD not set and ignore/fedaura-demo.env not found - cannot log in as demo users");
    process.exit(1);
  }
  const needsAdmin = selected.some((s) => s.user === "admin");
  const adminPass = needsAdmin ? adminPassword() : null;
  if (needsAdmin && !adminPass) {
    console.error("admin password not found (FEDAURA_ADMIN_PASSWORD or ../../.creds) - skipping admin screens");
    selected = selected.filter((s) => s.user !== "admin");
  }

  const depsDir = path.resolve(process.env.FEDAURA_SHOT_DEPS || path.join(repoRoot, "ignore/shots-node"));
  const requireFrom = createRequire(path.join(depsDir, "node_modules/"));
  const { chromium } = requireFrom("playwright-core");

  const executablePath = process.env.FEDAURA_CHROME || undefined;
  const browser = await chromium.launch({
    executablePath,
    headless: true,
    args: ["--no-sandbox", "--disable-dev-shm-usage"],
  });
  const context = await browser.newContext({
    viewport: { width: 1920, height: 1080 },
    deviceScaleFactor: SCALE,
    ignoreHTTPSErrors: true,
  });
  const page = await context.newPage();
  page.setDefaultTimeout(30000);

  fs.mkdirSync(outDir, { recursive: true });

  let currentUser = null;
  let firstLogin = true;
  for (const screen of selected) {
    if (currentUser !== screen.user) {
      const pass = screen.user === "admin" ? adminPass : DEMO_PASSWORD;
      log(`[login] ${USERS[screen.user].name} - ${USERS[screen.user].label}`);
      if (currentUser === null) {
        await loginConsole(page, screen.user, pass, {
          idpShotPath: firstLogin ? path.join(outDir, LOGIN_SHOT.file) : null,
        });
      } else {
        await switchUser(context, page, screen.user, pass);
      }
      currentUser = screen.user;
      firstLogin = false;
    }
    log(`[shot] ${screen.name} -> ${screen.file}`);
    try {
      if (screen.path === "observe") {
        await openObserveDashboard(page, screen.dashboard, process.env.FEDAURA_SHOT_RANGE || "1h");
      } else {
        await page.goto(`${BASE}${screen.path}`, { waitUntil: "domcontentloaded", timeout: NAV_TIMEOUT });
        await page.waitForTimeout(screen.settle || 4000);
        await dismissModal(page);
      }
      await hideTour(page);
      if (screen.prepare) await screen.prepare(page);
      await page.waitForTimeout(800);
      await page.screenshot({ path: path.join(outDir, screen.file), fullPage: FULLPAGE });
    } catch (err) {
      console.error(`  FAILED ${screen.name}: ${err.message.split("\n")[0]}`);
    }
  }

  await browser.close();
  log(`\ndone - screenshots in ${outDir}`);
}

main().catch((err) => {
  console.error(err);
  process.exit(1);
});
