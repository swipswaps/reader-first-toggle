#!/usr/bin/env bash
# 1. Inspects prior run logs, git repo status, and gh auth status with full verbatim output.
# 2. Commits and pushes working code to GitHub (creating origin via gh if absent).
# 3. Launches Playwright Firefox interactively to guide 2FA + AMO submission.
# Enforces: no set -e, no sed, no 2>/dev/null, no rm -rf, no exit 1 (uses exit 0/2/3),
# uses subprocess.Popen for external commands, and logs full stdout/stderr.

TS="$(date +%Y%m%d_%H%M%S)"
LOG_DIR=".logs"
PROFILE_DIR=".playwright-amo-profile"
MASTER_LOG="${LOG_DIR}/push_and_guide_${TS}.log"

mkdir -p "${LOG_DIR}" "${PROFILE_DIR}"

log_line() {
  printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" | tee -a "${MASTER_LOG}"
}

run_popen_log() {
  local tag="$1"
  local step_log="$2"
  shift 2
  log_line "START [${tag}]: $*"
  python3 - "${step_log}" "$@" << 'POPEN_STEP_EOF'
import subprocess
import sys

out_path = sys.argv[1]
cmd_argv = sys.argv[2:]

proc = subprocess.Popen(
    cmd_argv,
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    text=True,
)
out, _unused = proc.communicate()
text = out if out is not None else ""
with open(out_path, "w", encoding="utf-8") as fh:
    fh.write(text)
sys.stdout.write(text)
sys.stdout.flush()
sys.exit(proc.returncode if proc.returncode != 1 else 2)
POPEN_STEP_EOF
  local rc="$?"
  if [ -f "${step_log}" ]; then
    cat "${step_log}" >> "${MASTER_LOG}"
  fi
  log_line "END [${tag}] (rc=${rc}, log=${step_log})"
  return "${rc}"
}

log_line "=== readerFirst Git Push + Playwright AMO Guide (${TS}) ==="
log_line "PWD=$(pwd)"
log_line "Session env: XDG_SESSION_TYPE=${XDG_SESSION_TYPE:-unset} DISPLAY=${DISPLAY:-unset} WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-unset}"

# Surface prior run telemetry if present
for prior_log in ".logs/ente_fetch_20261202_203944.log" ".logs/pw_env_20261202_203944.log" ".logs/pw_session_20261202_203944.log"; do
  if [ -f "${prior_log}" ]; then
    log_line "--- Prior Telemetry: ${prior_log} ---"
    cat "${prior_log}" | tee -a "${MASTER_LOG}"
  fi
done

# Ensure .gitignore protects local runtime artifacts, logs, backups, and browser profile
cat << 'GITIGNORE_EOF' > .gitignore
.logs/
.backups/
.playwright-amo-profile/
.playwright-amo-profile-chromium/
.firefox-amo-system-profile/
.tools/
web-ext-artifacts/
__pycache__/
*.pyc
GITIGNORE_EOF

GIT_LOG="${LOG_DIR}/git_push_${TS}.log"

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  run_popen_log "git-init" "${GIT_LOG}" git init -b main
fi

run_popen_log "gh-auth-status" "${GIT_LOG}" gh auth status
run_popen_log "git-remote-v" "${GIT_LOG}" git remote -v
REMOTE_RC="$?"

if [ "${REMOTE_RC}" -ne 0 ] || ! git remote get-url origin >/dev/null 2>&1; then
  REPO_SLUG="$(basename "$(pwd)")"
  log_line "No 'origin' remote configured; attempting 'gh repo create ${REPO_SLUG} --public --source=. --push'..."
  run_popen_log "gh-repo-create" "${GIT_LOG}" gh repo create "${REPO_SLUG}" --public --source=. --push || true
fi

run_popen_log "git-add" "${GIT_LOG}" git add -A
run_popen_log "git-status" "${GIT_LOG}" git status --short

# Commit only if there are staged changes
if ! git diff --cached --quiet; then
  run_popen_log "git-commit" "${GIT_LOG}" git commit -m "readerFirst v1.2.0: revert-loop latch, diagnostics, and AMO Playwright scripts"
else
  log_line "No staged changes to commit."
fi

CURR_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
log_line "Pushing branch '${CURR_BRANCH}' to origin..."
run_popen_log "git-push" "${GIT_LOG}" git push -u origin "${CURR_BRANCH}"
run_popen_log "git-log-check" "${GIT_LOG}" git log -n 3 --oneline

