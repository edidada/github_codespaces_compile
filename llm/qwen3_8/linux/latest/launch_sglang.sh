#!/usr/bin/env bash
# Launch SGLang 1.0.1 serving Qwen3.8-27B BF16 on an RTX PRO 6000 96GB (SM120),
# then wait for /health. Uses the official Qwen3.8-27B BF16 recipe (port 30000).
# PRINT_ONLY=1 prints the launch command without starting the server (for CI checks).
set -euo pipefail
export PATH="/root/sglang-env/bin:/usr/local/cuda/bin:/usr/local/nvidia/bin:${PATH:-/usr/bin:/bin}"
export CUDA_VISIBLE_DEVICES="${CUDA_VISIBLE_DEVICES:-0}"

VENV_DIR="${VENV_DIR:-/root/sglang-env}"
MODEL_DIR="${MODEL_DIR:-/root/autodl-tmp/models/Qwen3.8-27B}"
SERVED_NAME="${SERVED_NAME:-qwen-coder}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-30000}"
LOGDIR="${LOGDIR:-/root/autodl-tmp}"
LOGFILE="${LOGFILE:-$LOGDIR/sglang_qwen3_8.log}"
PIDFILE="${PIDFILE:-$LOGDIR/sglang_qwen3_8.pid}"
API_KEY="${API_KEY:-sk-test}"
KV_CACHE_DTYPE="${KV_CACHE_DTYPE:-fp8_e4m3}"
MEM_FRACTION_STATIC="${MEM_FRACTION_STATIC:-0.85}"
CHUNKED_PREFILL_SIZE="${CHUNKED_PREFILL_SIZE:-2048}"
MAMBA_FULL_MEMORY_RATIO="${MAMBA_FULL_MEMORY_RATIO:-4.59}"
WAIT_READY="${WAIT_READY:-1}"
READY_TIMEOUT="${READY_TIMEOUT:-1800}"
PRINT_ONLY="${PRINT_ONLY:-0}"

SGLANG_BIN="$VENV_DIR/bin/sglang"
SGLANG_ARGS=(
  serve "$MODEL_DIR"
  --served-model-name "$SERVED_NAME"
  --trust-remote-code
  --host "$HOST" --port "$PORT"
  --kv-cache-dtype "$KV_CACHE_DTYPE"
  --mem-fraction-static "$MEM_FRACTION_STATIC"
  --attention-backend flashinfer
  --chunked-prefill-size "$CHUNKED_PREFILL_SIZE"
  --reasoning-parser qwen3
  --tool-call-parser qwen3_coder
  --mamba-full-memory-ratio "$MAMBA_FULL_MEMORY_RATIO"
  --mamba-radix-cache-strategy extra_buffer
  --mamba-ssm-dtype float32
)
CMD=("$SGLANG_BIN" "${SGLANG_ARGS[@]}" --api-key "$API_KEY")

if [[ "$PRINT_ONLY" == "1" ]]; then
  printf '%q ' "${CMD[@]}"
  echo
  exit 0
fi

if [[ ! -d "$MODEL_DIR" ]]; then
  echo "ERROR: model directory missing: $MODEL_DIR (run get_model_qwen3_8.sh first)" >&2
  exit 1
fi
if [[ ! -x "$SGLANG_BIN" ]]; then
  echo "ERROR: sglang missing in $VENV_DIR (run install_sglang.sh first)" >&2
  exit 1
fi
mkdir -p "$LOGDIR"

if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  echo "SGLang already running pid=$(cat "$PIDFILE")"
  exit 0
fi
rm -f "$PIDFILE"

cd /root
nohup setsid "${CMD[@]}" > "$LOGFILE" 2>&1 < /dev/null &
echo $! > "$PIDFILE"
echo "launched qwen3.8 sglang pid=$(cat "$PIDFILE") log=$LOGFILE"

if [[ "$WAIT_READY" == "1" ]]; then
  deadline=$(( $(date +%s) + READY_TIMEOUT ))
  while [[ "$(date +%s)" -lt "$deadline" ]]; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${HOST}:${PORT}/health" || true)"
    if [[ "$code" == "200" ]]; then
      echo "health=200 ready"
      exit 0
    fi
    if ! kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
      echo "ERROR: SGLang process exited before becoming ready" >&2
      tail -80 "$LOGFILE" || true
      exit 1
    fi
    sleep 5
  done
  echo "ERROR: SGLang not ready within ${READY_TIMEOUT}s" >&2
  tail -80 "$LOGFILE" || true
  exit 1
fi