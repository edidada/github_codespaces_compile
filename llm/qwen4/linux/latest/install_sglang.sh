#!/usr/bin/env bash
# Create /root/sglang-env (Python 3.12) and install pinned SGLang 1.0.1 + OpenAI client.
# SGLang 1.0.1 includes the Qwen4-Exp model implementation (qwen4_exp / qwen4_exp_mtp).
# Usage:
#   bash install_sglang.sh            # install into VENV_DIR
#   CHECK_ONLY=1 bash install_sglang.sh  # CI smoke: verify pinned release exists on PyPI
set -euo pipefail
export PATH="/root/miniconda3/bin:/usr/local/cuda/bin:/usr/local/nvidia/bin:${PATH:-/usr/bin:/bin}"

VENV_DIR="${VENV_DIR:-/root/sglang-env}"
SGLANG_VERSION="${SGLANG_VERSION:-1.0.1}"
PYPI_INDEX="${PYPI_INDEX:-https://pypi.tuna.tsinghua.edu.cn/simple}"
FALLBACK_PYPI_INDEX="${FALLBACK_PYPI_INDEX:-https://pypi.org/simple}"
CHECK_ONLY="${CHECK_ONLY:-0}"

if [[ -z "${PYTHON312:-}" ]]; then
  if [[ -x /root/miniconda3/bin/python3.12 ]]; then
    PYTHON312=/root/miniconda3/bin/python3.12
  elif command -v python3.12 >/dev/null 2>&1; then
    PYTHON312="$(command -v python3.12)"
  elif command -v python3 >/dev/null 2>&1; then
    PYTHON312="$(command -v python3)"
  else
    echo "ERROR: Python 3.12/python3 not found; set PYTHON312" >&2
    exit 1
  fi
fi

if [[ "$CHECK_ONLY" == "1" ]]; then
  "$PYTHON312" - "$SGLANG_VERSION" <<'PY'
import json
import sys
import urllib.request

version = sys.argv[1]
url = f"https://pypi.org/pypi/sglang/{version}/json"
req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
with urllib.request.urlopen(req, timeout=60) as r:
    d = json.load(r)
files = d.get("urls") or []
wheels = [
    u for u in files
    if u.get("filename", "").endswith(".whl")
    and "cp312" in u["filename"]
    and "x86_64" in u["filename"]
]
if not wheels:
    raise SystemExit(f"no cp312 x86_64 wheel for sglang=={version}")
requires = d.get("info", {}).get("requires_dist") or []
key_deps = [
    x for x in requires
    if any(k in x.lower() for k in ("torch==", "transformers==", "flashinfer"))
]
w = wheels[0]
print(f"SGLANG_PYPI_OK version={version} wheel={w['filename']} bytes={w['size']}")
for dep in key_deps[:6]:
    print("dep:", dep)
PY
  echo "SGLANG_CHECK_OK version=$SGLANG_VERSION"
  exit 0
fi

if ! command -v uv >/dev/null 2>&1; then
  echo "[$(date +%T)] install uv"
  if command -v pip >/dev/null 2>&1; then
    pip install -q -U uv
  else
    "$PYTHON312" -m pip install -q -U uv
  fi
fi
UV="$(command -v uv)"
echo "[$(date +%T)] uv=$("$UV" --version)"

if [[ ! -x "$VENV_DIR/bin/python" ]]; then
  echo "[$(date +%T)] create venv $VENV_DIR with $PYTHON312"
  "$UV" venv --python "$PYTHON312" --seed "$VENV_DIR"
fi

rm -rf /root/.cache/uv/.tmp* 2>/dev/null || true

echo "[$(date +%T)] install sglang==$SGLANG_VERSION from $PYPI_INDEX"
install_sglang() {
  local index="$1"
  "$UV" pip install --python "$VENV_DIR/bin/python" --prerelease=allow \
    --index-url "$index" "sglang==$SGLANG_VERSION" openai
}
if ! install_sglang "$PYPI_INDEX"; then
  echo "[$(date +%T)] install failed with $PYPI_INDEX, retry with $FALLBACK_PYPI_INDEX"
  install_sglang "$FALLBACK_PYPI_INDEX"
fi

echo "[$(date +%T)] verify"
"$VENV_DIR/bin/python" -V
"$VENV_DIR/bin/python" - "$SGLANG_VERSION" <<'PY'
import importlib.metadata as m
import sys

want = sys.argv[1]
got = m.version("sglang")
print("sglang", got)
if got != want:
    raise SystemExit(f"sglang version mismatch: got={got} want={want}")
for pkg in ("torch", "transformers", "flashinfer-python", "openai"):
    try:
        print(pkg, m.version(pkg))
    except m.PackageNotFoundError:
        print(pkg, "not installed")
import torch
print("torch", torch.__version__, "cuda", torch.version.cuda)
print("cuda_available", torch.cuda.is_available())
if torch.cuda.is_available():
    print("gpu", torch.cuda.get_device_name(0), torch.cuda.get_device_capability(0))
import sglang
print("sglang_import_ok", getattr(sglang, "__version__", got))
PY

if [[ "${CLEAN_UV_CACHE:-1}" == "1" ]]; then
  rm -rf /root/.cache/uv
fi
df -h / "$VENV_DIR" 2>/dev/null | tail -n +1 || true
echo "INSTALL_SGLANG_FINISHED version=$SGLANG_VERSION"