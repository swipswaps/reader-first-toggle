#!/usr/bin/env bash
# Read-only audit for readerFirst: runs web-ext lint on current dir & archives,
# and inspects existing JS/JSON files for auto-reader listeners and revert guards.
# Enforces: no set -e, no sed, no 2>/dev/null, no rm -rf, no exit 1 (uses exit 0/2/3).

TS="$(date +%Y%m%d_%H%M%S)"
LOG_DIR=".logs"
REPORT="${LOG_DIR}/lint_listener_audit_${TS}.log"

mkdir -p "${LOG_DIR}"

log_line() {
  printf '%s\n' "$1" | tee -a "${REPORT}"
}

log_line "=== readerFirst Lint & Auto-Reader Listener Audit (${TS}) ==="
log_line "Working directory: $(pwd)"

if [ ! -f "manifest.json" ]; then
  log_line "ERROR: manifest.json not found in $(pwd)"
  exit 2
fi

log_line ""
log_line "--- 1. web-ext lint on current directory ---"
if command -v web-ext >/dev/null 2>&1; then
  web-ext lint --source-dir . --ignore-files ".backups/**" ".logs/**" "*.sh" 2>&1 | tee -a "${REPORT}"
  LINT_RC="${PIPESTATUS[0]}"
  log_line "web-ext lint (directory) exit code: ${LINT_RC}"
else
  log_line "web-ext not found in PATH (check with: npx --no-install web-ext --version or npm install -g web-ext)"
fi

log_line ""
log_line "--- 2. web-ext lint on existing .zip / .xpi archives ---"
ARCHIVES="$(find . -maxdepth 3 \( -name '*.zip' -o -name '*.xpi' \) ! -path './.backups/*' ! -path './.logs/*' 2>&1)"
if [ -n "${ARCHIVES}" ]; then
  while IFS= read -r arc; do
    if [ -n "${arc}" ] && [ -f "${arc}" ]; then
      log_line "Linting archive: ${arc}"
      if command -v web-ext >/dev/null 2>&1; then
        web-ext lint "${arc}" 2>&1 | tee -a "${REPORT}"
      fi
    fi
  done << ARCH_EOF
${ARCHIVES}
ARCH_EOF
else
  log_line "No .zip or .xpi archives found outside .backups and .logs."
fi

log_line ""
log_line "--- 3. Listener & Re-Entry Pattern Scan across JS/HTML/JSON files ---"
python3 - << 'PY_EOF' 2>&1 | tee -a "${REPORT}"
import re
from pathlib import Path

patterns = [
    ("tabs.onUpdated", re.compile(r"\btabs\.onUpdated\b")),
    ("webNavigation", re.compile(r"\bwebNavigation\b")),
    ("content_scripts", re.compile(r"\"content_scripts\"")),
    ("isArticle", re.compile(r"\bisArticle\b")),
    ("isInReaderMode", re.compile(r"\bisInReaderMode\b")),
    ("toggleReaderMode", re.compile(r"\btoggleReaderMode\b")),
    ("revert/latch/cooldown", re.compile(r"\b(revert|latch|cooldown|userExited|manualExit)\b", re.IGNORECASE)),
]

ignore_dirs = {".backups", ".logs", "node_modules", ".git", "web-ext-artifacts"}
candidates = []
for p in sorted(Path(".").rglob("*")):
    if any(part in ignore_dirs for part in p.parts):
        continue
    if p.is_file() and p.suffix in {".js", ".mjs", ".json", ".html"}:
        candidates.append(p)

for path in candidates:
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    hits = []
    for idx, line in enumerate(lines, start=1):
        matched = [label for label, rx in patterns if rx.search(line)]
        if matched:
            hits.append((idx, matched, line.strip()))
    if hits:
        print(f"\nFile: {path} ({len(hits)} matching lines)")
        for ln, matched, text in hits:
            print(f"  L{ln} [{', '.join(matched)}]: {text}")
PY_EOF

log_line ""
log_line "Audit complete. Full report saved to: ${REPORT}"
exit 0
