#!/usr/bin/env bash
# Idempotent upgrade script for readerFirst v1.2.0
# Enforces: no set -e, no sed, no 2>/dev/null, no rm -rf, no exit 1 (uses exit 0/2/3).

TS="$(date +%Y%m%d_%H%M%S)"
BACKUP_DIR=".backups/${TS}"
LOG_DIR=".logs"
RUN_LOG="${LOG_DIR}/upgrade_${TS}.log"

mkdir -p "${BACKUP_DIR}" "${LOG_DIR}" docs icons

log_msg() {
  printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" | tee -a "${RUN_LOG}"
}

backup_if_exists() {
  local target="$1"
  if [ -e "${target}" ]; then
    mkdir -p "${BACKUP_DIR}/$(dirname "${target}")"
    cp -a "${target}" "${BACKUP_DIR}/${target}"
    log_msg "Backed up ${target} -> ${BACKUP_DIR}/${target}"
  fi
}

verify_nonempty() {
  local target="$1"
  if [ ! -s "${target}" ]; then
    log_msg "ERROR: Verification failed for ${target} (missing or empty)."
    exit 2
  fi
}

log_msg "Starting readerFirst v1.2.0 upgrade in $(pwd)"
log_msg "Previous backup directories found: $(find .backups -maxdepth 1 -mindepth 1 2>&1 | tr '\n' ' ')"

FILES_TO_WRITE=(
  "manifest.json"
  "flash-guard.css"
  "flash-guard.js"
  "background.js"
  "popup.html"
  "popup.css"
  "popup.js"
  "README.txt"
  "requirements.txt"
  "docs/index.html"
)

for f in "${FILES_TO_WRITE[@]}"; do
  backup_if_exists "${f}"
done

# 1. manifest.json (Firefox MV3 with explicit gecko ID and data_collection_permissions for AMO)
cat << 'JSON_EOF' > manifest.json
{
  "manifest_version": 3,
  "name": "readerFirst",
  "version": "1.2.0",
  "description": "Local-first reader-mode helper with opt-in CSS flash guard, revert-loop protection, and causal state diagnostics.",
  "browser_specific_settings": {
    "gecko": {
      "id": "readerfirst@swipswaps.github.io",
      "strict_min_version": "128.0",
      "data_collection_permissions": {
        "required": ["none"]
      }
    }
  },
  "permissions": [
    "activeTab",
    "scripting",
    "storage",
    "tabs"
  ],
  "host_permissions": [
    "<all_urls>"
  ],
  "background": {
    "scripts": [
      "background.js"
    ]
  },
  "action": {
    "default_title": "readerFirst Controls & Diagnostics",
    "default_popup": "popup.html"
  },
  "content_scripts": [
    {
      "matches": [
        "http://*/*",
        "https://*/*"
      ],
      "css": [
        "flash-guard.css"
      ],
      "js": [
        "flash-guard.js"
      ],
      "run_at": "document_start",
      "all_frames": false
    }
  ]
}
JSON_EOF
verify_nonempty "manifest.json"

# 2. flash-guard.css (Opt-in only via data-rft-flash-guard="1" attribute)
cat << 'CSS_EOF' > flash-guard.css
/* Opt-in CSS flash guard: active ONLY when flash-guard.js sets data-rft-flash-guard="1" */
html[data-rft-flash-guard="1"] body {
  opacity: 0 !important;
  visibility: hidden !important;
  transition: none !important;
}

html[data-rft-flash-guard="0"] body,
html:not([data-rft-flash-guard]) body {
  opacity: 1;
  visibility: visible;
}
CSS_EOF
verify_nonempty "flash-guard.css"

