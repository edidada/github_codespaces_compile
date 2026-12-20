#!/usr/bin/env bash
# Verify Qwen4-35B-A3B files against HF API sizes and LFS sha256 (lfs.sha256).
# Run after QWEN4_DOWNLOAD_FINISHED. Downloads only metadata.
set -euo pipefail

MODEL_ID="${MODEL_ID:-Qwen/Qwen4-35B-A3B}"
HF_ENDPOINT="${HF_ENDPOINT:-https://hf-mirror.com}"
DEST="${DEST:-/root/autodl-tmp/models/Qwen4-35B-A3B}"
OUT="${OUT:-/root/autodl-tmp/qwen4_hash_verify.log}"
TSV="${TSV:-/root/autodl-tmp/qwen4_lfs_oid.tsv}"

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
mkdir -p "$(dirname "$TSV")" "$(dirname "$OUT")"

"$PYTHON_BIN" - "$HF_ENDPOINT" "$MODEL_ID" "$TSV" <<'PY'
import json
import sys
import urllib.request

endpoint, model_id, tsv_path = sys.argv[1:4]
api = f"{endpoint.rstrip('/')}/api/models/{model_id}?blobs=true"
req = urllib.request.Request(api, headers={"User-Agent": "Mozilla/5.0"})
with urllib.request.urlopen(req, timeout=60) as r:
    d = json.load(r)
rows = []
for s in d.get("siblings", []):
    fn = s.get("rfilename") or ""
    if not fn or any(c.isspace() for c in fn):
        continue
    lfs = s.get("lfs") or {}
    size = s.get("size") or lfs.get("size") or 0
    if int(size) <= 0:
        continue
    sha = (lfs.get("sha256") or lfs.get("oid") or "-").strip() or "-"
    rows.append((sha, str(int(size)), fn))
rows.sort()
with open(tsv_path, "w", encoding="utf-8") as f:
    for sha, size, fn in rows:
        f.write(f"{sha}\t{size}\t{fn}\n")
print(f"api_files={len(rows)} with_lfs_sha256={sum(1 for sha, _, _ in rows if sha != '-')}")
PY

: > "$OUT"
ok=0; nolfs=0; missing=0; fail_count=0
while IFS=$'\t' read -r sha size fn || [[ -n "${fn:-}" ]]; do
  if [[ -z "${fn:-}" ]]; then
    continue
  fi
  p="$DEST/$fn"
  if [[ ! -f "$p" ]]; then
    echo "MISSING $fn" | tee -a "$OUT"
    missing=$((missing + 1))
    fail_count=$((fail_count + 1))
    continue
  fi
  got="$(stat -c%s "$p")"
  if [[ "$got" != "$size" ]]; then
    echo "SIZE_MISMATCH $fn got=$got expect=$size" | tee -a "$OUT"
    fail_count=$((fail_count + 1))
    continue
  fi
  if [[ "$sha" != "-" ]]; then
    h="$(sha256sum "$p" | cut -d' ' -f1)"
    if [[ "$h" == "$sha" ]]; then
      echo "OK_SHA256 $fn $h" >> "$OUT"
      ok=$((ok + 1))
    else
      echo "SHA256_MISMATCH $fn got=$h expect=$sha" | tee -a "$OUT"
      fail_count=$((fail_count + 1))
    fi
  else
    echo "OK_SIZE_ONLY $fn $size" >> "$OUT"
    nolfs=$((nolfs + 1))
  fi
done < "$TSV"

echo "SUMMARY ok_sha256=$ok ok_size_only=$nolfs missing=$missing fail=$fail_count" | tee -a "$OUT"
if [[ "$fail_count" != "0" ]]; then
  echo "QWEN4_HASH_VERIFY_FAILED"
  exit 1
fi
echo "QWEN4_HASH_VERIFY_PASSED"