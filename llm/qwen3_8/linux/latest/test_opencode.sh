#!/usr/bin/env bash
# Configure OpenCode for the local Qwen3.8-27B vLLM endpoint and run a small file-creation test.
set -euo pipefail
export PATH="/root/.opencode/bin:/root/node/bin:${PATH:-/usr/bin:/bin}"
export HOME="${HOME:-/root}"

if [[ -z "${PYTHON_BIN:-}" ]]; then
  if [[ -x /root/qwen-env/bin/python ]]; then PYTHON_BIN=/root/qwen-env/bin/python; else PYTHON_BIN="$(command -v python3)"; fi
fi
OPENCODE_BIN="${OPENCODE_BIN:-/root/.opencode/bin/opencode}"
CFG="${OPENCODE_CONFIG:-/root/.config/opencode/opencode.json}"
TASK_DIR="${TASK_DIR:-/tmp/oc-task}"
LOG="${LOG:-/root/autodl-tmp/opencode_test.log}"
API_KEY="${API_KEY:-sk-test}"
BASE_URL="${BASE_URL:-http://127.0.0.1:8000/v1}"
OC_MODEL="${OC_MODEL:-vllm/qwen-coder}"
OC_TIMEOUT="${OC_TIMEOUT:-300}"
PROMPT="${PROMPT:-在当前目录创建 hello.py，让它打印 hello from qwen 以及 1+1 的计算结果}"

if [[ ! -x "$OPENCODE_BIN" ]]; then
  echo "ERROR: opencode not found at $OPENCODE_BIN (run install_opencode.sh first)" >&2
  exit 1
fi
mkdir -p "$(dirname "$CFG")"
if [[ -f "$CFG" ]]; then
  cp -f "$CFG" "$CFG.bak.$(date +%Y%m%d_%H%M%S)"
fi
export OCFG_PATH="$CFG" OCFG_API_KEY="$API_KEY" OCFG_BASE_URL="$BASE_URL" OCFG_MODEL="$OC_MODEL"
"$PYTHON_BIN" - <<'PY'
import json
import os

cfg = {
    "$schema": "https://opencode.ai/config.json",
    "model": os.environ["OCFG_MODEL"],
    "provider": {
        "vllm": {
            "npm": "@ai-sdk/openai-compatible",
            "name": "vLLM Local Qwen",
            "options": {
                "baseURL": os.environ["OCFG_BASE_URL"],
                "apiKey": os.environ["OCFG_API_KEY"],
            },
            "models": {
                "qwen-coder": {
                    "name": "Qwen3.8-27B BF16",
                    "limit": {"context": 32768, "output": 1024},
                }
            },
        }
    },
}
with open(os.environ["OCFG_PATH"], "w", encoding="utf-8") as f:
    json.dump(cfg, f, ensure_ascii=False, indent=2)
    f.write("\n")
PY
chmod 600 "$CFG"

if [[ -n "$TASK_DIR" && "$TASK_DIR" != "/" ]]; then
  rm -rf -- "$TASK_DIR"
fi
mkdir -p "$TASK_DIR" "$(dirname "$LOG")"
cd "$TASK_DIR"

echo "[$(date +%T)] opencode run start model=$OC_MODEL dir=$TASK_DIR"
rc=0
if ! timeout "$OC_TIMEOUT" "$OPENCODE_BIN" run --auto -m "$OC_MODEL" "$PROMPT" > "$LOG" 2>&1; then
  rc=$?
fi
echo "opencode_exit=$rc"
echo "--- log tail ---"
tail -40 "$LOG" || true
echo "--- files ---"
ls -la "$TASK_DIR"
echo "--- hello.py ---"
cat "$TASK_DIR/hello.py" 2>/dev/null || true
if [[ "$rc" -ne 0 || ! -f "$TASK_DIR/hello.py" ]]; then
  echo "OPENCODE_TEST_FAILED (exit=$rc, hello.py present=$([[ -f "$TASK_DIR/hello.py" ]] && echo yes || echo no))" >&2
  exit 1
fi
out="$("$PYTHON_BIN" "$TASK_DIR/hello.py" 2>&1)" || { echo "hello.py execution failed: $out" >&2; exit 1; }
echo "--- hello.py output ---"
echo "$out"
if [[ "$out" != *"hello from qwen"* || "$out" != *"2"* ]]; then
  echo "OPENCODE_TEST_FAILED (unexpected hello.py output)" >&2
  exit 1
fi
echo "OPENCODE_TEST_PASSED"