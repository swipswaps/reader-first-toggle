#!/usr/bin/env bash
# Self-managing interactive Playwright launcher for Mozilla Add-ons (AMO) steps (v5):
# - Fixes sys import in Playwright Firefox executable check
# - Transparently manages/reports clipboard tools (xclip/xsel on X11, wl-copy on Wayland)
# - Handles Ctrl+C / TargetClosedError cleanly without asyncio traceback noise
# - Enforces: no set -e, no sed, no 2>/dev/null, no rm -rf, no exit 1 (uses exit 0/2/3),
#   uses subprocess.Popen for probes/installers/clipboard, and logs errors explicitly.

TS="$(date +%Y%m%d_%H%M%S)"
LOG_DIR=".logs"
PROFILE_DIR=".playwright-amo-profile"
RUN_LOG="${LOG_DIR}/amo_playwright_v5_${TS}.log"

mkdir -p "${LOG_DIR}" "${PROFILE_DIR}"

log_msg() {
  printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" | tee -a "${RUN_LOG}"
}

run_cmd_logged() {
  local label="$1"
  local cmd_str="$2"
  local tmp_out="${LOG_DIR}/cmd_${TS}_$$.out"
  log_msg "Running [${label}]: ${cmd_str}"
  python3 - "${cmd_str}" "${tmp_out}" << 'CMD_EOF'
import subprocess
import sys

cmd_str, out_path = sys.argv[1], sys.argv[2]
proc = subprocess.Popen(
    ["/bin/sh", "-c", cmd_str],
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    text=True,
)
out, _err = proc.communicate()
with open(out_path, "w", encoding="utf-8") as fh:
    fh.write(out or "")
sys.stdout.write(out or "")
sys.exit(proc.returncode if proc.returncode in (0, 2, 3) else 2)
CMD_EOF
  local rc="$?"
  if [ -f "${tmp_out}" ]; then
    cat "${tmp_out}" >> "${RUN_LOG}"
    rm -f "${tmp_out}"
  fi
  log_msg "[${label}] finished with exit code ${rc}"
  return "${rc}"
}

log_msg "=== readerFirst Playwright AMO Interactive Session v5 (${TS}) ==="
log_msg "Working directory: $(pwd)"
log_msg "Display env: XDG_SESSION_TYPE=${XDG_SESSION_TYPE:-unset} DISPLAY=${DISPLAY:-unset} WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-unset} XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-unset}"

for req_file in "manifest.json" "README.txt" "requirements.txt"; do
  if [ -f "${req_file}" ]; then
    log_msg "Found ${req_file} ($(wc -c < "${req_file}") bytes)"
  else
    log_msg "WARNING: ${req_file} is missing in $(pwd)"
  fi
done

if [ ! -f "manifest.json" ]; then
  log_msg "ERROR: manifest.json is required before AMO submission."
  exit 2
fi

# 1. Auto-ensure Python Playwright module
if ! run_cmd_logged "check-playwright-py" 'python3 -c "import playwright; print(\"playwright_py_ok\")"'; then
  log_msg "Installing Python playwright package automatically..."
  if ! run_cmd_logged "install-playwright-py" 'python3 -m pip install --upgrade playwright'; then
    log_msg "ERROR: Failed to install Python playwright package."
    exit 2
  fi
fi

# 2. Auto-ensure Playwright Firefox browser binary is installed (with sys imported)
if ! run_cmd_logged "check-pw-firefox" 'python3 -c "import sys; from pathlib import Path; from playwright.sync_api import sync_playwright; p = sync_playwright().start(); exe = Path(p.firefox.executable_path); p.stop(); print(exe); sys.exit(0 if exe.exists() else 2)"'; then
  log_msg "Playwright Firefox executable missing; running automatic 'playwright install firefox'..."
  if ! run_cmd_logged "install-pw-firefox" 'python3 -m playwright install firefox'; then
    log_msg "WARNING: 'playwright install firefox' returned non-zero; trying install-deps firefox..."
    run_cmd_logged "install-pw-firefox-deps" 'python3 -m playwright install-deps firefox' || true
  fi
fi