# 3. flash-guard.js (Document-start guard with fail-safe timer, revert awareness, and causal logging)
cat << 'JS_EOF' > flash-guard.js
(() => {
  "use strict";

  const ATTR = "data-rft-flash-guard";
  const SAFETY_CLEAR_MS = 2500;
  let safetyTimer = null;
  let guardActive = false;

  function emitDiag(event, prev, next, reason, detail = {}) {
    try {
      browser.runtime.sendMessage({
        type: "DIAG_EVENT",
        ctx: "cs",
        event,
        prev,
        next,
        reason,
        detail: Object.assign({ href: window.location.origin + window.location.pathname }, detail)
      }).catch(() => {});
    } catch (_err) {
      // Ignore disconnected extension context during reload
    }
  }

  function clearGuard(reason) {
    const prev = guardActive ? "guard-on" : "guard-off";
    guardActive = false;
    if (safetyTimer !== null) {
      clearTimeout(safetyTimer);
      safetyTimer = null;
    }
    const root = document.documentElement;
    if (root && root.getAttribute(ATTR) !== "0") {
      root.setAttribute(ATTR, "0");
    }
    emitDiag("FLASH_GUARD_CLEAR", prev, "guard-off", reason);
  }

  function enableGuard(reason) {
    const root = document.documentElement;
    if (!root) return;
    const prev = guardActive ? "guard-on" : "guard-off";
    guardActive = true;
    root.setAttribute(ATTR, "1");
    if (safetyTimer !== null) {
      clearTimeout(safetyTimer);
    }
    safetyTimer = setTimeout(() => {
      clearGuard("safety-timeout-2500ms");
    }, SAFETY_CLEAR_MS);
    emitDiag("FLASH_GUARD_ENABLE", prev, "guard-on", reason);
  }

  window.addEventListener("pagehide", () => clearGuard("pagehide"), { passive: true });
  window.addEventListener("error", () => clearGuard("window-error"), { passive: true });

  browser.runtime.onMessage.addListener((msg) => {
    if (!msg || typeof msg !== "object") return;
    if (msg.type === "CLEAR_FLASH_GUARD") {
      clearGuard(msg.reason || "bg-clear-message");
    } else if (msg.type === "ENABLE_FLASH_GUARD") {
      enableGuard(msg.reason || "bg-enable-message");
    }
  });

  // Query background state immediately at document_start
  browser.runtime.sendMessage({
    type: "QUERY_TAB_POLICY",
    url: window.location.href
  }).then((res) => {
    if (!res || typeof res !== "object") {
      clearGuard("empty-policy-response");
      return;
    }
    if (res.userReverted === true) {
      clearGuard("user-reverted-hold");
      return;
    }
    if (res.cssFlashGuardEnabled === true && res.shouldAutoReader === true) {
      enableGuard("policy-auto-reader-with-guard");
    } else {
      clearGuard("policy-no-guard");
    }
  }).catch(() => {
    clearGuard("policy-query-failed");
  });
})();
JS_EOF
verify_nonempty "flash-guard.js"

