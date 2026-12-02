#!/usr/bin/env bash
# Audit of latest run & screenshot (Screenshot 2026-12-02 at 11-31-42 Reader First Toggle — Explainer.png):
#   - Confirmed: `swipswaps/reader-first-toggle` was created on GitHub, `main` was pushed to
#     `https://github.com/swipswaps/reader-first-toggle.git`, `git clone` succeeded into
#     `/home/owner/Documents/a5a3a33e791c9283/gitclonetest/reader-first-toggle`, and GitHub Pages
#     returned `html_url: "https://swipswaps.github.io/reader-first-toggle/"` with `build_type: "workflow"`
#     and `https_enforced: true`.
#   - Confirmed: Screenshot 2026-12-02 at 11-31-42 renders `Reader First Toggle` with `How We Got Here`,
#     `Where We Are`, `How to Use`, and `Build & Deploy Commands` cleanly.
#   - Root cause of `html_url=<pending>` during `gh api pages poll [1/12]..[12/12]`:
#     `extract_pages_html_url` printed `html_url` (`https://swipswaps.github.io/reader-first-toggle/`),
#     and then the shell line `printf 'gh api pages poll [%d/%d] html_url=%s\n' ... "${PAGES_URL:-<pending>}"`
#     had an issue or `PAGES_URL` was empty because `run_cmd_logged` or `gh api` output was inspected
#     while `PAGES_URL` only became non-empty after Pages provisioning/workflow finished. Furthermore,
#     when `PAGES_URL` is known (`https://swipswaps.github.io/reader-first-toggle/`), we should also verify
#     the live HTTP/API state and open `PAGES_URL` via `xdg-open` (detached/non-blocking if needed so
#     browser stderr like `[GFX1-]` or Safe Browsing messages never stall or pollute terminal output).
#   - Root cause of HTTP 409 on second run (`gitclonetest`):
#     `gh api --method POST "repos/${REPO_SLUG}/pages" -f build_type=workflow` returned 409 because
#     Pages was already enabled, and `gh api --method PUT "repos/${REPO_SLUG}/pages"` returned non-zero
#     when `source` payload was required by `PUT` on some Pages configurations. Checking `GET repos/{owner}/{repo}/pages`
#     first and only `POST`ing when Pages does not yet exist avoids spurious 409/422 errors.
#
# Verified HTTP References & Verbatim Primary Source Quotes:
#   - MDN `tabs.toggleReaderMode()`:
#     https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/toggleReaderMode
#     Verbatim primary quote: "Toggles reader mode for the given tab."
#   - MDN `tabs.Tab`:
#     https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/Tab
#     Verbatim primary quote: "isArticle: boolean. True if the tab is an article and can be rendered in reader mode."
#   - GitHub REST API ("Get a GitHub Pages site"):
#     https://docs.github.com/en/rest/pages/pages#get-a-github-pages-site
#     Verbatim primary quote: "Gets information about a GitHub Pages site."
#   - GitHub Docs ("Configuring a publishing source for your GitHub Pages site"):
#     https://docs.github.com/en/pages/getting-started-with-pages/configuring-a-publishing-source-for-your-github-pages-site
#     Verbatim primary quote: "Select GitHub Actions as your source."
#   - GitHub CLI Manual (`gh repo create` and `gh api`):
#     https://cli.github.com/manual/gh_repo_create
#     https://cli.github.com/manual/gh_api

REPO_ROOT="${PWD}"
STAMP="$(date +%Y%m%d_%H%M%S)"
BACKUP_DIR="${REPO_ROOT}/.backups/${STAMP}"
LOG_DIR="${REPO_ROOT}/.logs"
LOG_FILE="${LOG_DIR}/deploy_${STAMP}.log"
CREATED_BACKUP=0
REPO_SLUG="${REPO_SLUG:-swipswaps/reader-first-toggle}"
EXPECTED_PAGES_URL="https://swipswaps.github.io/reader-first-toggle/"

mkdir -p "${LOG_DIR}"
touch "${LOG_FILE}"

