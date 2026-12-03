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