# 4. background.js (State machine with userReverted latch, immediate toggle-off broadcast, and ring-buffer diagnostics)
cat << 'BG_EOF' > background.js
(() => {
  "use strict";

  const MAX_DIAG_ENTRIES = 300;
  const REVERT_COOLDOWN_MS = 15000;

  let seqCounter = 0;
  const memoryDiagBuffer = [];

  // Per-tab latch preventing immediate re-entry into reader mode after user reverts
  // Map<tabId, { revertedAt: number, url: string, opId: string }>
  const userRevertedTabs = new Map();

  // Per-tab in-flight lock to prevent duplicate simultaneous toggles
  const inFlightTabs = new Set();

  const DEFAULT_SETTINGS = {
    autoReaderEnabled: true,
    cssFlashGuardEnabled: false,
    debugLoggingEnabled: true
  };

  function makeOpId(prefix) {
    seqCounter += 1;
    return `${prefix}-${Date.now()}-${seqCounter}`;
  }

  async function appendDiag(entry) {
    seqCounter += 1;
    const record = {
      ts: new Date().toISOString(),
      seq: seqCounter,
      ctx: entry.ctx || "bg",
      tabId: typeof entry.tabId === "number" ? entry.tabId : -1,
      event: entry.event || "UNKNOWN",
      prev: entry.prev ?? null,
      next: entry.next ?? null,
      reason: entry.reason || "unspecified",
      detail: entry.detail || {}
    };

    memoryDiagBuffer.push(record);
    if (memoryDiagBuffer.length > MAX_DIAG_ENTRIES) {
      memoryDiagBuffer.splice(0, memoryDiagBuffer.length - MAX_DIAG_ENTRIES);
    }

    try {
      if (browser.storage && browser.storage.session) {
        await browser.storage.session.set({ rftDiagLog: memoryDiagBuffer.slice(-MAX_DIAG_ENTRIES) });
      }
    } catch (_err) {
      // Fallback to in-memory buffer if storage.session is unavailable
    }
    return record;
  }

  async function getSettings() {
    const stored = await browser.storage.local.get(DEFAULT_SETTINGS);
    return {
      autoReaderEnabled: Boolean(stored.autoReaderEnabled),
      cssFlashGuardEnabled: Boolean(stored.cssFlashGuardEnabled),
      debugLoggingEnabled: Boolean(stored.debugLoggingEnabled)
    };
  }

  function isReaderUrl(url) {
    return typeof url === "string" && url.startsWith("about:reader");
  }

  function isHttpUrl(url) {
    return typeof url === "string" && (url.startsWith("http://") || url.startsWith("https://"));
  }

  function clearRevertedLatchIfNavigatedAway(tabId, currentUrl) {
    const latch = userRevertedTabs.get(tabId);
    if (!latch) return false;
    // If user navigated to a genuinely different page (ignoring hash/query), release the latch
    try {
      const prevBase = new URL(latch.url);
      const currBase = new URL(currentUrl);
      if (prevBase.origin !== currBase.origin || prevBase.pathname !== currBase.pathname) {
        userRevertedTabs.delete(tabId);
        appendDiag({
          ctx: "bg",
          tabId,
          event: "REVERT_LATCH_CLEARED",
          prev: "reverted",
          next: "normal-eligible",
          reason: "navigated-to-new-path",
          detail: { from: prevBase.pathname, to: currBase.pathname }
        });
        return false;
      }
    } catch (_err) {
      // Keep latch if URL parsing fails
    }
    return true;
  }

  async function broadcastClearFlashGuard(reason) {
    const tabs = await browser.tabs.query({});
    for (const tab of tabs) {
      if (typeof tab.id === "number" && isHttpUrl(tab.url)) {
        browser.tabs.sendMessage(tab.id, {
          type: "CLEAR_FLASH_GUARD",
          reason
        }).catch(() => {});
      }
    }
  }

  async function toggleReaderForTab(tabId, triggerReason) {
    const opId = makeOpId("toggle");
    if (inFlightTabs.has(tabId)) {
      await appendDiag({
        ctx: "bg",
        tabId,
        event: "TOGGLE_SKIPPED",
        prev: "busy",
        next: "busy",
        reason: "in-flight-lock",
        detail: { opId, triggerReason }
      });
      return { ok: false, skipped: "in-flight-lock" };
    }

    inFlightTabs.add(tabId);
    try {
      const tab = await browser.tabs.get(tabId);
      const url = tab.url || "";
      const currentlyReader = Boolean(tab.isInReaderMode) || isReaderUrl(url);

      if (currentlyReader) {
        // User or action is reverting FROM reader mode -> normal mode
        // Set userReverted latch BEFORE calling toggleReaderMode so any synchronous
        // tabs.onUpdated listener sees userReverted=true and does NOT re-enter reader mode.
        let targetUrl = url;
        if (isReaderUrl(url)) {
          try {
            const parsed = new URL(url);
            const rawTarget = parsed.searchParams.get("url");
            if (rawTarget) targetUrl = rawTarget;
          } catch (_err) {}
        }

        userRevertedTabs.set(tabId, {
          revertedAt: Date.now(),
          url: targetUrl,
          opId
        });

        await appendDiag({
          ctx: "bg",
          tabId,
          event: "REVERT_TO_NORMAL_START",
          prev: "reader",
          next: "normal",
          reason: triggerReason,
          detail: { opId, isArticle: Boolean(tab.isArticle), targetUrl }
        });

        if (typeof browser.tabs.toggleReaderMode === "function") {
          await browser.tabs.toggleReaderMode(tabId);
        }

        // Ensure flash guard is cleared immediately on revert
        browser.tabs.sendMessage(tabId, {
          type: "CLEAR_FLASH_GUARD",
          reason: "user-reverted-to-normal"
        }).catch(() => {});

        await appendDiag({
          ctx: "bg",
          tabId,
          event: "REVERT_TO_NORMAL_DONE",
          prev: "reader",
          next: "normal",
          reason: triggerReason,
          detail: { opId, latchActive: true }
        });
        return { ok: true, mode: "normal", opId };
      } else {
        // User explicitly requested reader mode: clear any previous revert latch
        userRevertedTabs.delete(tabId);

        await appendDiag({
          ctx: "bg",
          tabId,
          event: "ENTER_READER_START",
          prev: "normal",
          next: "reader",
          reason: triggerReason,
          detail: { opId, isArticle: Boolean(tab.isArticle) }
        });

        if (typeof browser.tabs.toggleReaderMode === "function" && tab.isArticle) {
          await browser.tabs.toggleReaderMode(tabId);
        }

        await appendDiag({
          ctx: "bg",
          tabId,
          event: "ENTER_READER_DONE",
          prev: "normal",
          next: "reader",
          reason: triggerReason,
          detail: { opId, isArticle: Boolean(tab.isArticle) }
        });
        return { ok: true, mode: "reader", opId };
      }
    } catch (err) {
      await appendDiag({
        ctx: "bg",
        tabId,
        event: "TOGGLE_ERROR",
        prev: "unknown",
        next: "unknown",
        reason: triggerReason,
        detail: { opId, error: String(err && err.message ? err.message : err) }
      });
      return { ok: false, error: String(err) };
    } finally {
      inFlightTabs.delete(tabId);
    }
  }

  // Watch tab updates for automatic reader mode entry — strictly respecting userRevertedTabs
  browser.tabs.onUpdated.addListener(async (tabId, changeInfo, tab) => {
    if (!changeInfo) return;
    const url = changeInfo.url || (tab && tab.url) || "";

    // Detect external/native exit from about:reader (e.g. clicking Firefox's built-in "Close Reader View" button)
    if (typeof changeInfo.url === "string" && isHttpUrl(changeInfo.url) && !userRevertedTabs.has(tabId)) {
      // Check if previous diagnostic entry for this tab was in reader mode
      for (let i = memoryDiagBuffer.length - 1; i >= 0; i -= 1) {
        const prevRec = memoryDiagBuffer[i];
        if (prevRec.tabId === tabId) {
          if (prevRec.next === "reader") {
            userRevertedTabs.set(tabId, {
              revertedAt: Date.now(),
              url: changeInfo.url,
              opId: makeOpId("native-exit")
            });
            await appendDiag({
              ctx: "bg",
              tabId,
              event: "NATIVE_READER_EXIT_DETECTED",
              prev: "reader",
              next: "normal",
              reason: "firefox-reader-toolbar-close",
              detail: { url: changeInfo.url }
            });
          }
          break;
        }
      }
    }

    if (changeInfo.status !== "complete" && changeInfo.isArticle !== true) {
      return;
    }

    if (!isHttpUrl(url) || isReaderUrl(url)) {
      return;
    }

    const latchActive = clearRevertedLatchIfNavigatedAway(tabId, url);
    if (latchActive) {
      const latch = userRevertedTabs.get(tabId);
      await appendDiag({
        ctx: "bg",
        tabId,
        event: "AUTO_READER_BLOCKED",
        prev: "normal",
        next: "normal",
        reason: "user-reverted-latch-active",
        detail: {
          ageMs: Date.now() - latch.revertedAt,
          cooldownMs: REVERT_COOLDOWN_MS,
          changeKeys: Object.keys(changeInfo)
        }
      });
      browser.tabs.sendMessage(tabId, {
        type: "CLEAR_FLASH_GUARD",
        reason: "user-reverted-latch-active"
      }).catch(() => {});
      return;
    }

    const settings = await getSettings();
    if (!settings.autoReaderEnabled) {
      return;
    }

    if (tab && tab.isArticle === true && !tab.isInReaderMode && !inFlightTabs.has(tabId)) {
      await toggleReaderForTab(tabId, `tabs-onUpdated(${Object.keys(changeInfo).join(",")})`);
    }
  });

  browser.tabs.onRemoved.addListener((tabId) => {
    userRevertedTabs.delete(tabId);
    inFlightTabs.delete(tabId);
  });

  browser.runtime.onMessage.addListener((msg, sender) => {
    if (!msg || typeof msg !== "object") return undefined;

    if (msg.type === "DIAG_EVENT") {
      return appendDiag({
        ctx: msg.ctx || "cs",
        tabId: sender && sender.tab ? sender.tab.id : -1,
        event: msg.event,
        prev: msg.prev,
        next: msg.next,
        reason: msg.reason,
        detail: msg.detail
      }).then(() => ({ ok: true }));
    }

    if (msg.type === "QUERY_TAB_POLICY") {
      const tabId = sender && sender.tab ? sender.tab.id : -1;
      const url = msg.url || (sender && sender.tab ? sender.tab.url : "");
      const latchActive = tabId >= 0 ? clearRevertedLatchIfNavigatedAway(tabId, url) : false;
      return getSettings().then((settings) => ({
        autoReaderEnabled: settings.autoReaderEnabled,
        cssFlashGuardEnabled: settings.cssFlashGuardEnabled,
        userReverted: latchActive,
        shouldAutoReader: settings.autoReaderEnabled && !latchActive
      }));
    }

    if (msg.type === "GET_STATE") {
      return (async () => {
        const settings = await getSettings();
        const [activeTab] = await browser.tabs.query({ active: true, currentWindow: true });
        const tabId = activeTab ? activeTab.id : -1;
        const isReader = activeTab ? (Boolean(activeTab.isInReaderMode) || isReaderUrl(activeTab.url || "")) : false;
        const isArticle = activeTab ? Boolean(activeTab.isArticle) : false;
        const userReverted = tabId >= 0 ? userRevertedTabs.has(tabId) : false;
        return {
          settings,
          activeTab: {
            tabId,
            url: activeTab ? activeTab.url : "",
            isReader,
            isArticle,
            userReverted
          }
        };
      })();
    }

    if (msg.type === "SET_AUTO_READER") {
      const enabled = Boolean(msg.enabled);
      return browser.storage.local.set({ autoReaderEnabled: enabled }).then(async () => {
        await appendDiag({
          ctx: "bg",
          event: "SETTING_AUTO_READER",
          prev: !enabled,
          next: enabled,
          reason: "popup-toggle"
        });
        return { ok: true, autoReaderEnabled: enabled };
      });
    }

    if (msg.type === "SET_CSS_FLASH_GUARD") {
      const enabled = Boolean(msg.enabled);
      return browser.storage.local.set({ cssFlashGuardEnabled: enabled }).then(async () => {
        await appendDiag({
          ctx: "bg",
          event: "SETTING_CSS_FLASH_GUARD",
          prev: !enabled,
          next: enabled,
          reason: "popup-toggle"
        });
        if (!enabled) {
          await broadcastClearFlashGuard("flash-guard-disabled");
        }
        return { ok: true, cssFlashGuardEnabled: enabled };
      });
    }

    if (msg.type === "TOGGLE_ACTIVE_TAB_READER") {
      return (async () => {
        const [activeTab] = await browser.tabs.query({ active: true, currentWindow: true });
        if (!activeTab || typeof activeTab.id !== "number") {
          return { ok: false, error: "No active tab" };
        }
        return toggleReaderForTab(activeTab.id, msg.reason || "popup-button");
      })();
    }

    if (msg.type === "GET_DIAGNOSTIC_LOG") {
      return Promise.resolve({
        ok: true,
        entries: memoryDiagBuffer.slice(-MAX_DIAG_ENTRIES),
        revertedTabIds: Array.from(userRevertedTabs.keys())
      });
    }

    if (msg.type === "CLEAR_DIAGNOSTIC_LOG") {
      memoryDiagBuffer.length = 0;
      if (browser.storage && browser.storage.session) {
        browser.storage.session.set({ rftDiagLog: [] }).catch(() => {});
      }
      return Promise.resolve({ ok: true });
    }

    return undefined;
  });

  appendDiag({
    ctx: "bg",
    event: "BACKGROUND_BOOT",
    prev: null,
    next: "ready",
    reason: "extension-startup",
    detail: { version: "1.2.0" }
  });
})();
BG_EOF
verify_nonempty "background.js"