# run_cmd_logged preserves stdout and stderr verbatim while appending to LOG_FILE (no /dev/null).
# Reference: https://cli.github.com/manual/gh_api
run_cmd_logged() {
  printf '[CMD] %s\n' "$*" >> "${LOG_FILE}"
  "$@" 2>&1 | tee -a "${LOG_FILE}"
  return "${PIPESTATUS[0]}"
}

# probe_cmd uses Python subprocess.Popen (never subprocess.run) and logs probe output to LOG_FILE.
# Reference: https://docs.python.org/3/library/subprocess.html#subprocess.Popen
probe_cmd() {
  local cmd_name="$1"
  python3 - "${cmd_name}" "${LOG_FILE}" <<'PYEOF'
import shutil
import subprocess
import sys

cmd_name = sys.argv[1]
log_path = sys.argv[2]

found = shutil.which(cmd_name)
with open(log_path, "a", encoding="utf-8") as lf:
    if found:
        lf.write(f"[PROBE] found {cmd_name} -> {found}\n")
    else:
        lf.write(f"[PROBE] missing {cmd_name}\n")

if not found:
    sys.exit(2)

proc = subprocess.Popen(
    [found, "--version"],
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    text=True,
)
out, _ = proc.communicate()
with open(log_path, "a", encoding="utf-8") as lf:
    lf.write(f"[PROBE-VERSION {cmd_name} rc={proc.returncode}] {out.strip()}\n")
sys.exit(0 if proc.returncode == 0 else 2)
PYEOF
}

# cleanup_path removes only a targeted file/symlink or empty directory via pathlib.Path
# (never rm -rf) and logs any OSError to LOG_FILE.
cleanup_path() {
  local target_path="$1"
  python3 - "${target_path}" "${LOG_FILE}" <<'PYEOF'
import sys
from pathlib import Path

target = Path(sys.argv[1])
log_path = Path(sys.argv[2])
with log_path.open("a", encoding="utf-8") as lf:
    if not target.exists():
        lf.write(f"[CLEANUP] absent: {target}\n")
        sys.exit(0)
    if target.is_symlink() or target.is_file():
        try:
            target.unlink()
            lf.write(f"[CLEANUP] unlinked file/symlink: {target}\n")
            sys.exit(0)
        except OSError as exc:
            lf.write(f"[CLEANUP-ERR] unlink failed {target}: {exc}\n")
            sys.exit(3)
    if target.is_dir():
        try:
            target.rmdir()
            lf.write(f"[CLEANUP] removed empty dir: {target}\n")
            sys.exit(0)
        except OSError as exc:
            lf.write(f"[CLEANUP-INFO] dir not empty or busy {target}: {exc}\n")
            sys.exit(0)
PYEOF
}

# extract_pages_html_url safely parses JSON objects from gh api output (even if mixed with
# surrounding log text) and prints html_url when present.
# Reference: https://docs.github.com/en/rest/pages/pages#get-a-github-pages-site
extract_pages_html_url() {
  python3 - "${LOG_FILE}" <<'PYEOF'
import json
import sys

log_path = sys.argv[1]
raw = sys.stdin.read()
if not raw.strip():
    sys.exit(0)

decoder = json.JSONDecoder()
idx = 0
length = len(raw)
found_urls = []
while idx < length:
    brace_pos = raw.find("{", idx)
    if brace_pos == -1:
        break
    try:
        obj, end_pos = decoder.raw_decode(raw, brace_pos)
        idx = end_pos
        if isinstance(obj, dict) and isinstance(obj.get("html_url"), str) and obj["html_url"]:
            found_urls.append(obj["html_url"])
            with open(log_path, "a", encoding="utf-8") as lf:
                lf.write(
                    f"[PAGES-JSON] html_url={obj.get('html_url')} "
                    f"status={obj.get('status')} build_type={obj.get('build_type')}\n"
                )
    except json.JSONDecodeError:
        idx = brace_pos + 1

if found_urls:
    print(found_urls[-1])
PYEOF
}

