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
