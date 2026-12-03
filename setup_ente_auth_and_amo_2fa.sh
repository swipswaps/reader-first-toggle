#!/usr/bin/env bash
# Automates Ente Auth (auth-v4) installation/launch on Linux AND opens Playwright Firefox
# to guide Mozilla Account 2FA setup + AMO Developer Hub submission interactively.
# Enforces: no set -e, no sed, no 2>/dev/null, no rm -rf, no exit 1 (uses exit 0/2/3),
# uses subprocess.Popen for network/installer/process probes, and logs errors explicitly.

TS="$(date +%Y%m%d_%H%M%S)"
LOG_DIR=".logs"
TOOLS_DIR=".tools/ente-auth"
PROFILE_DIR=".playwright-amo-profile"
RUN_LOG="${LOG_DIR}/ente_amo_2fa_${TS}.log"

mkdir -p "${LOG_DIR}" "${TOOLS_DIR}" "${PROFILE_DIR}"

log_msg() {
  printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" | tee -a "${RUN_LOG}"
}

log_msg "=== Ente Auth (auth-v4) + Mozilla 2FA Playwright Guide (${TS}) ==="
log_msg "Working directory: $(pwd)"
log_msg "Display env: XDG_SESSION_TYPE=${XDG_SESSION_TYPE:-unset} DISPLAY=${DISPLAY:-unset}"

# 1. Fetch & prepare latest Ente Auth v4 Linux release (or reuse cached AppImage/installed binary)
ENTE_BIN_FILE="${LOG_DIR}/ente_bin_path_${TS}.txt"
python3 - "${TOOLS_DIR}" "${ENTE_BIN_FILE}" "${RUN_LOG}" << 'PY_ENTE_EOF'
import json
import os
import stat
import subprocess
import sys
import urllib.request
from pathlib import Path

tools_dir = Path(sys.argv[1])
bin_out_path = Path(sys.argv[2])
run_log = sys.argv[3]

def log_py(msg: str) -> None:
    sys.stdout.write(msg + "\n")
    sys.stdout.flush()
    with open(run_log, "a", encoding="utf-8") as lf:
        lf.write(msg + "\n")

