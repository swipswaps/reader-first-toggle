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
