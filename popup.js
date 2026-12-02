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