# 3. Transparently check/attempt xclip on X11 when DISPLAY or XDG_SESSION_TYPE=x11 is set
if [ -n "${DISPLAY:-}" ] || [ "${XDG_SESSION_TYPE:-}" = "x11" ]; then
  if command -v xclip >/dev/null 2>&1; then
    log_msg "X11 clipboard tool available: $(command -v xclip)"
  else
    log_msg "xclip not found on X11; attempting install via dnf (may require privileges)..."
    if command -v dnf >/dev/null 2>&1; then
      run_cmd_logged "install-xclip" 'dnf install -y xclip' || true
    else
      log_msg "dnf not available; will transparently fall back to helper tab copy / text selection."
    fi
  fi
fi

# 4. Locate latest packet & archive cleanly
LATEST_PACKET=""
for candidate in $(ls -1t "${LOG_DIR}"/amo_submission_packet_*.txt 2>&1); do
  if [ -f "${candidate}" ]; then
    LATEST_PACKET="${candidate}"
    break
  fi
done

LATEST_ARCHIVE=""
while IFS= read -r arc_line; do
  if [ -n "${arc_line}" ] && [ -f "${arc_line}" ]; then
    LATEST_ARCHIVE="${arc_line}"
  fi
done << ARC_FIND_EOF
$(find . -maxdepth 3 \( -name '*.zip' -o -name '*.xpi' \) ! -path './.backups/*' ! -path './.logs/*' 2>&1 | sort)
ARC_FIND_EOF

log_msg "Latest submission packet: ${LATEST_PACKET:-NONE}"
log_msg "Latest archive candidate: ${LATEST_ARCHIVE:-NONE}"

LINT_SUMMARY_FILE="${LOG_DIR}/lint_quick_${TS}.txt"
if command -v web-ext >/dev/null 2>&1; then
  if [ -n "${LATEST_ARCHIVE}" ] && [ -f "${LATEST_ARCHIVE}" ]; then
    run_cmd_logged "web-ext-lint-archive" "web-ext lint \"${LATEST_ARCHIVE}\"" > "${LINT_SUMMARY_FILE}" 2>&1 || true
  else
    run_cmd_logged "web-ext-lint-dir" 'web-ext lint --source-dir . --ignore-files ".backups/**" ".logs/**" "docs/**" "web-ext-artifacts/**" "*.sh" "requirements.txt"' > "${LINT_SUMMARY_FILE}" 2>&1 || true
  fi
elif command -v npx >/dev/null 2>&1; then
  run_cmd_logged "npx-web-ext-ver" 'npx --no-install web-ext --version' > "${LINT_SUMMARY_FILE}" 2>&1 || true
else
  printf 'web-ext not found in PATH.\n' > "${LINT_SUMMARY_FILE}"
fi
log_msg "Lint/tooling summary written to ${LINT_SUMMARY_FILE}"

# 5. Launch interactive Playwright session with clean Ctrl+C / TargetClosedError handling
python3 - "${PROFILE_DIR}" "${LATEST_PACKET}" "${LATEST_ARCHIVE}" "${LINT_SUMMARY_FILE}" "${RUN_LOG}" << 'PY_EOF'
import html
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path
from playwright.sync_api import sync_playwright

profile_dir, packet_path, archive_path, lint_path, run_log = sys.argv[1:6]
stop_requested = False

def handle_sig(_signum, _frame):
    global stop_requested
    stop_requested = True

signal.signal(signal.SIGINT, handle_sig)
signal.signal(signal.SIGTERM, handle_sig)

def log_py(msg: str) -> None:
    line = f"[{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}] {msg}\n"
    try:
        sys.stdout.write(line)
        sys.stdout.flush()
    except Exception:
        pass
    try:
        with open(run_log, "a", encoding="utf-8") as lf:
            lf.write(line)
    except Exception:
        pass

def check_display_env() -> dict:
    return {
        "session_type": os.environ.get("XDG_SESSION_TYPE", "unknown"),
        "has_display": bool(os.environ.get("DISPLAY")),
        "has_wayland": bool(os.environ.get("WAYLAND_DISPLAY")),
    }

