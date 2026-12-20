#!/usr/bin/env bash
# OpenAI-compatible API smoke test for Qwen4-35B-A3B (reads API key from /root/.config/qwen4_api_key).
set -euo pipefail
export PATH="/root/qwen-env/bin:/usr/local/cuda/bin:${PATH:-/usr/bin:/bin}"

if [[ -z "${PYTHON_BIN:-}" ]]; then
  if [[ -x /root/qwen-env/bin/python ]]; then PYTHON_BIN=/root/qwen-env/bin/python; else PYTHON_BIN="$(command -v python3)"; fi
fi
KEYFILE="${KEYFILE:-/root/.config/qwen4_api_key}"
if [[ -z "${API_KEY:-}" ]]; then
  if [[ ! -s "$KEYFILE" ]]; then
    echo "ERROR: API key file missing/empty: $KEYFILE (run launch_vllm.sh first)" >&2
    exit 1
  fi
  API_KEY="$(cat "$KEYFILE")"
fi
export TEST_BASE_URL="${BASE_URL:-http://127.0.0.1:8000/v1}"
export TEST_API_KEY="$API_KEY"
export TEST_MODEL="${MODEL_NAME:-qwen4-35b-a3b}"

"$PYTHON_BIN" - <<'PY'
import json
import os
import sys
import time
import urllib.error
import urllib.request

BASE = os.environ["TEST_BASE_URL"].rstrip("/")
KEY = os.environ["TEST_API_KEY"]
MODEL = os.environ["TEST_MODEL"]
HDRS = {"Authorization": f"Bearer {KEY}", "Content-Type": "application/json"}
failures = []


def request(method, path, payload=None, headers=None, timeout=600):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(BASE + path, data=data, headers=headers or HDRS, method=method)
    t0 = time.time()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode()), time.time() - t0
    except urllib.error.HTTPError as e:
        body = e.read().decode(errors="replace")
        try:
            body = json.loads(body)
        except Exception:
            pass
        return e.code, body, time.time() - t0


def check(cond, message):
    print(("PASS " if cond else "FAIL ") + message)
    if not cond:
        failures.append(message)


st, body, _ = request("GET", "/models", headers={"Content-Type": "application/json"})
check(st == 401, f"/v1/models without auth -> {st} (expect 401)")

st, body, dt = request("GET", "/models")
ids = [m.get("id") for m in body.get("data", [])] if isinstance(body, dict) else []
check(st == 200 and MODEL in ids, f"/v1/models with auth -> {st}, ids={ids}")

base_payload = {
    "model": MODEL,
    "messages": [{"role": "user", "content": "用一句话回答：1+1等于几？"}],
    "max_tokens": 128,
    "temperature": 0,
    "chat_template_kwargs": {"enable_thinking": False},
}

st, body, dt = request("POST", "/chat/completions", base_payload)
content = ""
reasoning = ""
if isinstance(body, dict) and body.get("choices"):
    msg = body["choices"][0].get("message", {})
    content = msg.get("content") or ""
    reasoning = msg.get("reasoning") or msg.get("reasoning_content") or ""
check(st == 200 and bool(content.strip()), f"non-stream no-think -> HTTP {st}, {dt:.2f}s, content={content[:80]!r}")

thinking_payload = dict(base_payload, max_tokens=512)
thinking_payload.pop("chat_template_kwargs", None)
st, body, dt = request("POST", "/chat/completions", thinking_payload)
msg = body["choices"][0].get("message", {}) if isinstance(body, dict) and body.get("choices") else {}
content = msg.get("content") or ""
reasoning = msg.get("reasoning") or msg.get("reasoning_content") or ""
usage = body.get("usage", {}) if isinstance(body, dict) else {}
check(st == 200 and bool(content.strip()),
      f"default thinking -> HTTP {st}, {dt:.2f}s, message.reasoning_len={len(reasoning)}, usage={usage}")

stream_payload = dict(base_payload, stream=True, stream_options={"include_usage": True})
req = urllib.request.Request(BASE + "/chat/completions", data=json.dumps(stream_payload).encode(),
                             headers=HDRS, method="POST")
first = None
chunks = 0
parts = []
usage = None
t0 = time.time()
try:
    with urllib.request.urlopen(req, timeout=600) as r:
        for raw in r:
            line = raw.decode("utf-8", errors="replace").strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                break
            obj = json.loads(data)
            chunks += 1
            if obj.get("usage"):
                usage = obj["usage"]
            for ch in obj.get("choices", []):
                txt = (ch.get("delta") or {}).get("content")
                if txt:
                    if first is None:
                        first = time.time() - t0
                    parts.append(txt)
except Exception as e:
    print("stream error:", repr(e))
check(chunks > 0 and bool("".join(parts).strip()),
      f"stream chat chunks={chunks} first_content_at={first} content={''.join(parts)[:60]!r}")

code_payload = {
    "model": MODEL,
    "messages": [{"role": "user", "content": "用 Python 写一个函数，计算列表中的所有偶数之和并返回，加上简短注释。"}],
    "max_tokens": 256,
    "temperature": 0,
    "chat_template_kwargs": {"enable_thinking": False},
}
st, body, dt = request("POST", "/chat/completions", code_payload)
content = body["choices"][0]["message"].get("content") or "" if isinstance(body, dict) and body.get("choices") else ""
check(st == 200 and "def " in content, f"code generation -> HTTP {st}, {dt:.2f}s, content={content[:120]!r}")

tool_payload = {
    "model": MODEL,
    "messages": [{"role": "user", "content": "请帮我查一下北京现在的天气"}],
    "tools": [{"type": "function", "function": {
        "name": "get_weather",
        "description": "查询指定城市当前天气",
        "parameters": {"type": "object", "properties": {"city": {"type": "string", "description": "城市名"}}, "required": ["city"]},
    }}],
    "tool_choice": "auto",
    "max_tokens": 512,
    "temperature": 0,
    "chat_template_kwargs": {"enable_thinking": False},
}
st, body, dt = request("POST", "/chat/completions", tool_payload)
msg = body["choices"][0]["message"] if isinstance(body, dict) and body.get("choices") else {}
calls = msg.get("tool_calls") or []
check(st == 200 and len(calls) > 0, f"tool calling -> HTTP {st}, calls={json.dumps(calls, ensure_ascii=False)[:200]}")

try:
    from openai import OpenAI
    client = OpenAI(api_key=KEY, base_url=BASE)
    t0 = time.time()
    resp = client.chat.completions.create(
        model=MODEL,
        messages=[{"role": "user", "content": "只回答：2+3=?"}],
        max_tokens=64,
        temperature=0,
        extra_body={"chat_template_kwargs": {"enable_thinking": False}},
    )
    txt = (resp.choices[0].message.content or "").strip()
    check("5" in txt, f"OpenAI SDK -> {time.time() - t0:.2f}s content={txt[:80]!r}")
except Exception as e:
    check(False, f"OpenAI SDK exception: {e!r}")

if failures:
    print(f"API_TEST_FAILED ({len(failures)} failure(s))")
    sys.exit(1)
print("API_TEST_PASSED")
PY