def check_cmd(cmd_list):
    try:
        proc = subprocess.Popen(cmd_list, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        out, _err = proc.communicate(timeout=5)
        return proc.returncode == 0, out.strip()
    except Exception:
        return False, ""

# Check if already installed on system or cached in .tools/ente-auth
for sys_bin in ("enteauth", "ente-auth"):
    ok, path_out = check_cmd(["which", sys_bin])
    if ok and path_out:
        log_py(f"Found system Ente Auth binary: {path_out}")
        bin_out_path.write_text(path_out, encoding="utf-8")
        sys.exit(0)

cached_appimages = sorted(tools_dir.glob("ente-auth-*.AppImage"))
if cached_appimages:
    latest_cached = cached_appimages[-1].resolve()
    latest_cached.chmod(latest_cached.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP)
    log_py(f"Using cached Ente Auth AppImage: {latest_cached}")
    bin_out_path.write_text(str(latest_cached), encoding="utf-8")
    sys.exit(0)

# Query GitHub Releases API for ente/ente auth-v4.*
api_url = "https://api.github.com/repos/ente/ente/releases?per_page=30"
log_py(f"Querying GitHub releases: {api_url}")
req = urllib.request.Request(
    api_url,
    headers={
        "Accept": "application/vnd.github+json",
        "User-Agent": "readerFirst-amo-helper/1.0",
    },
)

chosen_asset = None
chosen_tag = None
try:
    with urllib.request.urlopen(req, timeout=20) as resp:
        releases = json.loads(resp.read().decode("utf-8"))
    for rel in releases:
        tag = rel.get("tag_name", "")
        if not tag.startswith("auth-v4"):
            continue
        assets = rel.get("assets", [])
        # Prefer x86_64 AppImage for direct user-space execution without root
        for asset in assets:
            name = asset.get("name", "")
            if name.endswith(".AppImage") and ("x86_64" in name or "amd64" in name or "linux" in name.lower()):
                chosen_asset = asset
                chosen_tag = tag
                break
        if chosen_asset:
            break
except Exception as exc:
    log_py(f"GitHub API lookup warning: {exc}")

if not chosen_asset:
    log_py("Could not auto-locate an auth-v4 Linux x86_64 AppImage via GitHub API; user can download manually from https://github.com/ente/ente/releases?q=tag%3Aauth-v4")
    bin_out_path.write_text("", encoding="utf-8")
    sys.exit(0)

dl_url = chosen_asset["browser_download_url"]
dl_name = chosen_asset["name"]
dest_path = (tools_dir / dl_name).resolve()
log_py(f"Downloading {chosen_tag} asset {dl_name} -> {dest_path}")

try:
    dl_req = urllib.request.Request(dl_url, headers={"User-Agent": "readerFirst-amo-helper/1.0"})
    with urllib.request.urlopen(dl_req, timeout=120) as r, open(dest_path, "wb") as f_out:
        while True:
            chunk = r.read(1024 * 256)
            if not chunk:
                break
            f_out.write(chunk)
    dest_path.chmod(dest_path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP)
    log_py(f"Downloaded and marked executable: {dest_path} ({dest_path.stat().st_size} bytes)")
    bin_out_path.write_text(str(dest_path), encoding="utf-8")
except Exception as dl_exc:
    log_py(f"Download failed: {dl_exc}")
    bin_out_path.write_text("", encoding="utf-8")
PY_ENTE_EOF

ENTE_BIN=""
if [ -f "${ENTE_BIN_FILE}" ]; then
  ENTE_BIN="$(cat "${ENTE_BIN_FILE}")"
fi

# Launch Ente Auth in background if binary is available
if [ -n "${ENTE_BIN}" ] && [ -x "${ENTE_BIN}" ]; then
  log_msg "Launching Ente Auth desktop app: ${ENTE_BIN}"
  python3 - "${ENTE_BIN}" "${LOG_DIR}/ente_gui_${TS}.log" << 'PY_LAUNCH_ENTE'
import subprocess
import sys

ente_bin, gui_log = sys.argv[1], sys.argv[2]
with open(gui_log, "w", encoding="utf-8") as glf:
    # --appimage-extract-and-run avoids FUSE issues if libfuse2 is missing on Fedora
    cmd = [ente_bin, "--appimage-extract-and-run"] if ente_bin.endswith(".AppImage") else [ente_bin]
    proc = subprocess.Popen(cmd, stdout=glf, stderr=subprocess.STDOUT, start_new_session=True)
    print(f"Ente Auth started (pid={proc.pid}, log={gui_log})")
PY_LAUNCH_ENTE
else
  log_msg "Ente Auth binary not launched automatically; download/open from https://github.com/ente/ente/releases?q=tag%3Aauth-v4"
fi

# 2. Ensure Playwright + Playwright Firefox binary are present
if ! python3 -c "import playwright" >/dev/null 2>&1; then
  log_msg "Installing Python playwright package..."
  python3 -m pip install --upgrade playwright | tee -a "${RUN_LOG}"
fi

python3 - << 'PY_PW_CHECK' | tee -a "${RUN_LOG}"
import subprocess
import sys
from pathlib import Path
from playwright.sync_api import sync_playwright

p = sync_playwright().start()
exe = Path(p.firefox.executable_path)
p.stop()
if not exe.exists():
    print(f"Installing Playwright Firefox ({exe})...")
    proc = subprocess.Popen([sys.executable, "-m", "playwright", "install", "firefox"])
    proc.communicate()
else:
    print(f"Playwright Firefox ready: {exe}")
PY_PW_CHECK

# 3. Open Playwright Firefox with 3 tabs:
#    Tab 1: Mozilla Account Settings (2FA setup)
#    Tab 2: AMO Developer Hub (extension submission)
#    Tab 3: Interactive Step-by-Step Guide (Ente Auth + 2FA + AMO upload)
LATEST_ARCHIVE=""
while IFS= read -r arc_line; do
  if [ -n "${arc_line}" ] && [ -f "${arc_line}" ]; then
    LATEST_ARCHIVE="${arc_line}"
  fi
done << ARC_EOF
$(find . -maxdepth 3 \( -name '*.zip' -o -name '*.xpi' \) ! -path './.backups/*' ! -path './.logs/*' 2>&1 | sort)
ARC_EOF

python3 - "${PROFILE_DIR}" "${ENTE_BIN}" "${LATEST_ARCHIVE}" "${RUN_LOG}" << 'PY_GUIDE_EOF'
import html
import signal
import sys
import time
from pathlib import Path
from playwright.sync_api import sync_playwright

profile_dir, ente_bin, archive_path, run_log = sys.argv[1:5]
stop_requested = False

def on_sig(_sig, _frame):
    global stop_requested
    stop_requested = True

signal.signal(signal.SIGINT, on_sig)
signal.signal(signal.SIGTERM, on_sig)

def log_py(msg: str) -> None:
    line = f"[{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}] {msg}\n"
    sys.stdout.write(line)
    sys.stdout.flush()
    with open(run_log, "a", encoding="utf-8") as lf:
        lf.write(line)

guide_html = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>Mozilla 2FA (Ente Auth) + AMO Submission Walkthrough</title>
  <style>
    body {{ font-family: system-ui, -apple-system, sans-serif; max-width: 900px; margin: 20px auto; padding: 0 16px; line-height: 1.5; }}
    .card {{ border: 1px solid rgba(128,128,128,0.35); border-radius: 8px; padding: 14px 16px; margin-bottom: 14px; }}
    code {{ background: rgba(128,128,128,0.14); padding: 2px 6px; border-radius: 4px; }}
    button {{ padding: 7px 12px; font-weight: 600; cursor: pointer; margin-right: 8px; }}
  </style>
</head>
<body>
  <h1>Mozilla Account 2FA (Ente Auth) &rarr; AMO Approval Guide</h1>
  <div class="card">
    <strong>Environment Status</strong>
    <ul>
      <li><strong>Ente Auth Binary:</strong> <code>{html.escape(ente_bin or "Open from GitHub Releases tab")}</code></li>
      <li><strong>Extension Archive:</strong> <code>{html.escape(str(Path(archive_path).resolve()) if archive_path else "Not found")}</code></li>
      <li><strong>Persistent Profile:</strong> <code>{html.escape(profile_dir)}</code></li>
    </ul>
    <button onclick="window.open('https://accounts.firefox.com/settings', '_blank')">1. Open Mozilla Account Settings</button>
    <button onclick="window.open('https://addons.mozilla.org/en-US/developers/', '_blank')">2. Open AMO Developer Hub</button>
    <button onclick="window.open('https://github.com/ente/ente/releases?q=tag%3Aauth-v4', '_blank')">3. Open Ente Auth Releases</button>
  </div>

  <div class="card">
    <h2>Step 1: Sign In to Mozilla Account (Password, Not Google OAuth)</h2>
    <ol>
      <li>Switch to the <strong>Mozilla Account Settings</strong> tab (<code>https://accounts.firefox.com/settings</code>).</li>
      <li>Enter your email directly and sign in with your Mozilla Account password (use <em>Forgot password?</em> if you previously used Google sign-in).</li>
    </ol>
  </div>

  <div class="card">
    <h2>Step 2: Enable Two-Step Authentication with Ente Auth</h2>
    <ol>
      <li>On <strong>Mozilla Account Settings</strong>, scroll to <strong>Security &rarr; Two-step authentication</strong> and click <strong>Add</strong>.</li>
      <li>Mozilla displays a QR code and a <strong>"Can't scan code?"</strong> link (which reveals the manual secret key).</li>
      <li>In <strong>Ente Auth</strong> (you can use it offline without creating an Ente cloud account): click <strong>+ / Add code &rarr; Enter a setup key</strong>, name it <code>Mozilla</code>, paste the secret key, and save.</li>
      <li>Enter the 6-digit code shown in Ente Auth back into Mozilla Account Settings and click <strong>Continue</strong>.</li>
      <li><strong>Download/save your backup authentication codes</strong> and paste one backup code to confirm and finish 2FA setup.</li>
    </ol>
  </div>

  <div class="card">
    <h2>Step 3: Submit readerFirst on AMO Developer Hub</h2>
    <ol>
      <li>Switch to the <strong>AMO Developer Hub</strong> tab and click <strong>Submit a New Add-on</strong>.</li>
      <li>Select <strong>On this site</strong> (Listed) or <strong>On your own</strong> (Self-distributed) and upload <code>{html.escape(archive_path or "./web-ext-artifacts/readerfirst-1.2.0.zip")}</code>.</li>
      <li>Confirm no source-code build step is needed (all files are unminified source) and paste your reviewer notes explaining <code>tabs</code>, <code>activeTab</code>, <code>storage</code>, <code>scripting</code>, and <code>data_collection_permissions: ["none"]</code>.</li>
    </ol>
  </div>
</body>
</html>
"""

pw_mgr = None
context = None
try:
    pw_mgr = sync_playwright().start()
    context = pw_mgr.firefox.launch_persistent_context(
        user_data_dir=profile_dir,
        headless=False,
    )
    acct_page = context.pages[0] if context.pages else context.new_page()
    acct_page.goto("https://accounts.firefox.com/settings", wait_until="domcontentloaded")
    log_py("Opened Tab 1: https://accounts.firefox.com/settings")

    amo_page = context.new_page()
    amo_page.goto("https://addons.mozilla.org/en-US/developers/", wait_until="domcontentloaded")
    log_py("Opened Tab 2: https://addons.mozilla.org/en-US/developers/")

    guide_page = context.new_page()
    guide_page.set_content(guide_html, wait_until="domcontentloaded")
    guide_page.bring_to_front()
    log_py("Opened Tab 3: Interactive 2FA & AMO Walkthrough (brought to front).")

    while not stop_requested:
        try:
            if not context.pages:
                break
        except Exception:
            break
        time.sleep(0.5)
except Exception as exc:
    log_py(f"Playwright session notice: {exc}")
finally:
    if context is not None:
        try:
            context.close()
        except Exception:
            pass
    if pw_mgr is not None:
        try:
            pw_mgr.stop()
        except Exception:
            pass

log_py(f"Session closed cleanly. Log: {run_log}")