def set_clipboard_transparent(text: str, disp: dict) -> str:
    cmds = []
    if disp["has_display"] or disp["session_type"] == "x11":
        cmds.append(["xclip", "-selection", "clipboard", "-i"])
        cmds.append(["xsel", "--clipboard", "--input"])
    if disp["has_wayland"] or disp["session_type"] == "wayland":
        cmds.append(["wl-copy"])

    reasons = []
    for cmd in cmds:
        try:
            proc = subprocess.Popen(
                cmd,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                start_new_session=True,
            )
            try:
                _out, err = proc.communicate(input=text, timeout=1.0)
                if proc.returncode == 0:
                    return f"OK: set clipboard via {cmd[0]}"
                msg = f"{cmd[0]} exited {proc.returncode}: {(err or '').strip()}"
                log_py(f"Clipboard notice: {msg}")
                reasons.append(msg)
            except subprocess.TimeoutExpired:
                if proc.poll() is None:
                    return f"OK: clipboard daemon serving via {cmd[0]} (pid={proc.pid})"
                msg = f"{cmd[0]} timed out and exited"
                log_py(f"Clipboard notice: {msg}")
                reasons.append(msg)
        except FileNotFoundError:
            msg = f"{cmd[0]} not installed"
            log_py(f"Clipboard notice: {msg}")
            reasons.append(msg)
        except Exception as exc:
            msg = f"{cmd[0]} failed: {exc}"
            log_py(f"Clipboard notice: {msg}")
            reasons.append(msg)

    detail = "; ".join(reasons) if reasons else "no clipboard backend matched"
    return f"FALLBACK ({detail}): use the Copy button in the helper tab or select text directly."

disp_info = check_display_env()
log_py(f"Display environment: {json.dumps(disp_info)}")

manifest_summary = ""
try:
    mdata = json.loads(Path("manifest.json").read_text(encoding="utf-8"))
    gecko = mdata.get("browser_specific_settings", {}).get("gecko", {})
    manifest_summary = json.dumps({
        "name": mdata.get("name"),
        "version": mdata.get("version"),
        "manifest_version": mdata.get("manifest_version"),
        "gecko_id": gecko.get("id"),
        "strict_min_version": gecko.get("strict_min_version"),
        "data_collection_permissions": gecko.get("data_collection_permissions"),
        "permissions": mdata.get("permissions"),
    }, indent=2)
except Exception as exc:
    manifest_summary = f"Failed to parse manifest.json: {exc}"
    log_py(manifest_summary)

packet_text = (
    Path(packet_path).read_text(encoding="utf-8", errors="replace")
    if packet_path and Path(packet_path).is_file()
    else (
        "readerFirst AMO Submission & Reviewer Notes\n"
        "- Purpose: Automatically toggles Firefox Reader View on eligible articles while preventing "
        "immediate re-entry loops when reverting to normal view.\n"
        "- Permissions: tabs & activeTab inspect article/reader state and toggle Reader View; "
        "storage persists local settings; scripting & <all_urls> support the opt-in CSS flash guard.\n"
        "- Data collection: None (data_collection_permissions.required: [\"none\"]).\n"
    )
)
lint_text = (
    Path(lint_path).read_text(encoding="utf-8", errors="replace")
    if lint_path and Path(lint_path).is_file()
    else "No lint output recorded."
)

clip_status = set_clipboard_transparent(packet_text, disp_info)
log_py(f"Clipboard status: {clip_status}")

helper_html = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>readerFirst — AMO Interactive Control & Reviewer Helper</title>
  <style>
    body {{ font-family: system-ui, -apple-system, sans-serif; max-width: 920px; margin: 20px auto; padding: 0 16px; line-height: 1.45; }}
    .bar {{ display: flex; flex-wrap: wrap; gap: 8px; margin: 12px 0; }}
    button {{ padding: 8px 12px; font-weight: 600; cursor: pointer; }}
    .meta {{ background: rgba(128,128,128,0.10); padding: 10px 12px; border-radius: 6px; margin-bottom: 12px; }}
    pre {{ background: rgba(128,128,128,0.12); padding: 12px; border-radius: 6px; white-space: pre-wrap; word-break: break-word; max-height: 240px; overflow: auto; }}
  </style>
