#!/usr/bin/env bash
# Self-contained Ente Auth (auth-v4) + Mozilla 2FA + AMO Playwright walkthrough (v2).
# Enforces: no set -e, no sed, no 2>/dev/null, no rm -rf, no exit 1 (uses exit 0/2/3),
# full verbatim stdout/stderr logging via subprocess.Popen, and distinct heredoc delimiters.

TS="$(date +%Y%m%d_%H%M%S)"
LOG_DIR=".logs"
TOOLS_DIR=".tools/ente-auth"
PROFILE_DIR=".playwright-amo-profile"
RUN_LOG="${LOG_DIR}/ente_amo_2fa_v2_${TS}.log"

mkdir -p "${LOG_DIR}" "${TOOLS_DIR}" "${PROFILE_DIR}"

log_msg() {
  printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" | tee -a "${RUN_LOG}"
}

run_logged_popen() {
  local step_name="$1"
  local out_file="$2"
  shift 2
  log_msg "START [${step_name}]: $*"
  python3 - "${out_file}" "$@" << 'POPEN_RUNNER_EOF'
import subprocess
import sys

out_path = sys.argv[1]
cmd_args = sys.argv[2:]

proc = subprocess.Popen(
    cmd_args,
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    text=True,
)
combined_out, _unused_err = proc.communicate()
text_out = combined_out if combined_out is not None else ""
with open(out_path, "w", encoding="utf-8") as fh:
    fh.write(text_out)
sys.stdout.write(text_out)
sys.stdout.flush()
sys.exit(proc.returncode if proc.returncode != 1 else 2)
POPEN_RUNNER_EOF
  local rc="$?"
  if [ -f "${out_file}" ]; then
    cat "${out_file}" >> "${RUN_LOG}"
  fi
  log_msg "END [${step_name}] (rc=${rc}, log=${out_file})"
  return "${rc}"
}

log_msg "=== Ente Auth (auth-v4) + Mozilla 2FA Playwright Guide v2 (${TS}) ==="
log_msg "PWD=$(pwd)"
log_msg "Session env: XDG_SESSION_TYPE=${XDG_SESSION_TYPE:-unset} DISPLAY=${DISPLAY:-unset} WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-unset}"

# 1. Fetch or locate Ente Auth (auth-v4) Linux binary
ENTE_BIN_FILE="${LOG_DIR}/ente_bin_path_${TS}.txt"
ENTE_FETCH_LOG="${LOG_DIR}/ente_fetch_${TS}.log"
run_logged_popen "fetch-ente-auth" "${ENTE_FETCH_LOG}" python3 - "${TOOLS_DIR}" "${ENTE_BIN_FILE}" << 'PY_ENTE_FETCH'
import json
import stat
import subprocess
import sys
import urllib.request
from pathlib import Path

tools_dir = Path(sys.argv[1])
bin_out_path = Path(sys.argv[2])

