#!/usr/bin/env bash
# Launch vLLM 0.36 nightly serving Qwen4-35B-A3B BF16 on RTX PRO 6000 96GB, then wait for /health.
# MAX_JOBS=8 avoids FlashInfer JIT parallel nvcc OOM; --max-num-seqs 64 avoids
# default 1024 exceeding Mamba cache blocks (961).
set -euo pipefail
export PATH="/root/qwen-env/bin:/usr/local/cuda/bin:/usr/local/nvidia/bin:${PATH:-/usr/bin:/bin}"
export CUDA_VISIBLE_DEVICES="${CUDA_VISIBLE_DEVICES:-0}"
export VLLM_ENGINE_READY_TIMEOUT_S="${VLLM_ENGINE_READY_TIMEOUT_S:-3600}"
export MAX_JOBS="${MAX_JOBS:-8}"

VENV_DIR="${VENV_DIR:-/root/qwen-env}"
MODEL_DIR="${MODEL_DIR:-/root/autodl-tmp/models/Qwen4-35B-A3B}"
SERVED_NAME="${SERVED_NAME:-qwen4-35b-a3b}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-8000}"
LOGDIR="${LOGDIR:-/root/autodl-tmp}"
LOGFILE="${LOGFILE:-$LOGDIR/qwen4_vllm.log}"
PIDFILE="${PIDFILE:-$LOGDIR/qwen4_vllm.pid}"
KEYFILE="${KEYFILE:-/root/.config/qwen4_api_key}"
WAIT_READY="${WAIT_READY:-1}"
READY_TIMEOUT="${READY_TIMEOUT:-3600}"

if [[ ! -d "$MODEL_DIR" ]]; then
  echo "ERROR: model directory missing: $MODEL_DIR (run get_model_qwen4.sh first)" >&2
  exit 1
fi
if [[ ! -x "$VENV_DIR/bin/vllm" ]]; then
  echo "ERROR: vllm missing in $VENV_DIR (run install_vllm.sh first)" >&2
  exit 1
fi
mkdir -p "$LOGDIR" "$(dirname "$KEYFILE")"

if [[ ! -s "$KEYFILE" ]]; then
  umask 077
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 24 > "$KEYFILE"
  else
    "$VENV_DIR/bin/python" -c 'import secrets; print(secrets.token_hex(24))' > "$KEYFILE"
  fi
  chmod 600 "$KEYFILE"
fi
API_KEY="$(cat "$KEYFILE")"

if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  echo "Qwen4 vLLM already running pid=$(cat "$PIDFILE")"
  exit 0
fi
rm -f "$PIDFILE"

cd /root
nohup setsid "$VENV_DIR/bin/vllm" serve "$MODEL_DIR" \
  --served-model-name "$SERVED_NAME" \
  --host "$HOST" --port "$PORT" \
  --trust-remote-code \
  --dtype bfloat16 \
  --tensor-parallel-size 1 \
  --max-model-len auto \
  --max-num-seqs 64 \
  --gpu-memory-utilization 0.92 \
  --enable-prefix-caching \
  --disable-flashinfer-autotune \
  --kv-cache-dtype nvfp4 \
  --attention-config.indexer_kv_dtype fp8 \
  --enable-auto-tool-choice \
  --tool-call-parser qwen4 \
  --reasoning-parser qwen4 \
  --speculative-config '{"method":"mtp","num_speculative_tokens":3,"index_share_for_mtp_iteration":true,"draft_lm_head_quantization":"nvfp4"}' \
  --api-key "$API_KEY" \
  > "$LOGFILE" 2>&1 < /dev/null &
echo $! > "$PIDFILE"
echo "launched qwen4 vllm pid=$(cat "$PIDFILE") log=$LOGFILE"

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
      tail -80 "$LOGFILE" || true
      exit 1
    fi
    sleep 5
  done
  echo "ERROR: vLLM not ready within ${READY_TIMEOUT}s" >&2
  tail -80 "$LOGFILE" || true
  exit 1
fi