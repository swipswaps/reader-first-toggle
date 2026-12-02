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
