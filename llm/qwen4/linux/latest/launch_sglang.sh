#!/usr/bin/env bash
# Launch SGLang 1.0.1 serving Qwen4-35B-A3B BF16 on an RTX PRO 6000 96GB (SM120),
# then wait for /health. Uses the official RTX PRO 6000 BF16 + MTP recipe.
# PRINT_ONLY=1 prints the launch command without starting the server (for CI checks).
set -euo pipefail
export PATH="/root/sglang-env/bin:/usr/local/cuda/bin:/usr/local/nvidia/bin:${PATH:-/usr/bin:/bin}"
export CUDA_VISIBLE_DEVICES="${CUDA_VISIBLE_DEVICES:-0}"
export MAX_JOBS="${MAX_JOBS:-8}"

VENV_DIR="${VENV_DIR:-/root/sglang-env}"
MODEL_DIR="${MODEL_DIR:-/root/autodl-tmp/models/Qwen4-35B-A3B}"
SERVED_NAME="${SERVED_NAME:-qwen4-35b-a3b}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-30000}"
LOGDIR="${LOGDIR:-/root/autodl-tmp}"
LOGFILE="${LOGFILE:-$LOGDIR/sglang_qwen4.log}"
PIDFILE="${PIDFILE:-$LOGDIR/sglang_qwen4.pid}"
KEYFILE="${KEYFILE:-/root/.config/qwen4_api_key}"
MAX_RUNNING_REQUESTS="${MAX_RUNNING_REQUESTS:-48}"
WAIT_READY="${WAIT_READY:-1}"
READY_TIMEOUT="${READY_TIMEOUT:-3600}"
PRINT_ONLY="${PRINT_ONLY:-0}"

SGLANG_BIN="$VENV_DIR/bin/sglang"
SGLANG_ARGS=(
  serve "$MODEL_DIR"
  --served-model-name "$SERVED_NAME"
  --trust-remote-code
  --tp 1
  --qsa-indexer-dtype fp8_e4m3
  --linear-attn-prefill-backend flashinfer
  --linear-attn-decode-backend flashinfer
  --mamba-ssm-dtype bfloat16
  --speculative-algorithm NEXTN
  --speculative-num-steps 3
  --speculative-eagle-topk 1
  --speculative-num-draft-tokens 4
  --max-running-requests "$MAX_RUNNING_REQUESTS"
  --reasoning-parser auto
  --tool-call-parser auto
  --host "$HOST" --port "$PORT"
)

if [[ "$PRINT_ONLY" == "1" ]]; then
  key="${API_KEY:-}"
  if [[ -z "$key" && -s "$KEYFILE" ]]; then
    key="$(cat "$KEYFILE")"
  fi
  if [[ -z "$key" ]]; then
    key="<API_KEY_FROM_KEYFILE>"
  fi
  CMD=("$SGLANG_BIN" "${SGLANG_ARGS[@]}" --api-key "$key")
  printf '%q ' "${CMD[@]}"
  echo
  exit 0
fi

if [[ ! -d "$MODEL_DIR" ]]; then
  echo "ERROR: model directory missing: $MODEL_DIR (run get_model_qwen4.sh first)" >&2
  exit 1
fi
if [[ ! -x "$SGLANG_BIN" ]]; then
  echo "ERROR: sglang missing in $VENV_DIR (run install_sglang.sh first)" >&2
  exit 1
fi
mkdir -p "$LOGDIR" "$(dirname "$KEYFILE")"

if [[ -z "${API_KEY:-}" ]]; then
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
fi

if [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
  echo "Qwen4 SGLang already running pid=$(cat "$PIDFILE")"
  exit 0
fi
rm -f "$PIDFILE"

CMD=("$SGLANG_BIN" "${SGLANG_ARGS[@]}" --api-key "$API_KEY")
cd /root
nohup setsid "${CMD[@]}" > "$LOGFILE" 2>&1 < /dev/null &
echo $! > "$PIDFILE"
echo "launched qwen4 sglang pid=$(cat "$PIDFILE") log=$LOGFILE"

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