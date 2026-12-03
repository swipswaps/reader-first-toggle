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