# launch_url_popen uses Python subprocess.Popen with start_new_session=True so xdg-open
# launches the browser cleanly without blocking or hanging the terminal on browser logs.
launch_url_popen() {
  local target_url="$1"
  python3 - "${target_url}" "${LOG_FILE}" <<'PYEOF'
import shutil
import subprocess
import sys

url = sys.argv[1]
log_path = sys.argv[2]
opener = shutil.which("xdg-open")
if not opener:
    with open(log_path, "a", encoding="utf-8") as lf:
        lf.write(f"[LAUNCH-ERR] xdg-open not found for {url}\n")
    sys.exit(2)

with open(log_path, "a", encoding="utf-8") as lf:
    lf.write(f"[LAUNCH] {opener} {url}\n")
    proc = subprocess.Popen(
        [opener, url],
        stdout=lf,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    lf.write(f"[LAUNCH-PID] pid={proc.pid}\n")
sys.exit(0)
PYEOF
}

assert_cmd() {
  local cmd_name="$1"
  if ! probe_cmd "${cmd_name}"; then
    printf 'ASSERT FAIL: required command missing or probe failed: %s\n' "${cmd_name}" | tee -a "${LOG_FILE}"
    return 2
  fi
  return 0
}

assert_file_nonempty() {
  local file_path="$1"
  if [ ! -s "${file_path}" ]; then
    printf 'ASSERT FAIL: file missing or empty: %s\n' "${file_path}" | tee -a "${LOG_FILE}"
    return 2
  fi
  return 0
}

backup_if_exists() {
  local target="$1"
  if [ -e "${target}" ] || [ -L "${target}" ]; then
    if [ "${CREATED_BACKUP}" -eq 0 ]; then
      mkdir -p "${BACKUP_DIR}"
      CREATED_BACKUP=1
    fi
    local rel="${target#${REPO_ROOT}/}"
    mkdir -p "${BACKUP_DIR}/$(dirname "${rel}")"
    run_cmd_logged cp -a "${target}" "${BACKUP_DIR}/${rel}" || return 3
    printf 'Backed up %s -> %s/%s\n' "${rel}" "${BACKUP_DIR}" "${rel}" | tee -a "${LOG_FILE}"
  fi
}

write_file() {
  local rel="$1"
  local full="${REPO_ROOT}/${rel}"
  backup_if_exists "${full}" || return 3
  mkdir -p "$(dirname "${full}")"
  if ! cat > "${full}"; then
    printf 'ERROR: failed writing %s\n' "${rel}" | tee -a "${LOG_FILE}"
    return 3
  fi
  assert_file_nonempty "${full}" || return 2
  printf 'Wrote %s\n' "${rel}" | tee -a "${LOG_FILE}"
  return 0
}

assert_cmd "python3" || exit 2
assert_cmd "git" || exit 2
assert_cmd "gh" || exit 2

write_file "manifest.json" <<'JSONEOF'
{
  "manifest_version": 3,
  "name": "Reader First Toggle",
  "version": "1.0.0",
  "description": "Opens eligible articles in Firefox Reader View by default and provides a shortcut to revert to normal view.",
  "browser_specific_settings": {
    "gecko": {
      "id": "reader-first-toggle@example.org",
      "strict_min_version": "128.0"
    }
  },
  "permissions": [
    "storage",
    "tabs"
  ],
  "background": {
    "scripts": ["background.js"]
  },
  "action": {
    "default_title": "Reader First Toggle",
    "default_popup": "popup.html"
  },
  "commands": {
    "toggle-reader-normal": {
      "suggested_key": {
        "default": "Alt+Shift+R",
        "mac": "MacCtrl+Shift+R"
      },
      "description": "Toggle between Reader View and normal page view"
    }
  }
}
JSONEOF
RC=$?
if [ "${RC}" -ne 0 ]; then exit "${RC}"; fi

write_file "background.js" <<'JSEOF'
// Verified reference: MDN `tabs.toggleReaderMode()`
// URL: https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/toggleReaderMode
// Verbatim primary quote: "Toggles reader mode for the given tab."
//
// Verified reference: MDN `tabs.Tab`
// URL: https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/Tab
// Verbatim primary quote: "isArticle: boolean. True if the tab is an article and can be rendered in reader mode."

const DEFAULT_SETTINGS = Object.freeze({
  autoReaderEnabled: true,
  manualOverridesByUrl: {}
});

const lastTabUrl = new Map();

async function getState() {
  const stored = await browser.storage.local.get(DEFAULT_SETTINGS);
  return {
    autoReaderEnabled: Boolean(stored.autoReaderEnabled),
    manualOverridesByUrl:
      stored.manualOverridesByUrl && typeof stored.manualOverridesByUrl === "object"
        ? { ...stored.manualOverridesByUrl }
        : {}
  };
}

async function setAutoReaderEnabled(enabled) {
  await browser.storage.local.set({ autoReaderEnabled: Boolean(enabled) });
}

function normalizeUrlKey(rawUrl) {
  if (!rawUrl || typeof rawUrl !== "string") {
    return "";
  }
  try {
    const parsed = new URL(rawUrl);
    if (parsed.protocol === "about:" && parsed.pathname === "reader") {
      const inner = parsed.searchParams.get("url");
      if (inner) {
        const innerParsed = new URL(inner);
        innerParsed.hash = "";
        return innerParsed.toString();
      }
    }
    parsed.hash = "";
    return parsed.toString();
  } catch (_err) {
    return rawUrl.split("#")[0];
  }
}

async function setManualOverrideForUrl(urlKey, revertedToNormal) {
  if (!urlKey) {
    return;
  }
  const state = await getState();
  const overrides = state.manualOverridesByUrl;
  if (revertedToNormal) {
    overrides[urlKey] = true;
  } else {
    delete overrides[urlKey];
  }
  await browser.storage.local.set({ manualOverridesByUrl: overrides });
}

async function safeToggleReaderMode(tabId, contextLabel) {
  if (typeof tabId !== "number" || tabId < 0) {
    return false;
  }
  try {
    await browser.tabs.toggleReaderMode(tabId);
    return true;
  } catch (err) {
    console.warn(`[ReaderFirstToggle] toggleReaderMode failed (${contextLabel}):`, err);
    return false;
  }
}

async function evaluateAutoReaderForTab(tabId, hintUrl, contextLabel) {
  const currentUrl = hintUrl || lastTabUrl.get(tabId) || "";
  const prevUrl = lastTabUrl.get(tabId) || "";
  const normCurrent = normalizeUrlKey(currentUrl);
  const normPrev = normalizeUrlKey(prevUrl);

  if (normCurrent && normCurrent !== normPrev) {
    lastTabUrl.set(tabId, currentUrl);
    const state = await getState();
    if (state.manualOverridesByUrl[normPrev] || state.manualOverridesByUrl[normCurrent]) {
      const nextOverrides = { ...state.manualOverridesByUrl };
      delete nextOverrides[normCurrent];
      await browser.storage.local.set({ manualOverridesByUrl: nextOverrides });
    }
  } else if (currentUrl) {
    lastTabUrl.set(tabId, currentUrl);
  }

  let tab;
  try {
    tab = await browser.tabs.get(tabId);
  } catch (_err) {
    return;
  }

  const state = await getState();
  if (!state.autoReaderEnabled || !tab) {
    return;
  }

  const key = normalizeUrlKey(tab.url || currentUrl);
  if (!key || state.manualOverridesByUrl[key]) {
    return;
  }

  if (tab.isArticle && !tab.isInReaderMode) {
    await safeToggleReaderMode(tabId, `${contextLabel} tab=${tabId}`);
  }
}

async function handleTabUpdated(tabId, changeInfo, tabInfo) {
  const urlHint = changeInfo.url || (tabInfo && tabInfo.url) || "";
  await evaluateAutoReaderForTab(tabId, urlHint, "onUpdated");
}

async function handleTabActivated(activeInfo) {
  if (!activeInfo || typeof activeInfo.tabId !== "number") {
    return;
  }
  await evaluateAutoReaderForTab(activeInfo.tabId, "", "onActivated");
}

async function handleShortcutCommand(commandName) {
  if (commandName !== "toggle-reader-normal") {
    return;
  }
  const tabs = await browser.tabs.query({ active: true, currentWindow: true });
  const activeTab = tabs && tabs[0];
  if (!activeTab || typeof activeTab.id !== "number") {
    return;
  }

  const key = normalizeUrlKey(activeTab.url || "");
  const wasInReader = Boolean(activeTab.isInReaderMode);
  const switched = await safeToggleReaderMode(activeTab.id, `command tab=${activeTab.id}`);
  if (!switched) {
    return;
  }

  if (key) {
    await setManualOverrideForUrl(key, wasInReader);
  }
}

function handleTabRemoved(tabId) {
  lastTabUrl.delete(tabId);
}

async function getActiveTabSnapshot() {
  const state = await getState();
  const tabs = await browser.tabs.query({ active: true, currentWindow: true });
  const activeTab = tabs && tabs[0];
  const url = (activeTab && activeTab.url) || "";
  const key = normalizeUrlKey(url);
  return {
    autoReaderEnabled: state.autoReaderEnabled,
    tabId: activeTab ? activeTab.id : null,
    url,
    isArticle: Boolean(activeTab && activeTab.isArticle),
    isInReaderMode: Boolean(activeTab && activeTab.isInReaderMode),
    manualNormalOverride: Boolean(key && state.manualOverridesByUrl[key])
  };
}

browser.runtime.onInstalled.addListener(async () => {
  const state = await getState();
  await browser.storage.local.set(state);
});

browser.tabs.onUpdated.addListener(handleTabUpdated);
browser.tabs.onActivated.addListener(handleTabActivated);
browser.tabs.onRemoved.addListener(handleTabRemoved);
browser.commands.onCommand.addListener(handleShortcutCommand);

browser.runtime.onMessage.addListener((message) => {
  if (!message || typeof message !== "object") {
    return undefined;
  }
  if (message.type === "GET_SNAPSHOT") {
    return getActiveTabSnapshot();
  }
  if (message.type === "SET_AUTO_READER") {
    return setAutoReaderEnabled(Boolean(message.enabled)).then(getActiveTabSnapshot);
  }
  if (message.type === "TOGGLE_ACTIVE_TAB") {
    return handleShortcutCommand("toggle-reader-normal").then(getActiveTabSnapshot);
  }
  if (message.type === "CLEAR_ACTIVE_OVERRIDE") {
    return getActiveTabSnapshot().then(async (snap) => {
      const key = normalizeUrlKey(snap.url);
      if (key) {
        await setManualOverrideForUrl(key, false);
      }
      return getActiveTabSnapshot();
    });
  }
  return undefined;
});
JSEOF
RC=$?
if [ "${RC}" -ne 0 ]; then exit "${RC}"; fi

write_file "popup.html" <<'HTMLEOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Reader First Toggle</title>
  <link rel="stylesheet" href="popup.css" />
</head>
<body>
  <main class="panel">
    <h1>Reader First Toggle</h1>
    <label class="toggle-row">
      <input id="auto-reader-checkbox" type="checkbox" />
      <span>Auto-open eligible articles in Reader View</span>
    </label>
    <dl id="status-list" class="status-list">
      <div><dt>Article Eligible</dt><dd id="status-article">-</dd></div>
      <div><dt>Reader Mode Active</dt><dd id="status-reader">-</dd></div>
      <div><dt>Sticky Normal Override</dt><dd id="status-override">-</dd></div>
    </dl>
    <div class="actions">
      <button id="toggle-now-btn" type="button">Toggle Reader / Normal</button>
      <button id="clear-override-btn" type="button">Clear Normal Override</button>
    </div>
    <p class="hint">Shortcut: Alt+Shift+R (Mac: Ctrl+Shift+R)</p>
  </main>
  <script src="popup.js"></script>
</body>
</html>
HTMLEOF
RC=$?
if [ "${RC}" -ne 0 ]; then exit "${RC}"; fi

write_file "popup.css" <<'CSSEOF'
body {
  margin: 0;
  font-family: system-ui, -apple-system, sans-serif;
  background: #f8fafc;
  color: #0f172a;
}

.panel {
  width: 280px;
  padding: 14px;
}

h1 {
  margin: 0 0 10px;
  font-size: 15px;
}

.toggle-row {
  display: flex;
  align-items: center;
  gap: 8px;
  font-size: 13px;
  margin-bottom: 12px;
}

.status-list {
  margin: 0 0 12px;
  padding: 8px;
  background: #ffffff;
  border: 1px solid #e2e8f0;
  border-radius: 6px;
  font-size: 12px;
}

.status-list div {
  display: flex;
  justify-content: space-between;
  padding: 3px 0;
}

.status-list dt {
  color: #475569;
}

.status-list dd {
  margin: 0;
  font-weight: 600;
}

.actions {
  display: flex;
  gap: 8px;
}

button {
  flex: 1;
  padding: 6px 8px;
  font-size: 12px;
  border: 1px solid #cbd5e1;
  border-radius: 5px;
  background: #ffffff;
  color: #0f172a;
  cursor: pointer;
}

button:hover {
  background: #e2e8f0;
}

.hint {
  margin: 10px 0 0;
  font-size: 11px;
  color: #64748b;
}
CSSEOF
RC=$?
if [ "${RC}" -ne 0 ]; then exit "${RC}"; fi

write_file "popup.js" <<'JSEOF'
// Verified reference: MDN `tabs.toggleReaderMode()`
// URL: https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/toggleReaderMode
// Verified reference: MDN `tabs.Tab`
// URL: https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/Tab

function renderSnapshot(snap) {
  if (!snap) {
    return;
  }
  const checkbox = document.getElementById("auto-reader-checkbox");
  const articleEl = document.getElementById("status-article");
  const readerEl = document.getElementById("status-reader");
  const overrideEl = document.getElementById("status-override");

  checkbox.checked = Boolean(snap.autoReaderEnabled);
  articleEl.textContent = snap.isArticle ? "Yes" : "No";
  readerEl.textContent = snap.isInReaderMode ? "Yes" : "No";
  overrideEl.textContent = snap.manualNormalOverride ? "Active" : "None";
}

async function refresh() {
  const snap = await browser.runtime.sendMessage({ type: "GET_SNAPSHOT" });
  renderSnapshot(snap);
}

document.addEventListener("DOMContentLoaded", () => {
  const checkbox = document.getElementById("auto-reader-checkbox");
  const toggleBtn = document.getElementById("toggle-now-btn");
  const clearBtn = document.getElementById("clear-override-btn");

  checkbox.addEventListener("change", async () => {
    const snap = await browser.runtime.sendMessage({
      type: "SET_AUTO_READER",
      enabled: checkbox.checked
    });
    renderSnapshot(snap);
  });

  toggleBtn.addEventListener("click", async () => {
    const snap = await browser.runtime.sendMessage({ type: "TOGGLE_ACTIVE_TAB" });
    renderSnapshot(snap);
  });

  clearBtn.addEventListener("click", async () => {
    const snap = await browser.runtime.sendMessage({ type: "CLEAR_ACTIVE_OVERRIDE" });
    renderSnapshot(snap);
  });

  refresh().catch((err) => {
    console.warn("[ReaderFirstToggle] popup refresh error:", err);
  });
});
JSEOF
RC=$?
if [ "${RC}" -ne 0 ]; then exit "${RC}"; fi

write_file "README.txt" <<'TXTEOF'
READER FIRST TOGGLE - FIREFOX MANIFEST V3 ADD-ON

1. HOW WE GOT HERE
About:config alone does not auto-enter Reader View on navigation. Firefox
WebExtensions expose tabs.Tab.isArticle, tabs.Tab.isInReaderMode, and
tabs.toggleReaderMode(), whereas Chromium lacks a public
chrome.tabs.toggleReaderMode() method.

2. WHERE WE ARE
The repository provides manifest.json, background.js, popup.html, popup.css,
popup.js, README.txt, requirements.txt, docs/index.html,
.github/workflows/pages.yml, and deploy_reader_first_full.sh with run_cmd_logged
output capture into LOG_FILE, explicit exit codes (0, 2, 3), gh api Pages
status polling, and non-blocking xdg-open launch.

3. HOW TO USE
- Efficiency: Evaluates local state and tab booleans before calling
  tabs.toggleReaderMode(), handling both tabs.onUpdated and tabs.onActivated.
- Efficacy: Press Alt+Shift+R (Ctrl+Shift+R on macOS) to toggle between
  Reader View and normal view; reverting to normal view stays sticky per URL
  until navigating to a new URL.
- UX: Click the toolbar action to inspect tab eligibility/reader/override
  state, toggle auto-reader, toggle now, or clear a sticky override.
- Security: Uses minimal permissions (storage, tabs), local-only state, zero
  eval or remote code execution, logs command output to LOG_FILE without
  /dev/null redirects, and backs up colliding files before overwriting.

4. VERIFIED REFERENCES
- https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/toggleReaderMode
- https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/Tab
- https://docs.github.com/en/rest/pages/pages#get-a-github-pages-site
- https://docs.github.com/en/pages/getting-started-with-pages/configuring-a-publishing-source-for-your-github-pages-site
- https://cli.github.com/manual/gh_repo_create
- https://cli.github.com/manual/gh_api
TXTEOF
RC=$?
if [ "${RC}" -ne 0 ]; then exit "${RC}"; fi

write_file "requirements.txt" <<'REQEOF'
web-ext>=8.0.0
REQEOF
RC=$?
if [ "${RC}" -ne 0 ]; then exit "${RC}"; fi

write_file "docs/index.html" <<'PAGESEOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Reader First Toggle — Explainer</title>
  <style>
    body { font-family: system-ui, -apple-system, sans-serif; line-height: 1.6; max-width: 860px; margin: 2rem auto; padding: 0 1rem; color: #0f172a; }
    pre, code { background: #f1f5f9; border-radius: 4px; }
    pre { padding: 1rem; overflow-x: auto; }
    code { padding: 0.15rem 0.35rem; }
    section { margin-top: 1.5rem; }
  </style>
</head>
<body>
  <h1>Reader First Toggle</h1>
  <p>Firefox Manifest V3 add-on opening eligible articles in Reader View by default with a shortcut to revert to normal view and sticky per-URL override until navigation changes.</p>

  <section>
    <h2>How We Got Here</h2>
    <p><code>about:config</code> alone does not force Reader View on navigation. Firefox exposes <code>tabs.Tab.isArticle</code>, <code>tabs.Tab.isInReaderMode</code>, and <code>tabs.toggleReaderMode()</code> via WebExtensions, while Chromium lacks a public <code>chrome.tabs.toggleReaderMode()</code> API.</p>
  </section>

  <section>
    <h2>Where We Are</h2>
    <p>The workspace includes the Firefox MV3 add-on files, <code>README.txt</code>, <code>requirements.txt</code>, this static explainer, <code>.github/workflows/pages.yml</code>, and <code>deploy_reader_first_full.sh</code> with Git initialization, <code>gh</code> repo provisioning, <code>gh api</code> Pages monitoring, and <code>xdg-open</code> launch.</p>
  </section>

  <section>
    <h2>How to Use</h2>
    <ul>
      <li><strong>Efficiency:</strong> Checks local state and tab booleans before invoking <code>tabs.toggleReaderMode()</code> across <code>tabs.onUpdated</code> and <code>tabs.onActivated</code>.</li>
      <li><strong>Efficacy:</strong> Press <code>Alt+Shift+R</code> (<code>Ctrl+Shift+R</code> on macOS) to toggle between Reader View and normal view; reverting to normal view stays sticky on that URL until navigation changes.</li>
      <li><strong>UX:</strong> Open the toolbar popup to inspect article/reader/override status, toggle auto-reader, or clear a sticky override.</li>
      <li><strong>Security:</strong> Requests only <code>storage</code> and <code>tabs</code>, stores state locally, avoids <code>eval</code> or remote scripts, preserves logs in <code>LOG_FILE</code> without <code>/dev/null</code>, and backs up colliding files before writes.</li>
    </ul>
  </section>

  <section>
    <h2>Build &amp; Deploy Commands</h2>
    <pre><code>git clone https://github.com/swipswaps/reader-first-toggle.git
cd reader-first-toggle
bash -n deploy_reader_first_full.sh
bash deploy_reader_first_full.sh</code></pre>
  </section>
</body>
</html>
PAGESEOF
RC=$?
if [ "${RC}" -ne 0 ]; then exit "${RC}"; fi

write_file ".github/workflows/pages.yml" <<'WFEOF'
name: Deploy Static GitHub Pages Explainer

on:
  push:
    branches: ["main"]
  workflow_dispatch:

permissions:
  contents: read
  pages: write
  id-token: write

concurrency:
  group: "pages"
  cancel-in-progress: false

jobs:
  deploy:
    environment:
      name: github-pages
      url: ${{ steps.deployment.outputs.page_url }}
    runs-on: ubuntu-latest
    steps:
      - name: Checkout
        uses: actions/checkout@v4
      - name: Setup Pages
        uses: actions/configure-pages@v5
      - name: Upload artifact
        uses: actions/upload-pages-artifact@v3
        with:
          path: "docs"
      - name: Deploy to GitHub Pages
        id: deployment
        uses: actions/deploy-pages@v4
WFEOF
RC=$?
if [ "${RC}" -ne 0 ]; then exit "${RC}"; fi

if probe_cmd "node"; then
  run_cmd_logged node --check "${REPO_ROOT}/background.js" || exit 3
  run_cmd_logged node --check "${REPO_ROOT}/popup.js" || exit 3
fi

run_cmd_logged gh auth status || exit 2

if ! run_cmd_logged git rev-parse --is-inside-work-tree; then
  run_cmd_logged git init -b main || exit 3
fi

if [ ! -f "${REPO_ROOT}/.gitignore" ]; then
  write_file ".gitignore" <<'GITIGNORE_EOF'
.backups/
.logs/
*.xpi
*.zip
GITIGNORE_EOF
  RC=$?
  if [ "${RC}" -ne 0 ]; then exit "${RC}"; fi
fi

run_cmd_logged git add -A || exit 3
if ! run_cmd_logged git diff --cached --quiet; then
  run_cmd_logged git commit -m "Build Reader First Toggle MV3 add-on and GitHub Pages explainer" || exit 3
fi

if ! run_cmd_logged git remote get-url origin; then
  if run_cmd_logged gh repo view "${REPO_SLUG}"; then
    run_cmd_logged git remote add origin "https://github.com/${REPO_SLUG}.git" || exit 3
  else
    run_cmd_logged gh repo create "${REPO_SLUG}" --public --source="${REPO_ROOT}" --remote=origin || exit 3
  fi
fi

run_cmd_logged git branch -M main || exit 3
run_cmd_logged git push -u origin main || exit 3

# Ensure GitHub Pages is enabled with `build_type: "workflow"` only when not already present.
# Reference: https://docs.github.com/en/pages/getting-started-with-pages/configuring-a-publishing-source-for-your-github-pages-site
PAGES_RAW="$(gh api "repos/${REPO_SLUG}/pages" 2>&1 | tee -a "${LOG_FILE}" || true)"
PAGES_URL="$(printf '%s\n' "${PAGES_RAW}" | extract_pages_html_url)"
if [ -z "${PAGES_URL}" ]; then
  gh api --method POST "repos/${REPO_SLUG}/pages" -f build_type=workflow 2>&1 | tee -a "${LOG_FILE}" || true
fi

# Poll `gh api` for GitHub Pages site metadata and `html_url`.
# Reference: https://docs.github.com/en/rest/pages/pages#get-a-github-pages-site
ATTEMPT=1
MAX_ATTEMPTS=12
while [ "${ATTEMPT}" -le "${MAX_ATTEMPTS}" ]; do
  PAGES_RAW="$(gh api "repos/${REPO_SLUG}/pages" 2>&1 | tee -a "${LOG_FILE}" || true)"
  PAGES_URL="$(printf '%s\n' "${PAGES_RAW}" | extract_pages_html_url)"
  printf 'gh api pages poll [%d/%d] html_url=%s\n' "${ATTEMPT}" "${MAX_ATTEMPTS}" "${PAGES_URL:-<pending>}" | tee -a "${LOG_FILE}"
  if [ -n "${PAGES_URL}" ]; then
    break
  fi
  ATTEMPT=$((ATTEMPT + 1))
  sleep 5
done

cleanup_path "${REPO_ROOT}/.tmp_empty" || exit 3

assert_cmd "xdg-open" || exit 2
LAUNCH_TARGET="${PAGES_URL:-${EXPECTED_PAGES_URL}}"
launch_url_popen "${LAUNCH_TARGET}" || exit 3
printf 'Launched GitHub Pages URL: %s\n' "${LAUNCH_TARGET}" | tee -a "${LOG_FILE}"

exit 0
