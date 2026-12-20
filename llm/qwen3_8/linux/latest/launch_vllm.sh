#!/usr/bin/env bash
# Launch vLLM 0.35.0 serving Qwen3.8-27B BF16 on a single GPU, then wait for /health.
set -euo pipefail
export PATH="/root/qwen-env/bin:/usr/local/cuda/bin:/usr/local/nvidia/bin:${PATH:-/usr/bin:/bin}"
export CUDA_VISIBLE_DEVICES="${CUDA_VISIBLE_DEVICES:-0}"

VENV_DIR="${VENV_DIR:-/root/qwen-env}"
MODEL_DIR="${MODEL_DIR:-/root/autodl-tmp/models/Qwen3.8-27B}"
SERVED_NAME="${SERVED_NAME:-qwen-coder}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-8000}"
LOGDIR="${LOGDIR:-/root/autodl-tmp}"
LOGFILE="${LOGFILE:-$LOGDIR/vllm.log}"
PIDFILE="${PIDFILE:-$LOGDIR/vllm.pid}"
API_KEY="${API_KEY:-sk-test}"
WAIT_READY="${WAIT_READY:-1}"
READY_TIMEOUT="${READY_TIMEOUT:-1800}"

if [[ ! -d "$MODEL_DIR" ]]; then
  echo "ERROR: model directory missing: $MODEL_DIR (run get_model_qwen3_8.sh first)" >&2
  exit 1
fi
if [[ ! -x "$VENV_DIR/bin/vllm" ]]; then
  echo "ERROR: vllm missing in $VENV_DIR (run install_vllm.sh first)" >&2
  exit 1
fi
mkdir -p "$LOGDIR"

if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  echo "vLLM already running pid=$(cat "$PIDFILE")"
  exit 0
fi
rm -f "$PIDFILE"

cd /root
nohup setsid "$VENV_DIR/bin/vllm" serve "$MODEL_DIR" \
  --served-model-name "$SERVED_NAME" \
  --host "$HOST" --port "$PORT" \
  --dtype bfloat16 --tensor-parallel-size 1 \
  --gpu-memory-utilization 0.92 \
  --max-model-len 32768 --max-num-batched-tokens 4096 --max-num-seqs 4 \
  --limit-mm-per-prompt '{"image":0,"video":0}' \
  --enable-auto-tool-choice --tool-call-parser qwen3_xml \
  --reasoning-parser qwen3 \
  --api-key "$API_KEY" \
  > "$LOGFILE" 2>&1 < /dev/null &
echo $! > "$PIDFILE"
echo "launched qwen3.8 vllm pid=$(cat "$PIDFILE") log=$LOGFILE"

if [[ "$WAIT_READY" == "1" ]]; then
  deadline=$(( $(date +%s) + READY_TIMEOUT ))
  while [[ "$(date +%s)" -lt "$deadline" ]]; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${HOST}:${PORT}/health" || true)"
    if [[ "$code" == "200" ]]; then
      echo "health=200 ready"
      exit 0
    fi
    if ! kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
      echo "ERROR: vLLM process exited before becoming ready" >&2
      tail -60 "$LOGFILE" || true
      exit 1
    fi
    sleep 5
  done
  echo "ERROR: vLLM not ready within ${READY_TIMEOUT}s" >&2
  tail -60 "$LOGFILE" || true
  exit 1
fi