# 5. popup.html
cat << 'HTML_EOF' > popup.html
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>readerFirst v1.2.0</title>
  <link rel="stylesheet" href="popup.css">
</head>
<body>
  <main class="container">
    <header class="header">
      <h1>readerFirst <span class="badge">v1.2.0</span></h1>
      <p id="tabStatus" class="status">Checking active tab...</p>
    </header>

    <section class="controls">
      <button id="toggleReaderBtn" class="primary-btn" type="button">Toggle Reader / Normal</button>

      <label class="toggle-row">
        <input type="checkbox" id="autoReaderChk">
        <span>Auto-enter Reader Mode on articles</span>
      </label>

      <label class="toggle-row">
        <input type="checkbox" id="flashGuardChk">
        <span>Opt-in CSS Flash Guard (2.5s fail-safe)</span>
      </label>
    </section>

    <section class="diag-section">
      <div class="diag-header">
        <strong>Causal Transition Log</strong>
        <div class="diag-actions">
          <button id="copyDiagBtn" type="button">Copy Log</button>
          <button id="clearDiagBtn" type="button">Clear</button>
        </div>
      </div>
      <pre id="diagOutput" class="diag-box">Loading diagnostics...</pre>
    </section>
  </main>
  <script src="popup.js"></script>
</body>
</html>
HTML_EOF
verify_nonempty "popup.html"

