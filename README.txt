READER FIRST TOGGLE - FIREFOX MANIFEST V3 ADD-ON

1. HOW WE GOT HERE
About:config alone does not auto-enter Reader View on navigation. Firefox
WebExtensions expose tabs.Tab.isArticle, tabs.Tab.isInReaderMode, and
tabs.toggleReaderMode(), whereas Chromium lacks a public
chrome.tabs.toggleReaderMode() method and requires DOM extraction/restoration
for a comparable reader mode.

2. WHERE WE ARE
The repository provides manifest.json, background.js, popup.html, popup.css,
popup.js, README.txt, requirements.txt, docs/index.html,
.github/workflows/pages.yml, and deploy_reader_first_full.sh with run_cmd_logged
output capture into LOG_FILE, explicit exit codes (0, 2, 3), gh api Pages
status polling, and xdg-open launch.

3. HOW TO USE
- Efficiency: Evaluates local state and tab booleans before calling
  tabs.toggleReaderMode(), handling both tabs.onUpdated and tabs.onActivated.
- Efficacy: Press Alt+Shift+R (Ctrl+Shift+R on macOS) to toggle between
  Reader View and normal view; reverting to normal view stays sticky per URL
  until navigating to a new URL.
- UX: Click the toolbar action to inspect tab eligibility/reader/override
  state, toggle auto-reader, toggle now, or clear a sticky override.
- Security: Uses minimal permissions (storage, tabs), local-only state, zero
  eval or remote code execution, logs command output to LOG_FILE without
  /dev/null redirects, and backs up colliding files before overwriting.

4. VERIFIED REFERENCES
- https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/toggleReaderMode
- https://developer.mozilla.org/en-US/docs/Mozilla/Add-ons/WebExtensions/API/tabs/Tab
- https://docs.github.com/en/rest/pages/pages#get-a-github-pages-site
- https://docs.github.com/en/pages/getting-started-with-pages/configuring-a-publishing-source-for-your-github-pages-site
- https://cli.github.com/manual/gh_repo_create
- https://cli.github.com/manual/gh_api
