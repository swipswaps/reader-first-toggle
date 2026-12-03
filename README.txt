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