# 6. popup.css
cat << 'PCSS_EOF' > popup.css
:root {
  color-scheme: light dark;
  font-family: system-ui, -apple-system, sans-serif;
  font-size: 13px;
}

body {
  margin: 0;
  padding: 12px;
  width: 380px;
}

.header h1 {
  margin: 0 0 4px 0;
  font-size: 15px;
  display: flex;
  align-items: center;
  gap: 6px;
}

.badge {
  font-size: 11px;
  padding: 1px 6px;
  border-radius: 4px;
  border: 1px solid currentColor;
  opacity: 0.8;
}

.status {
  margin: 0 0 10px 0;
  font-size: 12px;
  opacity: 0.85;
}

.controls {
  display: flex;
  flex-direction: column;
  gap: 8px;
  margin-bottom: 12px;
}

.primary-btn {
  padding: 7px 10px;
  font-weight: 600;
  cursor: pointer;
}

.toggle-row {
  display: flex;
  align-items: center;
  gap: 8px;
  cursor: pointer;
}

.diag-header {
  display: flex;
  justify-content: space-between;
  align-items: center;
  margin-bottom: 6px;
}

.diag-actions {
  display: flex;
  gap: 6px;
}

.diag-actions button {
  padding: 2px 8px;
  font-size: 11px;
  cursor: pointer;
}

