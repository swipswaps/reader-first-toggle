#!/usr/bin/env bash
# Upgraded self-contained generator, validator, and GitHub Pages status/launch script
# for the Firefox MV3 Reader-First Add-on.
# References:
#   https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/toggleReaderMode
#   https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/Tab

REPO_ROOT="${PWD}"
BACKUP_DIR="${REPO_ROOT}/.backups/$(date +%Y%m%d_%H%M%S)"
CREATED_BACKUP=0

backup_if_exists() {
  local target="$1"
  if [ -e "${target}" ] || [ -L "${target}" ]; then
    if [ "${CREATED_BACKUP}" -eq 0 ]; then
      mkdir -p "${BACKUP_DIR}"
      CREATED_BACKUP=1
    fi
    local rel="${target#${REPO_ROOT}/}"
    mkdir -p "${BACKUP_DIR}/$(dirname "${rel}")"
    cp -a "${target}" "${BACKUP_DIR}/${rel}"
    printf 'Backed up %s -> %s/%s\n' "${rel}" "${BACKUP_DIR}" "${rel}"
  fi
}

write_file() {
  local rel="$1"
  local full="${REPO_ROOT}/${rel}"
  backup_if_exists "${full}"
  mkdir -p "$(dirname "${full}")"
  cat > "${full}"
  printf 'Wrote %s\n' "${rel}"
}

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

write_file "background.js" <<'JSEOF'
// MDN tabs.toggleReaderMode():
// https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/toggleReaderMode
// MDN tabs.Tab:
// https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/Tab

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

async function handleTabUpdated(tabId, changeInfo, tabInfo) {
  const currentUrl = changeInfo.url || (tabInfo && tabInfo.url) || "";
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

  let tab = tabInfo;
  if (!tab || typeof tab.isArticle !== "boolean" || typeof tab.isInReaderMode !== "boolean") {
    try {
      tab = await browser.tabs.get(tabId);
    } catch (_err) {
      return;
    }
  }

  const state = await getState();
  if (!state.autoReaderEnabled) {
    return;
  }

  const key = normalizeUrlKey(tab.url || currentUrl);
  if (!key || state.manualOverridesByUrl[key]) {
    return;
  }

  if (tab.isArticle && !tab.isInReaderMode) {
    await safeToggleReaderMode(tabId, `auto-enter tab=${tabId}`);
  }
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

write_file "popup.js" <<'JSEOF'
// MDN tabs.toggleReaderMode():
// https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/toggleReaderMode
// MDN tabs.Tab:
// https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/Tab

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

write_file "README.txt" <<'TXTEOF'
READER FIRST TOGGLE - FIREFOX MANIFEST V3 ADD-ON

1. OVERVIEW
Reader First Toggle opens eligible article tabs in Firefox Reader View by
default when auto-reader is enabled, and provides a keyboard shortcut to
revert to normal view with sticky per-article override until navigation changes.

2. OFFICIAL DOCUMENTATION REFERENCES
- MDN tabs.toggleReaderMode():
  https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/toggleReaderMode
- MDN tabs.Tab:
  https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/Tab

3. HOW WE GOT HERE
About:config alone does not force Reader View on navigation. Firefox exposes
native Reader Mode state and toggle support in WebExtensions via isArticle,
isInReaderMode, and tabs.toggleReaderMode().

4. WHERE WE ARE
The repository provides manifest.json, background.js, popup.html, popup.css,
popup.js, README.txt, requirements.txt, docs/index.html, and
.github/workflows/pages.yml.

5. HOW TO USE
- Efficiency: Checks local state and tab booleans before calling toggleReaderMode().
- Efficacy: Press Alt+Shift+R (or Ctrl+Shift+R on macOS) to toggle view;
  reverting to normal view stays sticky on that URL until navigation changes.
- UX: Use the popup to toggle auto-reader, inspect tab status, or clear overrides.
- Security: Least-privilege permissions (storage, tabs), no eval or remote code,
  local-only state, and automatic backups before overwriting files.

6. VALIDATION AND RUN COMMANDS
Run standalone syntax validation on the script before executing it:
  bash -n deploy_reader_first.sh
  bash deploy_reader_first.sh
TXTEOF

write_file "requirements.txt" <<'REQEOF'
web-ext>=8.0.0
REQEOF

write_file "docs/index.html" <<'PAGESEOF'
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Reader First Toggle</title>
</head>
<body>
  <h1>Reader First Toggle</h1>
  <p>Firefox Manifest V3 add-on defaulting eligible articles to Reader View with a shortcut to revert to normal view.</p>
  <pre><code>bash -n deploy_reader_first.sh
bash deploy_reader_first.sh</code></pre>
</body>
</html>
PAGESEOF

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

chmod +x "${REPO_ROOT}/deploy_reader_first.sh"

if command -v node >/dev/null 2>&1; then
  node --check "${REPO_ROOT}/background.js"
  node --check "${REPO_ROOT}/popup.js"
fi

PAGES_URL=""
if command -v gh >/dev/null 2>&1 && gh auth status; then
  OWNER_REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner || true)"
  if [ -n "${OWNER_REPO}" ]; then
    PAGES_JSON="$(gh api "repos/${OWNER_REPO}/pages" || true)"
    if [ -n "${PAGES_JSON}" ]; then
      printf 'GitHub Pages status for %s:\n%s\n' "${OWNER_REPO}" "${PAGES_JSON}"
      if command -v python3 >/dev/null 2>&1; then
        PAGES_URL="$(printf '%s\n' "${PAGES_JSON}" | python3 -c 'import sys, json; data = json.load(sys.stdin); print(data.get("html_url", ""))')"
      fi
    fi
  fi
fi

if [ -z "${PAGES_URL}" ]; then
  PAGES_URL="file://${REPO_ROOT}/docs/index.html"
fi

if command -v xdg-open >/dev/null 2>&1; then
  xdg-open "${PAGES_URL}" || true
fi

printf 'Target URL: %s\n' "${PAGES_URL}"
exit 0
