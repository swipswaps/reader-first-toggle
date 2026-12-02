#!/usr/bin/env bash
# Audit & Compliance Notes:
#   - Implements opt-in `cssFlashGuardEnabled` (`false` by default so unexpected
#     visual hiding is strictly opt-in per Mozilla Add-on Policies; see
#     https://extensionworkshop.com/documentation/publish/add-on-policies/).
#   - Uses `"run_at": "document_start"` with `http://*/*` and `https://*/*` match
#     patterns in `content_scripts` (`flash-guard.css` and `flash-guard.js`) so
#     hiding only engages when explicitly enabled in `browser.storage.local` and
#     immediately clears if the page is not an article, `manualNormalOverride`
#     is active, `autoReaderEnabled` is off, `toggleReaderMode()` fails, or
#     Reader Mode activates (https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/manifest.json/content_scripts).
#   - Preserves stdout/stderr in `LOG_FILE` via `tee -a` (zero `/dev/null`), uses
#     `subprocess.Popen` in Python probes, `pathlib.Path` for cleanup, and exit
#     codes `0`, `2`, `3` (no `set -e`, `sed`, `subprocess.run`, `exit 1`, `rm -rf`).

REPO_ROOT="${PWD}"
STAMP="$(date +%Y%m%d_%H%M%S)"
BACKUP_DIR="${REPO_ROOT}/.backups/${STAMP}"
LOG_DIR="${REPO_ROOT}/.logs"
LOG_FILE="${LOG_DIR}/flash_guard_${STAMP}.log"
CREATED_BACKUP=0
REPO_SLUG="${REPO_SLUG:-swipswaps/reader-first-toggle}"

mkdir -p "${LOG_DIR}"
touch "${LOG_FILE}"

# run_cmd_logged preserves stdout and stderr verbatim while appending to LOG_FILE (no /dev/null).
run_cmd_logged() {
  printf '[CMD] %s\n' "$*" >> "${LOG_FILE}"
  "$@" 2>&1 | tee -a "${LOG_FILE}"
  return "${PIPESTATUS[0]}"
}

# probe_cmd uses Python subprocess.Popen (never subprocess.run) and logs probe output to LOG_FILE.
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

# query_pages_url calls `gh api repos/{owner}/{repo}/pages` via Python subprocess.Popen,
# logs raw output to LOG_FILE, and prints `html_url` if present.
query_pages_url() {
  local slug="$1"
  python3 - "${slug}" "${LOG_FILE}" <<'PYEOF'
import json
import subprocess
import sys

slug = sys.argv[1]
log_path = sys.argv[2]

proc = subprocess.Popen(
    ["gh", "api", f"repos/{slug}/pages"],
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    text=True,
)
out, _ = proc.communicate()

with open(log_path, "a", encoding="utf-8") as lf:
    lf.write(f"[PAGES-POLL rc={proc.returncode}] {out.strip()}\n")

if proc.returncode != 0 or not out.strip():
    sys.exit(0)

try:
    payload = json.loads(out)
except json.JSONDecodeError as exc:
    with open(log_path, "a", encoding="utf-8") as lf:
        lf.write(f"[PAGES-JSON-ERR] {exc}\n")
    sys.exit(0)

if isinstance(payload, dict):
    html_url = payload.get("html_url", "")
    if isinstance(html_url, str) and html_url:
        print(html_url)
PYEOF
}

# launch_url_popen uses Python subprocess.Popen with start_new_session=True so xdg-open
# launches without blocking or hanging the shell on browser stderr.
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
    printf 'ASSERT FAIL: required command missing: %s\n' "${cmd_name}" | tee -a "${LOG_FILE}"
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