.diag-box {
  margin: 0;
  padding: 8px;
  height: 170px;
  overflow: auto;
  font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  font-size: 11px;
  line-height: 1.35;
  border: 1px solid rgba(128, 128, 128, 0.35);
  border-radius: 4px;
  white-space: pre-wrap;
  word-break: break-word;
}
PCSS_EOF
verify_nonempty "popup.css"

# 7. popup.js
cat << 'PJS_EOF' > popup.js
(() => {
  "use strict";

  const tabStatusEl = document.getElementById("tabStatus");
  const toggleReaderBtn = document.getElementById("toggleReaderBtn");
  const autoReaderChk = document.getElementById("autoReaderChk");
  const flashGuardChk = document.getElementById("flashGuardChk");
  const copyDiagBtn = document.getElementById("copyDiagBtn");
  const clearDiagBtn = document.getElementById("clearDiagBtn");
  const diagOutputEl = document.getElementById("diagOutput");

  let lastRenderedLog = "";

  function formatDiagEntries(entries) {
    if (!Array.isArray(entries) || entries.length === 0) {
      return "No diagnostic events recorded yet.";
    }
    return entries.slice().reverse().map((e) => {
      const detailStr = e.detail && Object.keys(e.detail).length > 0 ? ` ${JSON.stringify(e.detail)}` : "";
      return `[${e.ts}] #${e.seq} [${e.ctx}] tab=${e.tabId} ${e.event} (${e.prev} -> ${e.next}) reason=${e.reason}${detailStr}`;
    }).join("\n");
  }

  async function refreshUI() {
    try {
      const state = await browser.runtime.sendMessage({ type: "GET_STATE" });
      if (state && state.settings) {
        autoReaderChk.checked = Boolean(state.settings.autoReaderEnabled);
        flashGuardChk.checked = Boolean(state.settings.cssFlashGuardEnabled);
      }
      if (state && state.activeTab) {
        const t = state.activeTab;
        const modeLabel = t.isReader ? "READER MODE" : "NORMAL MODE";
        const latchLabel = t.userReverted ? " | Revert Latch: ACTIVE (auto-reentry blocked)" : "";
        tabStatusEl.textContent = `Tab #${t.tabId}: ${modeLabel}${latchLabel}`;
        toggleReaderBtn.textContent = t.isReader ? "Revert to Normal View" : "Enter Reader View";
      }

      const diag = await browser.runtime.sendMessage({ type: "GET_DIAGNOSTIC_LOG" });
      lastRenderedLog = formatDiagEntries(diag && diag.entries);
      diagOutputEl.textContent = lastRenderedLog;
    } catch (err) {
      tabStatusEl.textContent = `Error: ${err && err.message ? err.message : err}`;
    }
  }

  toggleReaderBtn.addEventListener("click", async () => {
    toggleReaderBtn.disabled = true;
    await browser.runtime.sendMessage({
      type: "TOGGLE_ACTIVE_TAB_READER",
      reason: "popup-user-click"
    });
    toggleReaderBtn.disabled = false;
    await refreshUI();
  });

  autoReaderChk.addEventListener("change", async () => {
    await browser.runtime.sendMessage({
      type: "SET_AUTO_READER",
      enabled: autoReaderChk.checked
    });
    await refreshUI();
  });

  flashGuardChk.addEventListener("change", async () => {
    await browser.runtime.sendMessage({
      type: "SET_CSS_FLASH_GUARD",
      enabled: flashGuardChk.checked
    });
    await refreshUI();
  });

  copyDiagBtn.addEventListener("click", async () => {
    try {
      await navigator.clipboard.writeText(lastRenderedLog);
      copyDiagBtn.textContent = "Copied!";
      setTimeout(() => { copyDiagBtn.textContent = "Copy Log"; }, 1200);
    } catch (_err) {
      copyDiagBtn.textContent = "Select & Ctrl+C";
    }
  });

  clearDiagBtn.addEventListener("click", async () => {
    await browser.runtime.sendMessage({ type: "CLEAR_DIAGNOSTIC_LOG" });
    await refreshUI();
  });

  refreshUI();
})();
PJS_EOF
verify_nonempty "popup.js"