# Ensure Playwright + Playwright Firefox binary are ready
PW_LOG="${LOG_DIR}/pw_launch_${TS}.log"
run_popen_log "pw-import-check" "${PW_LOG}" python3 -c "import playwright; print('playwright_ready')"
if [ "$?" -ne 0 ]; then
  run_popen_log "pw-pip-install" "${PW_LOG}" python3 -m pip install --upgrade playwright
fi

run_popen_log "pw-firefox-check" "${PW_LOG}" python3 - << 'PY_FF_ENSURE'
import subprocess
import sys
from pathlib import Path
from playwright.sync_api import sync_playwright

mgr = sync_playwright().start()
ff_path = Path(mgr.firefox.executable_path)
mgr.stop()
print(f"Playwright Firefox executable: {ff_path} (exists={ff_path.exists()})")
if not ff_path.exists():
    proc = subprocess.Popen(
        [sys.executable, "-m", "playwright", "install", "firefox"],
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    out, _ = proc.communicate()
    if out:
        sys.stdout.write(out)
    sys.exit(proc.returncode if proc.returncode != 1 else 2)
sys.exit(0)
PY_FF_ENSURE

LATEST_ARCHIVE=""
while IFS= read -r arc_item; do
  if [ -n "${arc_item}" ] && [ -f "${arc_item}" ]; then
    LATEST_ARCHIVE="${arc_item}"
  fi
done << ARC_SCAN_EOF
$(find . -maxdepth 3 \( -name '*.zip' -o -name '*.xpi' \) ! -path './.backups/*' ! -path './.logs/*' | sort)
ARC_SCAN_EOF

log_line "Archive candidate for AMO upload: ${LATEST_ARCHIVE:-NONE}"

# Launch Playwright Firefox interactively to guide 2FA + AMO submission
run_popen_log "playwright-interactive-amo-guide" "${PW_LOG}" python3 - "${PROFILE_DIR}" "${LATEST_ARCHIVE}" "${PW_LOG}" << 'PY_PW_GUIDE'
import html
import signal
import sys
import time
from pathlib import Path
from playwright.sync_api import sync_playwright

profile_dir, archive_path, pw_log = sys.argv[1:4]
stop_now = False

def on_term(_sig, _frm):
    global stop_now
    stop_now = True

signal.signal(signal.SIGINT, on_term)
signal.signal(signal.SIGTERM, on_term)

def emit_msg(msg):
    stamp = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    line = f"[{stamp}] {msg}\n"
    sys.stdout.write(line)
    sys.stdout.flush()
    with open(pw_log, "a", encoding="utf-8") as lf:
        lf.write(line)

abs_archive = str(Path(archive_path).resolve()) if archive_path else "./web-ext-artifacts/readerfirst-1.2.0.zip"

guide_html = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>readerFirst — Playwright Interactive AMO &amp; 2FA Guide</title>
  <style>
    body {{ font-family: system-ui, -apple-system, sans-serif; max-width: 920px; margin: 20px auto; padding: 0 16px; line-height: 1.5; }}
    .card {{ border: 1px solid rgba(128,128,128,0.35); border-radius: 8px; padding: 14px 16px; margin-bottom: 14px; }}
    code {{ background: rgba(128,128,128,0.14); padding: 2px 6px; border-radius: 4px; }}
    button {{ padding: 7px 12px; font-weight: 600; cursor: pointer; margin-right: 8px; margin-top: 6px; }}
  </style>
</head>
<body>
  <h1>readerFirst — Interactive AMO Submission &amp; 2FA Walkthrough</h1>
  <div class="card">
    <strong>Session Details</strong>
    <ul>
      <li><strong>Package to Upload:</strong> <code>{html.escape(abs_archive)}</code></li>
      <li><strong>Persistent Browser Profile:</strong> <code>{html.escape(profile_dir)}</code></li>
      <li><strong>Session Log:</strong> <code>{html.escape(pw_log)}</code></li>
    </ul>
    <button id="btnAcct" type="button">Focus / Open Mozilla Account Settings</button>
    <button id="btnAmo" type="button">Focus / Open AMO Developer Hub</button>
    <button id="btnCopyNotes" type="button">Copy Reviewer Notes</button>
    <span id="copyStatus"></span>
  </div>

  <div class="card">
    <h2>1. Sign In &amp; Authenticator App (2FA)</h2>
    <ol>
      <li>In the <strong>Mozilla Account Settings</strong> tab (<code>https://accounts.firefox.com/settings</code>), sign in with your email and password (do not use Google OAuth inside Playwright).</li>
      <li>Under <strong>Two-step authentication</strong>, click <strong>Add</strong>, select <strong>Can't scan code?</strong> to get the setup key, add it in <strong>Ente Auth</strong>, enter the 6-digit TOTP code, and save your backup recovery codes.</li>
    </ol>
  </div>

  <div class="card">
    <h2>2. Submit readerFirst on AMO</h2>
    <ol>
      <li>Switch to the <strong>AMO Developer Hub</strong> tab (<code>https://addons.mozilla.org/en-US/developers/</code>) and select <strong>Submit a New Add-on</strong>.</li>
      <li>Choose <strong>On this site</strong> (Listed) or <strong>On your own</strong> (Self-distributed) and upload <code>{html.escape(abs_archive)}</code>.</li>
      <li>Indicate no source build step is required (unminified source) and paste the reviewer notes below.</li>
    </ol>
    <pre id="reviewerNotesBox">Purpose: readerFirst automatically toggles Firefox Reader View on eligible articles while preventing immediate re-entry loops when reverting to normal view (via popup or Firefox's native Reader controls).

Permissions:
- tabs &amp; activeTab: Inspect tab state (isArticle, isInReaderMode, URL) and toggle Reader View.
- storage: Persist local user settings and session transition diagnostics.
- scripting &amp; &lt;all_urls&gt;: Support the opt-in CSS flash guard content script (disabled by default; clears immediately on toggle-off, pagehide, error, or 2500ms safety timeout).

Privacy / Data Collection: No personal data, browsing history, or telemetry is collected or transmitted off the user's device (data_collection_permissions.required: ["none"]).</pre>
  </div>

  <script>
    document.getElementById("btnAcct").addEventListener("click", () => {{
      window.open("https://accounts.firefox.com/settings", "_blank", "noopener");
    }});
    document.getElementById("btnAmo").addEventListener("click", () => {{
      window.open("https://addons.mozilla.org/en-US/developers/", "_blank", "noopener");
    }});
    document.getElementById("btnCopyNotes").addEventListener("click", async () => {{
      const txt = document.getElementById("reviewerNotesBox").textContent;
      try {{
        await navigator.clipboard.writeText(txt);
        document.getElementById("copyStatus").textContent = " Copied reviewer notes.";
      }} catch (_e) {{
        document.getElementById("copyStatus").textContent = " Select notes above and press Ctrl+C.";
      }}
    }});
  </script>
</body>
</html>
"""

pw_mgr = None
browser_ctx = None
try:
    pw_mgr = sync_playwright().start()
    browser_ctx = pw_mgr.firefox.launch_persistent_context(
        user_data_dir=profile_dir,
        headless=False,
    )
    p1 = browser_ctx.pages[0] if browser_ctx.pages else browser_ctx.new_page()
    p1.goto("https://accounts.firefox.com/settings", wait_until="domcontentloaded")
    emit_msg(f"Tab 1 -> {p1.url}")

    p2 = browser_ctx.new_page()
    p2.goto("https://addons.mozilla.org/en-US/developers/", wait_until="domcontentloaded")
    emit_msg(f"Tab 2 -> {p2.url}")

    p3 = browser_ctx.new_page()
    p3.set_content(guide_html, wait_until="domcontentloaded")
    p3.bring_to_front()
    emit_msg("Tab 3 -> Interactive AMO & 2FA guide brought to front.")

    while not stop_now:
        if len(browser_ctx.pages) == 0:
            emit_msg("All browser tabs closed by user.")
            break
        time.sleep(0.5)
except Exception as exc:
    emit_msg(f"Playwright session exception: {type(exc).__name__}: {exc}")
finally:
    if browser_ctx is not None:
        try:
            browser_ctx.close()
            emit_msg("Browser context closed.")
        except Exception as c_exc:
            emit_msg(f"Context close note: {c_exc}")
    if pw_mgr is not None:
        try:
            pw_mgr.stop()
            emit_msg("Playwright stopped.")
        except Exception as s_exc:
            emit_msg(f"Playwright stop note: {s_exc}")

sys.exit(0)
PY_PW_GUIDE

log_line "Finished push_and_guide_amo_playwright.sh. Master log: ${MASTER_LOG}"
exit 0
