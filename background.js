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
