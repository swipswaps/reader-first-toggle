#!/usr/bin/env bash
# Upgraded interactive Playwright launcher for Mozilla Add-ons (AMO) steps (v3):
# - Scripted display/session checks (X11 vs Wayland, DISPLAY, XDG_SESSION_TYPE)
# - Clean lookup of latest submission packet & .zip/.xpi archive (no ls stderr in var)
# - Clean KeyboardInterrupt handling around sync_playwright() context
# - Enforces: no set -e, no sed, no 2>/dev/null, no rm -rf, no exit 1 (uses exit 0/2/3),
#   uses subprocess.Popen for probes/clipboard, and logs errors explicitly.

TS="$(date +%Y%m%d_%H%M%S)"
LOG_DIR=".logs"
PROFILE_DIR=".playwright-amo-profile"
RUN_LOG="${LOG_DIR}/amo_playwright_v3_${TS}.log"

mkdir -p "${LOG_DIR}" "${PROFILE_DIR}"

log_msg() {
  printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" | tee -a "${RUN_LOG}"
}

run_probe() {
  python3 - "$1" << 'PROBE_EOF'
import subprocess
import sys

cmd_str = sys.argv[1]
proc = subprocess.Popen(
    ["/bin/sh", "-c", cmd_str],
    stdout=subprocess.PIPE,
    stderr=subprocess.PIPE,
    text=True,
)
out, err = proc.communicate()
if out:
    sys.stdout.write(out)
if err:
    sys.stderr.write(err)
sys.exit(proc.returncode if proc.returncode in (0, 2, 3) else 2)
PROBE_EOF
}

log_msg "=== readerFirst Playwright AMO Interactive Session v3 (${TS}) ==="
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

PW_CHECK_OUT="${LOG_DIR}/pw_check_${TS}.txt"
run_probe 'python3 -c "import playwright; print(\"playwright_ok\")"' > "${PW_CHECK_OUT}" 2>&1
PW_RC="$?"
cat "${PW_CHECK_OUT}" | tee -a "${RUN_LOG}"
if [ "${PW_RC}" -ne 0 ]; then
  log_msg "ERROR: Playwright Python package not available (exit ${PW_RC}). Install with: pip install playwright && playwright install firefox"
  exit 2
fi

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
    run_probe "web-ext lint \"${LATEST_ARCHIVE}\"" > "${LINT_SUMMARY_FILE}" 2>&1
  else
    run_probe 'web-ext lint --source-dir . --ignore-files ".backups/**" ".logs/**" "docs/**" "web-ext-artifacts/**" "*.sh" "requirements.txt"' > "${LINT_SUMMARY_FILE}" 2>&1
  fi
elif command -v npx >/dev/null 2>&1; then
  run_probe 'npx --no-install web-ext --version' > "${LINT_SUMMARY_FILE}" 2>&1
else
  printf 'web-ext not found in PATH.\n' > "${LINT_SUMMARY_FILE}"
fi
log_msg "Lint/tooling check recorded in ${LINT_SUMMARY_FILE}"

python3 - "${PROFILE_DIR}" "${LATEST_PACKET}" "${LATEST_ARCHIVE}" "${LINT_SUMMARY_FILE}" "${RUN_LOG}" << 'PY_EOF'
import html
import json
import os
import subprocess
import sys
import time
from pathlib import Path
from playwright.sync_api import sync_playwright

profile_dir, packet_path, archive_path, lint_path, run_log = sys.argv[1:6]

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
    has_display = bool(os.environ.get("DISPLAY"))
    has_wayland = bool(os.environ.get("WAYLAND_DISPLAY"))
    session_type = os.environ.get("XDG_SESSION_TYPE", "unknown")
    return {
        "session_type": session_type,
        "has_display": has_display,
        "has_wayland": has_wayland,
    }

