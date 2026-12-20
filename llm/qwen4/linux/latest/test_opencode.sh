#!/usr/bin/env bash
# Configure OpenCode for Qwen4-35B-A3B vLLM endpoint and run a FastAPI Todo CRUD + pytest task.
set -euo pipefail
export PATH="/root/.opencode/bin:/root/node/bin:${PATH:-/usr/bin:/bin}"
export HOME="${HOME:-/root}"

if [[ -z "${PYTHON_BIN:-}" ]]; then
  if [[ -x /root/qwen-env/bin/python ]]; then PYTHON_BIN=/root/qwen-env/bin/python; else PYTHON_BIN="$(command -v python3)"; fi
fi
OPENCODE_BIN="${OPENCODE_BIN:-/root/.opencode/bin/opencode}"
CFG="${OPENCODE_CONFIG:-/root/.config/opencode/opencode.json}"
KEYFILE="${KEYFILE:-/root/.config/qwen4_api_key}"
TASK_DIR="${TASK_DIR:-/root/oc-qwen4-task}"
LOG="${LOG:-/root/autodl-tmp/opencode_qwen4_test.log}"
BASE_URL="${BASE_URL:-http://127.0.0.1:8000/v1}"
OC_MODEL="${OC_MODEL:-vllm/qwen4-35b-a3b}"
OC_TIMEOUT="${OC_TIMEOUT:-900}"
SYS_PY="${SYS_PY:-/root/miniconda3/bin/python}"
PROMPT="${PROMPT:-在当前目录实现一个 FastAPI 待办事项（Todo）CRUD 服务，并编写 pytest 测试。要求：1）app.py：提供 POST /todos、GET /todos、GET /todos/{id}、PUT /todos/{id}、DELETE /todos/{id} 接口，使用内存存储（无需数据库），字段 id/title/done；2）tests/test_app.py：使用 fastapi.testclient.TestClient 覆盖创建、列表、查询、更新、完成状态切换、删除及 404 场景；3）使用 /root/miniconda3/bin/python -m pytest -q 运行测试，确保全部通过；如失败请修复直到通过。完成后回复测试结果摘要。}"

if [[ ! -x "$OPENCODE_BIN" ]]; then
  echo "ERROR: opencode not found at $OPENCODE_BIN (run install_opencode.sh first)" >&2
  exit 1
fi
if [[ ! -s "$KEYFILE" ]]; then
  echo "ERROR: API key file missing/empty: $KEYFILE (run launch_vllm.sh first)" >&2
  exit 1
fi
if [[ ! -x "$SYS_PY" ]]; then
  echo "ERROR: system Python missing: $SYS_PY (set SYS_PY)" >&2
  exit 1
fi
API_KEY="${API_KEY:-$(cat "$KEYFILE")}"

if ! "$SYS_PY" -c 'import fastapi, pytest, httpx' >/dev/null 2>&1; then
  echo "[$(date +%T)] install test deps into $SYS_PY"
  "$SYS_PY" -m pip install -q -i "${PIP_INDEX_URL:-https://pypi.tuna.tsinghua.edu.cn/simple}" fastapi uvicorn pytest httpx
fi
"$SYS_PY" -c 'import fastapi, pytest, httpx; print("test_deps OK fastapi", fastapi.__version__, "pytest", pytest.__version__, "httpx", httpx.__version__)'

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
            "name": "vLLM Local Qwen4",
            "options": {
                "baseURL": os.environ["OCFG_BASE_URL"],
                "apiKey": os.environ["OCFG_API_KEY"],
            },
            "models": {
                "qwen4-35b-a3b": {
                    "name": "Qwen4-35B-A3B BF16",
                    "limit": {"context": 1048576, "output": 8192},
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
tail -50 "$LOG" || true
echo "--- files ---"
ls -la "$TASK_DIR"
ls -la "$TASK_DIR/tests" 2>/dev/null || true

pytest_rc=1
if [[ "$rc" -eq 0 && -f "$TASK_DIR/app.py" && -f "$TASK_DIR/tests/test_app.py" ]]; then
  pytest_rc=0
  if ! "$SYS_PY" -m pytest -q; then
    pytest_rc=$?
  fi
else
  echo "missing expected files or opencode failed (exit=$rc)" >&2
fi
if [[ "$rc" -ne 0 || "$pytest_rc" -ne 0 ]]; then
  echo "OPENCODE_TEST_FAILED (opencode_exit=$rc pytest_exit=$pytest_rc)" >&2
  exit 1
fi
echo "OPENCODE_TEST_PASSED"