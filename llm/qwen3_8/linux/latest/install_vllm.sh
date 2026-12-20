#!/usr/bin/env bash
# Create /root/qwen-env (Python 3.12) and install pinned vLLM 0.35.0 + OpenAI client deps.
set -euo pipefail
export PATH="/root/miniconda3/bin:/usr/local/cuda/bin:/usr/local/nvidia/bin:${PATH:-/usr/bin:/bin}"

VENV_DIR="${VENV_DIR:-/root/qwen-env}"
VLLM_VERSION="${VLLM_VERSION:-0.35.0}"
PYPI_INDEX="${PYPI_INDEX:-https://pypi.tuna.tsinghua.edu.cn/simple}"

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

if [[ ! -x "$VENV_DIR/bin/python" ]]; then
  echo "[$(date +%T)] create venv $VENV_DIR with $PYTHON312"
  "$UV" venv --python "$PYTHON312" --seed "$VENV_DIR"
fi

rm -rf /root/.cache/uv/.tmp* 2>/dev/null || true

echo "[$(date +%T)] install vllm==$VLLM_VERSION from $PYPI_INDEX"
if ! "$UV" pip install --python "$VENV_DIR/bin/python" \
  --index-url "$PYPI_INDEX" \
  "vllm==$VLLM_VERSION" huggingface_hub openai; then
  echo "[$(date +%T)] uv install failed, fallback to venv pip"
  if [[ ! -x "$VENV_DIR/bin/pip" ]]; then
    "$VENV_DIR/bin/python" -m ensurepip --upgrade
  fi
  "$VENV_DIR/bin/pip" install -i "$PYPI_INDEX" "vllm==$VLLM_VERSION" huggingface_hub openai
fi

echo "[$(date +%T)] verify"
"$VENV_DIR/bin/python" -V
"$VENV_DIR/bin/vllm" --version
"$VENV_DIR/bin/python" - "$VLLM_VERSION" <<'PY'
import importlib.metadata as m
import sys

want = sys.argv[1]
got = m.version("vllm")
print("vllm", got)
if got != want:
    raise SystemExit(f"vllm version mismatch: got={got} want={want}")
for pkg in ("transformers", "tokenizers", "huggingface-hub", "openai", "flashinfer-python"):
    try:
        print(pkg, m.version(pkg))
    except m.PackageNotFoundError:
        print(pkg, "not installed")
import torch
print("torch", torch.__version__, "cuda", torch.version.cuda)
print("cuda_available", torch.cuda.is_available())
if torch.cuda.is_available():
    print("gpu", torch.cuda.get_device_name(0), torch.cuda.get_device_capability(0))
PY

if [[ "${CLEAN_UV_CACHE:-1}" == "1" ]]; then
  rm -rf /root/.cache/uv
fi
df -h / "$VENV_DIR" 2>/dev/null | tail -n +1 || true
echo "INSTALL_VLLM_FINISHED version=$VLLM_VERSION"