def copy_system_clipboard(text: str, disp: dict) -> str:
    # Order clipboard backends based on detected display session
    candidates = []
    if disp["has_wayland"] or disp["session_type"] == "wayland":
        candidates.append(["wl-copy"])
    if disp["has_display"] or disp["session_type"] == "x11":
        candidates.append(["xclip", "-selection", "clipboard", "-i"])
        candidates.append(["xsel", "--clipboard", "--input"])
    if not candidates:
        candidates = [
            ["xclip", "-selection", "clipboard", "-i"],
            ["xsel", "--clipboard", "--input"],
            ["wl-copy"],
        ]

    for tool_cmd in candidates:
        try:
            # Start daemonized/short-lived clipboard helper; on X11 xclip can stay open serving selection,
            # so use a brief 1.5s read window instead of blocking for 5s when selection is owned.
            proc = subprocess.Popen(
                tool_cmd,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                start_new_session=True,
            )
            try:
                _out, err = proc.communicate(input=text, timeout=1.5)
                if proc.returncode == 0:
                    return f"Copied via {tool_cmd[0]}"
                log_py(f"Clipboard tool {tool_cmd[0]} exited {proc.returncode}: {err.strip()}")
            except subprocess.TimeoutExpired:
                # For xclip/xsel on X11, remaining alive while holding clipboard ownership is normal
                if proc.poll() is None:
                    return f"Clipboard ownership active via {tool_cmd[0]} (pid={proc.pid})"
                log_py(f"Clipboard tool {tool_cmd[0]} timed out and exited.")
        except FileNotFoundError:
            log_py(f"Clipboard tool not installed: {tool_cmd[0]}")
        except Exception as exc:
            log_py(f"Clipboard tool {tool_cmd[0]} error: {exc}")

    return "No clipboard CLI set clipboard; use helper tab copy button or select text."

disp_info = check_display_env()
log_py(f"Scripted display check: {json.dumps(disp_info)}")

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
        "No amo_submission_packet_*.txt found yet.\n"
        "Reviewer Notes Template:\n"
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
    pre {{ background: rgba(128,128,128,0.12); padding: 12px; border-radius: 6px; white-space: pre-wrap; word-break: break-word; max-height: 260px; overflow: auto; }}
  </style>
</head>
<body>
  <h1>readerFirst AMO Interactive Helper</h1>
  <div class="meta">
    <div><strong>Session / Display:</strong> <code>{html.escape(json.dumps(disp_info))}</code></div>
    <div><strong>Archive Candidate:</strong> <code>{html.escape(archive_path or "NONE FOUND")}</code></div>
    <div><strong>Submission Packet:</strong> <code>{html.escape(packet_path or "NONE FOUND (built-in template loaded)")}</code></div>
    <div><strong>Persistent Profile:</strong> <code>{html.escape(profile_dir)}</code></div>
  </div>

  <div class="bar">
    <button id="copyNotesBtn" type="button">Copy Submission / Reviewer Notes</button>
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
        statusEl.textContent = "Browser clipboard blocked (" + (err && err.message ? err.message : err) + "); select text manually.";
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

sys_clip_status = copy_system_clipboard(packet_text, disp_info)
log_py(f"System clipboard pre-load attempt: {sys_clip_status}")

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
        log_py(f"Firefox persistent launch failed ({ff_exc}); attempting Chromium persistent context.")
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
    log_py("Opened interactive helper tab; close browser window or press Ctrl+C in terminal when done.")

    while True:
        if not context.pages:
            log_py("All browser tabs closed by user.")
            break
        time.sleep(1.0)
except KeyboardInterrupt:
    log_py("Interrupted by user (Ctrl+C); shutting down cleanly.")
except Exception as run_exc:
    log_py(f"Session error: {run_exc}")
finally:
    if context is not None:
        try:
            context.close()
            log_py("Playwright browser context closed.")
        except Exception as ctx_exc:
            log_py(f"Error closing context: {ctx_exc}")
    if pw_mgr is not None:
        try:
            pw_mgr.stop()
            log_py("Playwright runtime stopped cleanly.")
        except Exception as stop_exc:
            log_py(f"Error stopping Playwright runtime: {stop_exc}")
PY_EOF

log_msg "Session finished. Full log at ${RUN_LOG}"
exit 0