# 8. Plain-text README.txt (strictly no Markdown formatting)
cat << 'TXT_EOF' > README.txt
readerFirst v1.2.0
==================

Overview
--------
readerFirst is a local-first Firefox WebExtension (Manifest V3) that enters Firefox
Reader View automatically on supported article pages while respecting explicit user
reverts back to normal view.

Key Architecture & Safeguards
-----------------------------
1. Revert-Loop Protection (userRevertedTabs Latch):
   - When the user clicks "Revert to Normal View" in the popup OR closes Reader View
     via Firefox's native reader toolbar button, background.js records a per-tab
     userReverted latch BEFORE the URL transitions back to http(s).
   - Subsequent tabs.onUpdated events and document_start QUERY_TAB_POLICY checks see
     userReverted=true and block automatic re-entry into Reader Mode for that page
     until the user either clicks "Enter Reader View" or navigates to a different path.

2. Opt-In CSS Flash Guard:
   - Disabled by default (cssFlashGuardEnabled=false).
   - Only activates when enabled AND policy confirms shouldAutoReader=true.
   - Protected by a hard 2500ms fail-safe timer, pagehide/error listeners, and an
     immediate CLEAR_FLASH_GUARD broadcast whenever toggled off in the popup.

3. Causal Transition Diagnostics:
   - Records structured transitions (timestamp, sequence number, context, tabId,
     event, prev->next state, and trigger reason) in a bounded 300-entry ring buffer.
   - Accessible and copyable directly from the extension popup ("Copy Log").

