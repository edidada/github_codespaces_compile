#!/usr/bin/env bash
# Download Qwen/Qwen4-35B-A3B BF16 weights via hf-mirror with parallel resumable curl.
# Usage:
#   bash get_model_qwen4.sh                # download all files into DEST (parallel)
#   LIST_ONLY=1 bash get_model_qwen4.sh   # only print manifest summary (for CI smoke tests)
# Env overrides: HF_ENDPOINT, MODEL_ID, WORK_DIR, DEST, PARALLEL, MAX_ATTEMPTS, RETRY_DELAY, PYTHON_BIN.
set -euo pipefail

SCRIPT_PATH="${BASH_SOURCE[0]}"
SCRIPT_DIR="$(cd "$(dirname "${SCRIPT_PATH}")" && pwd)"
SELF="$SCRIPT_DIR/$(basename "${SCRIPT_PATH}")"

MODEL_ID="${MODEL_ID:-Qwen/Qwen4-35B-A3B}"
HF_ENDPOINT="${HF_ENDPOINT:-https://hf-mirror.com}"
WORK_DIR="${WORK_DIR:-/root/autodl-tmp}"
DEST="${DEST:-$WORK_DIR/models/Qwen4-35B-A3B}"
PAIRS="$WORK_DIR/qwen4_files_pairs.txt"
LOG="${DL_LOG:-$WORK_DIR/qwen4_dl_inner.log}"
PARALLEL="${PARALLEL:-20}"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-50}"
RETRY_DELAY="${RETRY_DELAY:-5}"
LIST_ONLY="${LIST_ONLY:-0}"

if [[ -z "${PYTHON_BIN:-}" ]]; then
  if [[ -x /root/qwen-env/bin/python ]]; then
    PYTHON_BIN=/root/qwen-env/bin/python
  elif command -v python3 >/dev/null 2>&1; then
    PYTHON_BIN="$(command -v python3)"
  else
    echo "ERROR: python3 not found; set PYTHON_BIN" >&2
    exit 1
  fi
fi

export MODEL_ID HF_ENDPOINT DEST MAX_ATTEMPTS RETRY_DELAY

# Worker mode: download one file with outer retries. Never use curl --retry/--max-time here:
# a curl-internal retry after a long timeout can reopen and truncate the output file.
# Uses curl -C - only; outer loop retries up to MAX_ATTEMPTS (50).
if [[ "${1:-}" == "--one" ]]; then
  set -u
  f="${2:?missing filename}"
  size="${3:?missing size}"
  out="$DEST/$f"
  mkdir -p "$(dirname "$out")"
  cur="$(stat -c%s "$out" 2>/dev/null || echo 0)"
  if [[ -f "$out" && "$cur" == "$size" ]]; then
    echo "SKIP $f $size"
    exit 0
  fi
  attempt=1
  while [[ "$attempt" -le "$MAX_ATTEMPTS" ]]; do
    cur="$(stat -c%s "$out" 2>/dev/null || echo 0)"
    if [[ -f "$out" && "$cur" == "$size" ]]; then
      echo "DONE $f $size"
      exit 0
    fi
    rc=0
    if ! curl -L --fail --connect-timeout 20 --max-time 0 \
        --speed-limit 1024 --speed-time 300 -C - -sS \
        -o "$out" "${HF_ENDPOINT%/}/$MODEL_ID/resolve/main/$f"; then
      rc=$?
    fi
    got="$(stat -c%s "$out" 2>/dev/null || echo 0)"
    if [[ "$got" == "$size" ]]; then
      echo "DONE $f $size"
      exit 0
    fi
    echo "RETRY $f attempt=$attempt rc=$rc got=$got expect=$size" >&2
    sleep "$RETRY_DELAY"
    attempt=$((attempt + 1))
  done
  echo "FAIL $f rc=$rc got=$got expect=$size"
  exit 1
fi

mkdir -p "$WORK_DIR"

"$PYTHON_BIN" - "$HF_ENDPOINT" "$MODEL_ID" "$PAIRS" <<'PY'
import json
import sys
import urllib.request

