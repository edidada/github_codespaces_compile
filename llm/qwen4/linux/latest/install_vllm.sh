#!/usr/bin/env bash
# Create /root/qwen-env (Python 3.12) and install pinned vLLM 0.36 nightly wheel
# (0.36.0rc1.dev411+g0de17f47d) + transformers 5.26.0 for Qwen4-35B-A3B.
set -euo pipefail
export PATH="/root/miniconda3/bin:/usr/local/cuda/bin:/usr/local/nvidia/bin:${PATH:-/usr/bin:/bin}"

VENV_DIR="${VENV_DIR:-/root/qwen-env}"
WORK_DIR="${WORK_DIR:-/root/autodl-tmp}"
PYPI_INDEX="${PYPI_INDEX:-https://pypi.tuna.tsinghua.edu.cn/simple}"
EXPECTED_VLLM="0.36.0rc1.dev411+g0de17f47d"
WHEEL_NAME="vllm-${EXPECTED_VLLM}-cp311-abi3-manylinux_2_28_x86_64.whl"
WHEEL="${WHEEL:-$WORK_DIR/$WHEEL_NAME}"
WHEEL_URL="${WHEEL_URL:-https://wheels.vllm.ai/0de17f47d85b047f4180db3d5ef06b12ae884fb5/vllm-0.36.0rc1.dev411%2Bg0de17f47d-cp311-abi3-manylinux_2_28_x86_64.whl}"
WHEEL_SIZE="240064806"
WHEEL_SHA256="fe893bcb0e4bac6a80e53f1b9f172bea85e6074aa37278b1f605de88b9ebbda4"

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

mkdir -p "$WORK_DIR"
if [[ ! -f "$WHEEL" || "$(stat -c%s "$WHEEL" 2>/dev/null || echo 0)" != "$WHEEL_SIZE" ]]; then
  echo "[$(date +%T)] download vLLM nightly wheel ($WHEEL_SIZE bytes)"
  curl -fL --retry 5 --retry-delay 5 -C - --connect-timeout 20 --max-time 3600 -sS -o "$WHEEL" "$WHEEL_URL"
fi
echo "${WHEEL_SHA256}  ${WHEEL}" | sha256sum -c -

if [[ ! -x "$VENV_DIR/bin/python" ]]; then
  echo "[$(date +%T)] create venv $VENV_DIR with $PYTHON312"
  "$UV" venv --python "$PYTHON312" --seed "$VENV_DIR"
fi
rm -rf /root/.cache/uv/.tmp* 2>/dev/null || true

echo "[$(date +%T)] install $WHEEL_NAME + transformers==5.26.0"
if ! "$UV" pip install --python "$VENV_DIR/bin/python" "$WHEEL" \
  --index-url "$PYPI_INDEX" \
  --extra-index-url https://wheels.vllm.ai/nightly \
  --extra-index-url https://download.pytorch.org/whl/cu130 \
  --extra-index-url https://mirrors.aliyun.com/pytorch-wheels/cu130 \
  "transformers==5.26.0" "flashinfer-python==0.7.7" huggingface_hub openai; then
  echo "[$(date +%T)] uv install failed, fallback to venv pip"
  if [[ ! -x "$VENV_DIR/bin/pip" ]]; then
    "$VENV_DIR/bin/python" -m ensurepip --upgrade
  fi
  "$VENV_DIR/bin/pip" install "$WHEEL" \
    -i "$PYPI_INDEX" \
    --extra-index-url https://wheels.vllm.ai/nightly \
    --extra-index-url https://download.pytorch.org/whl/cu130 \
    --extra-index-url https://mirrors.aliyun.com/pytorch-wheels/cu130 \
    "transformers==5.26.0" "flashinfer-python==0.7.7" huggingface_hub openai
fi

echo "[$(date +%T)] verify"
"$VENV_DIR/bin/python" -V
"$VENV_DIR/bin/vllm" --version
"$VENV_DIR/bin/python" - "$EXPECTED_VLLM" <<'PY'
import importlib.metadata as m
import sys

want = sys.argv[1]
got = m.version("vllm")
print("vllm", got)
if got != want:
    raise SystemExit(f"vllm version mismatch: got={got} want={want}")
allowed = {"transformers": "5.26.0"}
for pkg in ("torch", "transformers", "tokenizers", "huggingface-hub", "openai", "flashinfer-python"):
    try:
        ver = m.version(pkg)
        print(pkg, ver)
        if pkg in allowed and ver != allowed[pkg]:
            raise SystemExit(f"{pkg} version mismatch: got={ver} want={allowed[pkg]}")
    except m.PackageNotFoundError:
        print(pkg, "not installed")
import torch
print("torch", torch.__version__, "cuda", torch.version.cuda)
print("cuda_available", torch.cuda.is_available())
if torch.cuda.is_available():
    print("gpu", torch.cuda.get_device_name(0), torch.cuda.get_device_capability(0))
try:
    from transformers import Qwen4ExpConfig, Qwen4ExpTextConfig  # noqa: F401
    print("qwen4_exp_config_import=ok")
except Exception as e:
    print("qwen4_exp_config_import=warning", repr(e))
PY

if [[ "${CLEAN_UV_CACHE:-1}" == "1" ]]; then
  rm -rf /root/.cache/uv
fi
df -h / "$VENV_DIR" 2>/dev/null | tail -n +1 || true
echo "INSTALL_VLLM_FINISHED version=$EXPECTED_VLLM"