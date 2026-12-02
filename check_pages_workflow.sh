#!/usr/bin/env bash
# Inspects GitHub Actions workflow runs for the `pages` deployment on
# `swipswaps/reader-first-toggle` via `gh run list` and `gh run view`.
# References:
#   - GitHub CLI `gh run list`: https://cli.github.com/manual/gh_run_list
#   - GitHub CLI `gh run view`: https://cli.github.com/manual/gh_run_view

REPO_ROOT="${PWD}"
STAMP="$(date +%Y%m%d_%H%M%S)"
LOG_DIR="${REPO_ROOT}/.logs"
LOG_FILE="${LOG_DIR}/pages_workflow_${STAMP}.log"
REPO_SLUG="${REPO_SLUG:-swipswaps/reader-first-toggle}"

mkdir -p "${LOG_DIR}"
touch "${LOG_FILE}"

run_cmd_logged() {
  printf '[CMD] %s\n' "$*" >> "${LOG_FILE}"
  "$@" 2>&1 | tee -a "${LOG_FILE}"
  return "${PIPESTATUS[0]}"
}

probe_cmd() {
  local cmd_name="$1"
  python3 - "${cmd_name}" "${LOG_FILE}" <<'PYEOF'
import shutil
import subprocess
import sys

cmd_name = sys.argv[1]
log_path = sys.argv[2]

found = shutil.which(cmd_name)
with open(log_path, "a", encoding="utf-8") as lf:
    if found:
        lf.write(f"[PROBE] found {cmd_name} -> {found}\n")
    else:
        lf.write(f"[PROBE] missing {cmd_name}\n")

if not found:
    sys.exit(2)

proc = subprocess.Popen(
    [found, "--version"],
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    text=True,
)
out, _ = proc.communicate()
with open(log_path, "a", encoding="utf-8") as lf:
    lf.write(f"[PROBE-VERSION {cmd_name} rc={proc.returncode}] {out.strip()}\n")
sys.exit(0 if proc.returncode == 0 else 2)
PYEOF
}

assert_cmd() {
  local cmd_name="$1"
  if ! probe_cmd "${cmd_name}"; then
    printf 'ASSERT FAIL: required command missing: %s\n' "${cmd_name}" | tee -a "${LOG_FILE}"
    return 2
  fi
  return 0
}

assert_cmd "python3" || exit 2
assert_cmd "gh" || exit 2

run_cmd_logged gh auth status || exit 2
run_cmd_logged gh run list --repo "${REPO_SLUG}" --limit 10 || exit 3

LATEST_RUN_ID="$(python3 - "${REPO_SLUG}" "${LOG_FILE}" <<'PYEOF'
import json
import subprocess
import sys

slug = sys.argv[1]
log_path = sys.argv[2]

proc = subprocess.Popen(
    [
        "gh", "run", "list",
        "--repo", slug,
        "--limit", "5",
        "--json", "databaseId,workflowName,status,conclusion,headSha,url",
    ],
    stdout=subprocess.PIPE,
    stderr=subprocess.STDOUT,
    text=True,
)
out, _ = proc.communicate()
with open(log_path, "a", encoding="utf-8") as lf:
    lf.write(f"[RUNS-JSON rc={proc.returncode}] {out.strip()}\n")

if proc.returncode != 0 or not out.strip():
    sys.exit(0)

try:
    runs = json.loads(out)
except json.JSONDecodeError as exc:
    with open(log_path, "a", encoding="utf-8") as lf:
        lf.write(f"[RUNS-JSON-ERR] {exc}\n")
    sys.exit(0)

if isinstance(runs, list) and runs:
    for r in runs:
        if isinstance(r, dict) and "pages" in str(r.get("workflowName", "")).lower():
            print(r.get("databaseId", ""))
            sys.exit(0)
    if isinstance(runs[0], dict):
        print(runs[0].get("databaseId", ""))
PYEOF
)"

if [ -n "${LATEST_RUN_ID}" ]; then
  printf 'Inspecting latest workflow run ID: %s\n' "${LATEST_RUN_ID}" | tee -a "${LOG_FILE}"
  run_cmd_logged gh run view "${LATEST_RUN_ID}" --repo "${REPO_SLUG}" || exit 3
else
  printf 'No workflow runs returned yet for %s.\n' "${REPO_SLUG}" | tee -a "${LOG_FILE}"
fi

printf 'Full log saved to %s\n' "${LOG_FILE}" | tee -a "${LOG_FILE}"
exit 0