def which_bin(name):
    proc = subprocess.Popen(["command", "-v", name], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    out, _ = proc.communicate()
    if proc.returncode == 0 and out.strip():
        return out.strip().splitlines()[-1]
    return ""

for candidate_name in ("enteauth", "ente-auth"):
    found = which_bin(candidate_name)
    if found:
        print(f"Found system Ente Auth binary: {found}")
        bin_out_path.write_text(found, encoding="utf-8")
        sys.exit(0)

cached = sorted(tools_dir.glob("ente-auth-*.AppImage"))
if cached:
    chosen = cached[-1].resolve()
    chosen.chmod(chosen.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP)
    print(f"Reusing cached Ente Auth AppImage: {chosen}")
    bin_out_path.write_text(str(chosen), encoding="utf-8")
    sys.exit(0)

api_url = "https://api.github.com/repos/ente/ente/releases?per_page=30"
print(f"Querying GitHub Releases API: {api_url}")
req = urllib.request.Request(
    api_url,
    headers={
        "Accept": "application/vnd.github+json",
        "User-Agent": "readerFirst-amo-helper/2.0",
    },
)

chosen_asset = None
chosen_tag = ""
try:
    with urllib.request.urlopen(req, timeout=25) as resp:
        releases = json.loads(resp.read().decode("utf-8"))
    for rel in releases:
        tag = rel.get("tag_name", "")
        if not tag.startswith("auth-v4"):
            continue
        for asset in rel.get("assets", []):
            aname = asset.get("name", "")
            if aname.endswith(".AppImage") and ("x86_64" in aname or "amd64" in aname or "linux" in aname.lower()):
                chosen_asset = asset
                chosen_tag = tag
                break
        if chosen_asset:
            break
except Exception as exc:
    print(f"GitHub API query error: {exc}")

if not chosen_asset:
    print("No auth-v4 Linux AppImage found via API; fallback URL: https://github.com/ente/ente/releases?q=tag%3Aauth-v4")
    bin_out_path.write_text("", encoding="utf-8")
    sys.exit(0)

dl_url = chosen_asset["browser_download_url"]
dl_name = chosen_asset["name"]
dest_path = (tools_dir / dl_name).resolve()
print(f"Downloading {chosen_tag} ({dl_name}) -> {dest_path}")

try:
    dl_req = urllib.request.Request(dl_url, headers={"User-Agent": "readerFirst-amo-helper/2.0"})
    with urllib.request.urlopen(dl_req, timeout=180) as r, open(dest_path, "wb") as out_f:
        while True:
            chunk = r.read(262144)
            if not chunk:
                break
            out_f.write(chunk)
    dest_path.chmod(dest_path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP)
    print(f"Downloaded Ente Auth ({dest_path.stat().st_size} bytes): {dest_path}")
    bin_out_path.write_text(str(dest_path), encoding="utf-8")
    sys.exit(0)
except Exception as dl_exc:
    print(f"Download failed: {dl_exc}")
    bin_out_path.write_text("", encoding="utf-8")
    sys.exit(2)
PY_ENTE_FETCH

ENTE_BIN=""
if [ -f "${ENTE_BIN_FILE}" ]; then
  ENTE_BIN="$(cat "${ENTE_BIN_FILE}")"
fi

if [ -n "${ENTE_BIN}" ]; then
  ENTE_GUI_LOG="${LOG_DIR}/ente_gui_${TS}.log"
  if [ "${ENTE_BIN%.AppImage}" != "${ENTE_BIN}" ]; then
    run_logged_popen "launch-ente-appimage" "${ENTE_GUI_LOG}" python3 - "${ENTE_BIN}" "${ENTE_GUI_LOG}" << 'PY_START_APPIMAGE'
import subprocess
import sys

exe_path, log_path = sys.argv[1], sys.argv[2]
lf = open(log_path, "a", encoding="utf-8")
proc = subprocess.Popen(
    [exe_path, "--appimage-extract-and-run"],
    stdout=lf,
    stderr=subprocess.STDOUT,
    start_new_session=True,
)
print(f"Spawned Ente Auth AppImage pid={proc.pid} (teeing to {log_path})")
sys.exit(0)
PY_START_APPIMAGE
  else
    run_logged_popen "launch-ente-bin" "${ENTE_GUI_LOG}" python3 - "${ENTE_BIN}" "${ENTE_GUI_LOG}" << 'PY_START_BIN'
import subprocess
import sys

exe_path, log_path = sys.argv[1], sys.argv[2]
lf = open(log_path, "a", encoding="utf-8")
proc = subprocess.Popen(
    [exe_path],
    stdout=lf,
    stderr=subprocess.STDOUT,
    start_new_session=True,
)
print(f"Spawned Ente Auth binary pid={proc.pid} (teeing to {log_path})")
sys.exit(0)
PY_START_BIN
  fi
fi

# 2. Ensure Python Playwright & Playwright Firefox binary
PW_CHECK_LOG="${LOG_DIR}/pw_env_${TS}.log"
run_logged_popen "check-playwright-import" "${PW_CHECK_LOG}" python3 -c "import playwright; print('playwright_import_ok')"
PW_IMP_RC="$?"
if [ "${PW_IMP_RC}" -ne 0 ]; then
  run_logged_popen "install-playwright-pip" "${PW_CHECK_LOG}" python3 -m pip install --upgrade playwright
fi

run_logged_popen "check-and-install-pw-firefox" "${PW_CHECK_LOG}" python3 - << 'PY_PW_FF'
import subprocess
import sys
from pathlib import Path
from playwright.sync_api import sync_playwright

mgr = sync_playwright().start()
ff_exe = Path(mgr.firefox.executable_path)
mgr.stop()
print(f"Playwright Firefox executable path: {ff_exe} (exists={ff_exe.exists()})")
if not ff_exe.exists():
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
PY_PW_FF

# 3. Locate latest archive candidate
LATEST_ARCHIVE=""
while IFS= read -r arc_entry; do
  if [ -n "${arc_entry}" ] && [ -f "${arc_entry}" ]; then
    LATEST_ARCHIVE="${arc_entry}"
  fi
done << ARCHIVE_LIST_EOF
$(find . -maxdepth 3 \( -name '*.zip' -o -name '*.xpi' \) ! -path './.backups/*' ! -path './.logs/*' | sort)
ARCHIVE_LIST_EOF
log_msg "Latest archive candidate: ${LATEST_ARCHIVE:-NONE}"

# 4. Launch Playwright Firefox with Mozilla Account Settings, AMO Developer Hub, and 2FA/AMO Walkthrough tab
PW_SESSION_LOG="${LOG_DIR}/pw_session_${TS}.log"
run_logged_popen "playwright-amo-2fa-walkthrough" "${PW_SESSION_LOG}" python3 - "${PROFILE_DIR}" "${ENTE_BIN}" "${LATEST_ARCHIVE}" "${PW_SESSION_LOG}" << 'PY_WALKTHROUGH'
import html
import signal
import sys
import time
from pathlib import Path
from playwright.sync_api import sync_playwright

profile_dir, ente_bin, archive_path, sess_log = sys.argv[1:5]
stop_flag = False

def handle_signal(_sig, _frm):
    global stop_flag
    stop_flag = True

signal.signal(signal.SIGINT, handle_signal)
signal.signal(signal.SIGTERM, handle_signal)

def write_telemetry(msg):
    line = f"[{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}] {msg}\n"
    sys.stdout.write(line)
    sys.stdout.flush()
    with open(sess_log, "a", encoding="utf-8") as sf:
        sf.write(line)

guide_doc = f"""<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <title>readerFirst — Mozilla 2FA (Ente Auth) & AMO Submission Guide</title>
  <style>
    body {{ font-family: system-ui, -apple-system, sans-serif; max-width: 920px; margin: 20px auto; padding: 0 16px; line-height: 1.5; }}
    .box {{ border: 1px solid rgba(128,128,128,0.35); border-radius: 8px; padding: 14px 16px; margin-bottom: 14px; }}
    code {{ background: rgba(128,128,128,0.14); padding: 2px 6px; border-radius: 4px; }}
    button {{ padding: 7px 12px; font-weight: 600; cursor: pointer; margin-right: 8px; margin-top: 6px; }}
  </style>
</head>
<body>
  <h1>Mozilla Account 2FA (Ente Auth) &amp; AMO Submission Walkthrough</h1>
  <div class="box">
    <strong>Runtime Telemetry</strong>
    <ul>
      <li><strong>Ente Auth Binary:</strong> <code>{html.escape(ente_bin or "See https://github.com/ente/ente/releases?q=tag%3Aauth-v4")}</code></li>
      <li><strong>Archive Path:</strong> <code>{html.escape(str(Path(archive_path).resolve()) if archive_path else "NONE FOUND")}</code></li>
      <li><strong>Persistent Profile:</strong> <code>{html.escape(profile_dir)}</code></li>
      <li><strong>Session Log:</strong> <code>{html.escape(sess_log)}</code></li>
    </ul>
    <button onclick="window.open('https://accounts.firefox.com/settings', '_blank')">Mozilla Account Settings</button>
    <button onclick="window.open('https://addons.mozilla.org/en-US/developers/', '_blank')">AMO Developer Hub</button>
    <button onclick="window.open('https://github.com/ente/ente/releases?q=tag%3Aauth-v4', '_blank')">Ente Auth Releases (auth-v4)</button>
  </div>

  <div class="box">
    <h2>1. Sign In With Email + Password (Avoid Google OAuth in Playwright)</h2>
    <ol>
      <li>In the <strong>Mozilla Account Settings</strong> tab, enter your email directly and use your Mozilla Account password (or click <em>Forgot password?</em> if you previously signed in via Google).</li>
    </ol>
  </div>

  <div class="box">
    <h2>2. Enroll Two-Step Authentication in Ente Auth</h2>
    <ol>
      <li>In <strong>Mozilla Account Settings</strong>, open <strong>Two-step authentication</strong> and click <strong>Add</strong>.</li>
      <li>Click <strong>Can't scan code?</strong> to reveal the manual TOTP setup key.</li>
      <li>In <strong>Ente Auth</strong>, add a new account/code via setup key, paste the key, and save.</li>
      <li>Enter the 6-digit TOTP code from Ente Auth into Mozilla Account Settings, save your backup authentication codes, and confirm setup.</li>
    </ol>
  </div>

  <div class="box">
    <h2>3. Submit readerFirst on AMO Developer Hub</h2>
    <ol>
      <li>Switch to the <strong>AMO Developer Hub</strong> tab and click <strong>Submit a New Add-on</strong>.</li>
      <li>Choose <strong>On this site</strong> (Listed) or <strong>On your own</strong> (Self-distributed) and upload <code>{html.escape(archive_path or "./web-ext-artifacts/readerfirst-1.2.0.zip")}</code>.</li>
      <li>Indicate no build/minification step is required and provide clear reviewer notes covering permissions and <code>data_collection_permissions: ["none"]</code>.</li>
    </ol>
  </div>
</body>
</html>
"""

pw_runtime = None
ctx = None
try:
    pw_runtime = sync_playwright().start()
    ctx = pw_runtime.firefox.launch_persistent_context(
        user_data_dir=profile_dir,
        headless=False,
    )
    tab_acct = ctx.pages[0] if ctx.pages else ctx.new_page()
    tab_acct.goto("https://accounts.firefox.com/settings", wait_until="domcontentloaded")
    write_telemetry(f"Tab 1 url={tab_acct.url}")

    tab_amo = ctx.new_page()
    tab_amo.goto("https://addons.mozilla.org/en-US/developers/", wait_until="domcontentloaded")
    write_telemetry(f"Tab 2 url={tab_amo.url}")

    tab_guide = ctx.new_page()
    tab_guide.set_content(guide_doc, wait_until="domcontentloaded")
    tab_guide.bring_to_front()
    write_telemetry("Tab 3 walkthrough loaded and brought to front.")

    while not stop_flag:
        if len(ctx.pages) == 0:
            write_telemetry("All Playwright browser tabs closed.")
            break
        time.sleep(0.5)
except Exception as exc:
    write_telemetry(f"Playwright session exception: {type(exc).__name__}: {exc}")
finally:
    if ctx is not None:
        try:
            ctx.close()
            write_telemetry("Browser context closed.")
        except Exception as c_exc:
            write_telemetry(f"Context close note: {c_exc}")
    if pw_runtime is not None:
        try:
            pw_runtime.stop()
            write_telemetry("Playwright runtime stopped.")
        except Exception as s_exc:
            write_telemetry(f"Runtime stop note: {s_exc}")

sys.exit(0)
PY_WALKTHROUGH

log_msg "Completed setup_ente_auth_and_amo_2fa_v2.sh cleanly. Master log: ${RUN_LOG}"
exit 0