endpoint, model_id, out_path = sys.argv[1:4]
url = f"{endpoint.rstrip('/')}/api/models/{model_id}?blobs=true"
req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
with urllib.request.urlopen(req, timeout=60) as r:
    data = json.load(r)

rows = []
for s in data.get("siblings", []):
    fn = s.get("rfilename") or ""
    lfs = s.get("lfs") or {}
    size = s.get("size") or lfs.get("size") or 0
    if not fn or size <= 0 or any(c.isspace() for c in fn):
        continue
    rows.append((fn, int(size)))
rows.sort(key=lambda row: row[1], reverse=True)
with open(out_path, "w", encoding="utf-8") as f:
    for fn, size in rows:
        f.write(f"{fn}\t{size}\n")
print(f"manifest_files={len(rows)}")
PY

total_files="$(wc -l < "$PAIRS" | tr -d ' ')"
total_bytes="$(awk -F'\t' '{s+=$2} END {printf "%.0f", s+0}' "$PAIRS")"
total_gib="$(awk -F'\t' '{s+=$2} END {printf "%.2f", s/1073741824}' "$PAIRS")"
echo "[$(date +%T)] model=$MODEL_ID files=$total_files bytes=$total_bytes size=${total_gib} GiB dest=$DEST"

if [[ "$LIST_ONLY" == "1" ]]; then
  echo "LIST_ONLY_OK model=$MODEL_ID files=$total_files bytes=$total_bytes gib=$total_gib"
  exit 0
fi

if [[ "$total_files" -eq 0 ]]; then
  echo "ERROR: empty manifest from $HF_ENDPOINT" >&2
  exit 1
fi

mkdir -p "$DEST"
: > "$LOG"
echo "[$(date +%T)] start download (parallel=$PARALLEL)"
xargs_rc=0
if ! tr '\t' ' ' < "$PAIRS" | xargs -r -P "$PARALLEL" -n 2 bash "$SELF" --one >> "$LOG" 2>&1; then
  xargs_rc=$?
fi
echo "[$(date +%T)] xargs finished rc=$xargs_rc"

done_count="$(grep -c '^DONE ' "$LOG" || true)"
skip_count="$(grep -c '^SKIP ' "$LOG" || true)"
fail_count="$(grep -c '^FAIL ' "$LOG" || true)"
echo "DONE_count=$done_count SKIP_count=$skip_count FAIL_count=$fail_count"
if [[ "$fail_count" -gt 0 ]]; then
  grep '^FAIL ' "$LOG" || true
fi

verify_rc=0
"$PYTHON_BIN" - "$DEST" "$PAIRS" <<'PY' || verify_rc=$?
import os
import sys

dest, pairs_path = sys.argv[1:3]
rows = []
with open(pairs_path, encoding="utf-8") as f:
    for line in f:
        line = line.rstrip("\n")
        if not line:
            continue
        fn, size = line.split("\t", 1)
        rows.append((fn, int(size)))

missing = []
mismatch = []
got_bytes = 0
for fn, size in rows:
    p = os.path.join(dest, fn)
    if not os.path.isfile(p):
        missing.append(fn)
        continue
    st = os.path.getsize(p)
    got_bytes += st
    if st != size:
        mismatch.append((fn, st, size))

exp_bytes = sum(size for _, size in rows)
print(f"VERIFY files={len(rows) - len(missing)}/{len(rows)} bytes={got_bytes}/{exp_bytes} "
      f"missing={len(missing)} mismatch={len(mismatch)}")
if missing:
    print("MISSING", *missing[:10])
if mismatch:
    print("SIZE_MISMATCH", *mismatch[:10])
if missing or mismatch or got_bytes != exp_bytes:
    sys.exit(1)
PY

du -sh "$DEST" 2>/dev/null || true
df -h "$WORK_DIR" | tail -1 || true
if [[ "$xargs_rc" -ne 0 || "$fail_count" -gt 0 || "$verify_rc" -ne 0 ]]; then
  echo "MODEL_DOWNLOAD_FAILED" >&2
  exit 1
fi
echo "QWEN4_DOWNLOAD_FINISHED"