</head>
<body>
  <h1>readerFirst AMO Interactive Helper</h1>
  <div class="meta">
    <div><strong>Session / Display:</strong> <code>{html.escape(json.dumps(disp_info))}</code></div>
    <div><strong>Clipboard Pre-Load:</strong> <code>{html.escape(clip_status)}</code></div>
    <div><strong>Archive Candidate:</strong> <code>{html.escape(archive_path or "NONE FOUND")}</code></div>
    <div><strong>Submission Packet:</strong> <code>{html.escape(packet_path or "NONE FOUND (built-in notes loaded)")}</code></div>
    <div><strong>Persistent Profile:</strong> <code>{html.escape(profile_dir)}</code></div>
  </div>

  <div class="bar">
    <button id="copyNotesBtn" type="button">Copy Reviewer Notes</button>
    <button id="copyArchivePathBtn" type="button">Copy Archive Path</button>
    <button id="openSubmitBtn" type="button">Open AMO Submit Page</button>
    <button id="openDevHubBtn" type="button">Open AMO Developer Hub</button>
  </div>
  <div id="statusMsg">Ready. Switch to the AMO tab to sign in, upload your package, or reply to reviewers.</div>

  <h2>Manifest Summary</h2>
  <pre id="manifestBox">{html.escape(manifest_summary)}</pre>

  <h2>Lint / Tooling Check</h2>
  <pre id="lintBox">{html.escape(lint_text)}</pre>

  <h2>Submission Packet & Reviewer Notes</h2>
  <pre id="packetBox">{html.escape(packet_text)}</pre>

  <script>
    const statusEl = document.getElementById("statusMsg");
    async function copyText(val, label) {{
      try {{
        await navigator.clipboard.writeText(val);
        statusEl.textContent = label + " copied to clipboard.";
      }} catch (err) {{
        statusEl.textContent = "Clipboard fallback (" + (err && err.message ? err.message : err) + ") — select text in box below.";
      }}
    }}
    document.getElementById("copyNotesBtn").addEventListener("click", () => {{
      copyText(document.getElementById("packetBox").textContent, "Reviewer notes");
    }});
    document.getElementById("copyArchivePathBtn").addEventListener("click", () => {{
      copyText({json.dumps(archive_path or "")}, "Archive path");
    }});
    document.getElementById("openSubmitBtn").addEventListener("click", () => {{
      window.open("https://addons.mozilla.org/en-US/developers/addon/submit/distribution", "_blank", "noopener");
      statusEl.textContent = "Opened AMO distribution/submission tab.";
    }});
    document.getElementById("openDevHubBtn").addEventListener("click", () => {{
      window.open("https://addons.mozilla.org/en-US/developers/", "_blank", "noopener");
      statusEl.textContent = "Opened AMO Developer Hub tab.";
    }});
  </script>
</body>
</html>
"""

pw_mgr = None
context = None
try:
    pw_mgr = sync_playwright().start()
    try:
        context = pw_mgr.firefox.launch_persistent_context(
            user_data_dir=profile_dir,
            headless=False,
        )
        log_py("Launched visible Playwright Firefox persistent context.")
    except Exception as ff_exc:
        log_py(f"Firefox persistent launch failed ({ff_exc}); launching Chromium persistent context.")
        context = pw_mgr.chromium.launch_persistent_context(
            user_data_dir=profile_dir + "-chromium",
            headless=False,
        )
        log_py("Launched visible Playwright Chromium persistent context.")

    amo_page = context.pages[0] if context.pages else context.new_page()
    amo_page.goto("https://addons.mozilla.org/en-US/developers/", wait_until="domcontentloaded")
    log_py(f"Navigated primary tab to {amo_page.url}")

    helper_page = context.new_page()
    helper_page.set_content(helper_html, wait_until="domcontentloaded")
    amo_page.bring_to_front()
    log_py("Browser ready for interactive login, upload, and reviewer replies. Close window or Ctrl+C to finish.")

    while not stop_requested:
        try:
            if not context.pages:
                log_py("All browser tabs closed.")
                break
        except Exception:
            break
        time.sleep(0.5)
except Exception as exc:
    log_py(f"Session notice during teardown: {exc}")
finally:
    if context is not None:
        try:
            context.close()
            log_py("Browser context closed.")
        except Exception:
            pass
    if pw_mgr is not None:
        try:
            pw_mgr.stop()
            log_py("Playwright runtime stopped.")
        except Exception:
            pass
PY_EOF

log_msg "Session finished. Full log at ${RUN_LOG}"
exit 0