# manifest.json adds opt-in content_scripts (`flash-guard.css` + `flash-guard.js`) at
# `document_start` for `http://*/*` and `https://*/*` without adding broad or extra APIs.
# Reference: https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/manifest.json/content_scripts
write_file "manifest.json" <<'JSONEOF'
{
  "manifest_version": 3,
  "name": "Reader First Toggle",
  "version": "1.1.0",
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
  "content_scripts": [
    {
      "matches": ["http://*/*", "https://*/*"],
      "css": ["flash-guard.css"],
      "js": ["flash-guard.js"],
      "run_at": "document_start"
    }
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

# flash-guard.css only hides body visibility when `data-rft-flash-guard="1"` is set
# on `document.documentElement`, so non-articles and overridden pages remain visible.
# Reference: https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/manifest.json/content_scripts
write_file "flash-guard.css" <<'FGCSSEOF'
html[data-rft-flash-guard="1"] body {
  visibility: hidden !important;
}
FGCSSEOF
RC=$?
if [ "${RC}" -ne 0 ]; then exit "${RC}"; fi

# flash-guard.js checks `cssFlashGuardEnabled`, `autoReaderEnabled`, and `manualOverridesByUrl`
# at `document_start`, clears the attribute if disabled/overridden or after a safety timeout,
# and responds to background clear/engage directives so non-articles are never left blank.
# Reference: https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/Content_scripts
write_file "flash-guard.js" <<'FGJSEOF'
(function () {
  const ATTR_NAME = "data-rft-flash-guard";
  const SAFETY_CLEAR_MS = 2500;
  let safetyTimer = null;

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

  function clearGuard(reason) {
    if (safetyTimer !== null) {
      window.clearTimeout(safetyTimer);
      safetyTimer = null;
    }
    if (document.documentElement && document.documentElement.hasAttribute(ATTR_NAME)) {
      document.documentElement.removeAttribute(ATTR_NAME);
    }
    if (reason && reason.startsWith("err:")) {
      console.warn("[ReaderFirstToggle] flash-guard cleared:", reason);
    }
  }

  function engageGuard() {
    if (!document.documentElement) {
      return;
    }
    document.documentElement.setAttribute(ATTR_NAME, "1");
    if (safetyTimer !== null) {
      window.clearTimeout(safetyTimer);
    }
    // Fail-safe timer guarantees non-articles or slow pages never remain hidden indefinitely.
    safetyTimer = window.setTimeout(() => {
      clearGuard("timeout");
    }, SAFETY_CLEAR_MS);
  }

  async function initFlashGuard() {
    try {
      const stored = await browser.storage.local.get({
        autoReaderEnabled: true,
        cssFlashGuardEnabled: false,
        manualOverridesByUrl: {}
      });
      const key = normalizeUrlKey(window.location.href);
      const overrides =
        stored.manualOverridesByUrl && typeof stored.manualOverridesByUrl === "object"
          ? stored.manualOverridesByUrl
          : {};
      if (stored.cssFlashGuardEnabled && stored.autoReaderEnabled && key && !overrides[key]) {
        engageGuard();
      } else {
        clearGuard("not-applicable");
      }
    } catch (err) {
      clearGuard(`err:${err}`);
    }
  }

  browser.runtime.onMessage.addListener((message) => {
    if (!message || typeof message !== "object") {
      return undefined;
    }
    if (message.type === "CLEAR_FLASH_GUARD") {
      clearGuard(message.reason || "background");
    }
    return undefined;
  });

  window.addEventListener("pagehide", () => clearGuard("pagehide"), { once: true });
  initFlashGuard();
})();
FGJSEOF
RC=$?
if [ "${RC}" -ne 0 ]; then exit "${RC}"; fi

# background.js manages `cssFlashGuardEnabled` (default false for AMO opt-in compliance)
# and sends `CLEAR_FLASH_GUARD` whenever Reader Mode activates, toggleReaderMode fails,
# or a page is not an article / is overridden.
# Reference: https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/toggleReaderMode
# Reference: https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/Tab
write_file "background.js" <<'JSEOF'
// Verified reference: MDN `tabs.toggleReaderMode()`
// URL: https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/toggleReaderMode
// Verbatim primary quote: "Toggles reader mode for the given tab."
//
// Verified reference: MDN `tabs.Tab`
// URL: https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/Tab
// Verbatim primary quote: "isArticle: boolean. True if the tab is an article and can be rendered in reader mode."
//
// Verified reference: Mozilla Extension Workshop Add-on Policies (opt-in behavior)
// URL: https://extensionworkshop.com/documentation/publish/add-on-policies/

const DEFAULT_SETTINGS = Object.freeze({
  autoReaderEnabled: true,
  cssFlashGuardEnabled: false,
  manualOverridesByUrl: {}
});

const lastTabUrl = new Map();

async function getState() {
  const stored = await browser.storage.local.get(DEFAULT_SETTINGS);
  return {
    autoReaderEnabled: Boolean(stored.autoReaderEnabled),
    cssFlashGuardEnabled: Boolean(stored.cssFlashGuardEnabled),
    manualOverridesByUrl:
      stored.manualOverridesByUrl && typeof stored.manualOverridesByUrl === "object"
        ? { ...stored.manualOverridesByUrl }
        : {}
  };
}

async function setSetting(key, value) {
  if (key !== "autoReaderEnabled" && key !== "cssFlashGuardEnabled") {
    return;
  }
  await browser.storage.local.set({ [key]: Boolean(value) });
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

async function clearFlashGuardInTab(tabId, reason) {
  if (typeof tabId !== "number" || tabId < 0) {
    return;
  }
  try {
    await browser.tabs.sendMessage(tabId, { type: "CLEAR_FLASH_GUARD", reason });
  } catch (_err) {
    // Tab may not have a content script (e.g., about:reader or privileged URL).
  }
}

async function safeToggleReaderMode(tabId, contextLabel) {
  if (typeof tabId !== "number" || tabId < 0) {
    return false;
  }
  try {
    await browser.tabs.toggleReaderMode(tabId);
    await clearFlashGuardInTab(tabId, "reader-entered");
    return true;
  } catch (err) {
    await clearFlashGuardInTab(tabId, "toggle-rejected");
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
  if (!tab) {
    return;
  }

  if (tab.isInReaderMode) {
    await clearFlashGuardInTab(tabId, "already-in-reader");
    return;
  }

  if (!state.autoReaderEnabled) {
    await clearFlashGuardInTab(tabId, "auto-reader-disabled");
    return;
  }

  const key = normalizeUrlKey(tab.url || currentUrl);
  if (!key || state.manualOverridesByUrl[key]) {
    await clearFlashGuardInTab(tabId, "override-or-no-key");
    return;
  }

  if (tab.isArticle && !tab.isInReaderMode) {
    await safeToggleReaderMode(tabId, `${contextLabel} tab=${tabId}`);
  } else if (tab.status === "complete" && !tab.isArticle) {
    await clearFlashGuardInTab(tabId, "not-an-article");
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
    cssFlashGuardEnabled: state.cssFlashGuardEnabled,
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
    return setSetting("autoReaderEnabled", Boolean(message.enabled)).then(getActiveTabSnapshot);
  }
  if (message.type === "SET_CSS_FLASH_GUARD") {
    return setSetting("cssFlashGuardEnabled", Boolean(message.enabled)).then(getActiveTabSnapshot);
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
    <label class="toggle-row">
      <input id="flash-guard-checkbox" type="checkbox" />
      <span>Opt-in CSS flash guard before Reader View</span>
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
  margin-bottom: 10px;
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
  const autoCheckbox = document.getElementById("auto-reader-checkbox");
  const flashCheckbox = document.getElementById("flash-guard-checkbox");
  const articleEl = document.getElementById("status-article");
  const readerEl = document.getElementById("status-reader");
  const overrideEl = document.getElementById("status-override");

  autoCheckbox.checked = Boolean(snap.autoReaderEnabled);
  flashCheckbox.checked = Boolean(snap.cssFlashGuardEnabled);
  articleEl.textContent = snap.isArticle ? "Yes" : "No";
  readerEl.textContent = snap.isInReaderMode ? "Yes" : "No";
  overrideEl.textContent = snap.manualNormalOverride ? "Active" : "None";
}

async function refresh() {
  const snap = await browser.runtime.sendMessage({ type: "GET_SNAPSHOT" });
  renderSnapshot(snap);
}

document.addEventListener("DOMContentLoaded", () => {
  const autoCheckbox = document.getElementById("auto-reader-checkbox");
  const flashCheckbox = document.getElementById("flash-guard-checkbox");
  const toggleBtn = document.getElementById("toggle-now-btn");
  const clearBtn = document.getElementById("clear-override-btn");

  autoCheckbox.addEventListener("change", async () => {
    const snap = await browser.runtime.sendMessage({
      type: "SET_AUTO_READER",
      enabled: autoCheckbox.checked
    });
    renderSnapshot(snap);
  });

  flashCheckbox.addEventListener("change", async () => {
    const snap = await browser.runtime.sendMessage({
      type: "SET_CSS_FLASH_GUARD",
      enabled: flashCheckbox.checked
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
About:config alone does not auto-enter Reader View on navigation. Because
Firefox evaluates article eligibility during page load, normal styling can
briefly appear before tabs.toggleReaderMode() switches into Reader View.
An optional CSS flash guard (cssFlashGuardEnabled, off by default for AMO
opt-in compliance) hides body visibility at document_start only when
enabled and clears cleanly on non-articles, overrides, or Reader Mode entry.

2. WHERE WE ARE
The repository includes manifest.json, background.js, flash-guard.css,
flash-guard.js, popup.html, popup.css, popup.js, README.txt, requirements.txt,
docs/index.html, .github/workflows/pages.yml, and update_flash_guard.sh.

3. HOW TO USE
- Efficiency: Checks local state and tab booleans before calling
  tabs.toggleReaderMode(), with a bounded fallback timer on flash-guard.js.
- Efficacy: Press Alt+Shift+R (Ctrl+Shift+R on macOS) to toggle Reader View
  and normal view; reverting to normal view stays sticky per URL until
  navigating to a new URL.
- UX: Toggle auto-reader and the opt-in CSS flash guard in the popup, inspect
  tab status, or clear a sticky normal override.
- Security: Minimal permissions (storage, tabs), local-only storage, zero
  eval or remote code, all command output appended to LOG_FILE without
  /dev/null, and automatic backups before overwriting.

4. VERIFIED REFERENCES
- https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/toggleReaderMode
- https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/Tab
- https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/manifest.json/content_scripts
- https://extensionworkshop.com/documentation/publish/add-on-policies/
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
  <p>Firefox Manifest V3 add-on opening eligible articles in Reader View by default with a shortcut to revert to normal view, sticky per-URL override until navigation changes, and an opt-in CSS flash guard setting.</p>

  <section>
    <h2>How We Got Here</h2>
    <p><code>about:config</code> alone does not force Reader View on navigation. Firefox exposes <code>tabs.Tab.isArticle</code>, <code>tabs.Tab.isInReaderMode</code>, and <code>tabs.toggleReaderMode()</code> via WebExtensions, and an opt-in <code>document_start</code> CSS flash guard (<code>cssFlashGuardEnabled</code>, default <code>false</code>) can reduce pre-reader visual flash while clearing on non-articles or overrides.</p>
  </section>

  <section>
    <h2>Where We Are</h2>
    <p>The workspace includes <code>manifest.json</code>, <code>background.js</code>, <code>flash-guard.css</code>, <code>flash-guard.js</code>, <code>popup.html</code>, <code>popup.css</code>, <code>popup.js</code>, <code>README.txt</code>, <code>requirements.txt</code>, <code>docs/index.html</code>, <code>.github/workflows/pages.yml</code>, and <code>update_flash_guard.sh</code>.</p>
  </section>

  <section>
    <h2>How to Use</h2>
    <ul>
      <li><strong>Efficiency:</strong> Evaluates local state and tab booleans before calling <code>tabs.toggleReaderMode()</code>, with fail-safe unhide in <code>flash-guard.js</code>.</li>
      <li><strong>Efficacy:</strong> Press <code>Alt+Shift+R</code> (<code>Ctrl+Shift+R</code> on macOS) to toggle between Reader View and normal view; reverting to normal view stays sticky per URL until navigation changes.</li>
      <li><strong>UX:</strong> Toggle auto-reader and the opt-in CSS flash guard in the toolbar popup, view tab status, or clear a sticky override.</li>
      <li><strong>Security:</strong> Requests only <code>storage</code> and <code>tabs</code>, stores state locally, avoids <code>eval</code> or remote code, logs all output to <code>LOG_FILE</code> without <code>/dev/null</code>, and backs up colliding files before writes.</li>
    </ul>
  </section>

  <section>
    <h2>Build &amp; Deploy Commands</h2>
    <pre><code>git clone https://github.com/swipswaps/reader-first-toggle.git
cd reader-first-toggle
bash -n update_flash_guard.sh
bash update_flash_guard.sh</code></pre>
  </section>
</body>
</html>
PAGESEOF
RC=$?
if [ "${RC}" -ne 0 ]; then exit "${RC}"; fi

if probe_cmd "node"; then
  run_cmd_logged node --check "${REPO_ROOT}/background.js" || exit 3
  run_cmd_logged node --check "${REPO_ROOT}/popup.js" || exit 3
  run_cmd_logged node --check "${REPO_ROOT}/flash-guard.js" || exit 3
fi

run_cmd_logged gh auth status || exit 2

if ! run_cmd_logged git rev-parse --is-inside-work-tree; then
  run_cmd_logged git init -b main || exit 3
fi

run_cmd_logged git add -A || exit 3
if ! run_cmd_logged git diff --cached --quiet; then
  run_cmd_logged git commit -m "Add opt-in CSS flash guard setting with AMO compliance guards" || exit 3
fi

if run_cmd_logged git remote get-url origin; then
  run_cmd_logged git branch -M main || exit 3
  run_cmd_logged git push -u origin main || exit 3
fi

PAGES_URL="$(query_pages_url "${REPO_SLUG}")"
printf 'gh api pages html_url=%s\n' "${PAGES_URL:-<pending>}" | tee -a "${LOG_FILE}"

cleanup_path "${REPO_ROOT}/.tmp_empty" || exit 3

assert_cmd "xdg-open" || exit 2
LAUNCH_TARGET="${PAGES_URL:-file://${REPO_ROOT}/docs/index.html}"
launch_url_popen "${LAUNCH_TARGET}" || exit 3
printf 'Launched target URL: %s\n' "${LAUNCH_TARGET}" | tee -a "${LOG_FILE}"

exit 0