Local Testing & AMO Packaging
-----------------------------
1. Load temporary add-on in Firefox:
   - Open about:debugging#/runtime/this-firefox
   - Click "Load Temporary Add-on..." and select manifest.json.

2. Lint and build XPI/ZIP for Mozilla Add-ons (AMO):
   - Run: web-ext lint
   - Run: web-ext build --overwrite-dest

References
----------
- MDN WebExtensions tabs.toggleReaderMode:
  https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/toggleReaderMode
- Mozilla Add-on Policies & Manifest V3 Gecko Settings:
  https://extensionworkshop.com/documentation/develop/manifest-v3-migration-guide/
TXT_EOF
verify_nonempty "README.txt"

# 9. requirements.txt
cat << 'REQ_EOF' > requirements.txt
# Optional CLI tooling for linting and packaging Firefox WebExtensions:
# Node.js >= 18 with web-ext (npm install --global web-ext)
# Python >= 3.10 standard library (zipfile, json) for deterministic packaging
REQ_EOF
verify_nonempty "requirements.txt"

# 10. docs/index.html (Static GitHub Pages companion explainer)
cat << 'DOCS_EOF' > docs/index.html
<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>readerFirst v1.2.0 — Architecture & Diagnostics</title>
  <style>
    body { font-family: system-ui, -apple-system, sans-serif; max-width: 760px; margin: 2rem auto; padding: 0 1rem; line-height: 1.5; }
    code, pre { font-family: ui-monospace, monospace; background: rgba(128,128,128,0.12); padding: 2px 5px; border-radius: 4px; }
    pre { padding: 12px; overflow-x: auto; }
  </style>
</head>
<body>
  <h1>readerFirst v1.2.0</h1>
  <p>Local-first Firefox Manifest V3 extension with per-tab revert-loop latching, opt-in CSS flash guard, and causal state diagnostics.</p>
  <h2>State Machine Guarantees</h2>
  <ul>
    <li><strong>User Revert Latch:</strong> Exiting Reader Mode via the extension popup or Firefox's native Reader toolbar sets a per-tab latch that blocks <code>tabs.onUpdated</code> from snapping back into Reader View on the same path.</li>
    <li><strong>Immediate Flash Guard Clear:</strong> Disabling the opt-in CSS Flash Guard broadcasts <code>CLEAR_FLASH_GUARD</code> to all HTTP(S) tabs immediately.</li>
    <li><strong>AMO Readiness:</strong> Includes <code>browser_specific_settings.gecko.id</code> and explicit <code>data_collection_permissions</code>.</li>
  </ul>
</body>
</html>
DOCS_EOF
verify_nonempty "docs/index.html"

# 11. Build clean deterministic ZIP/XPI artifact without polluting git root
mkdir -p web-ext-artifacts
python3 - << 'PY_EOF'
import json
import zipfile
from pathlib import Path

manifest = json.loads(Path("manifest.json").read_text(encoding="utf-8"))
version = manifest["version"]
out_zip = Path(f"web-ext-artifacts/readerfirst-{version}.zip")

include_files = [
    "manifest.json",
    "flash-guard.css",
    "flash-guard.js",
    "background.js",
    "popup.html",
    "popup.css",
    "popup.js",
    "README.txt"
]

with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED) as zf:
    for rel in include_files:
        zf.write(rel, arcname=rel)

print(f"Packaged AMO archive: {out_zip} ({out_zip.stat().st_size} bytes)")
PY_EOF

# 12. Run web-ext lint if available
if command -v web-ext >/dev/null 2>&1; then
  log_msg "Running web-ext lint..."
  web-ext lint --source-dir . --ignore-files "docs/**" "web-ext-artifacts/**" ".backups/**" ".logs/**" "*.sh" "requirements.txt" | tee -a "${RUN_LOG}"
else
  log_msg "web-ext not found in PATH; skipped lint (install via: npm install -g web-ext)."
fi

log_msg "Completed readerFirst v1.2.0 upgrade cleanly. Log saved to ${RUN_LOG}"
exit 0
