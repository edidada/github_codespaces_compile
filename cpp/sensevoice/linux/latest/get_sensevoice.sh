#!/usr/bin/env bash
# SenseVoice（QwenAudio/SenseVoice，阿里开源多语种 ASR/情感/事件模型）Linux x86_64 C++ 运行时构建。
# 上游 runtime/llama.cpp 通过 CMake FetchContent 固定 llama.cpp commit，构建：
#   - llama-funasr-sensevoice：SenseVoiceSmall GGUF 推理 CLI
#   - llama-funasr-vad：FSMN-VAD GGUF 语音活动检测 CLI
#   - sensevoice-server：OpenAI 兼容 HTTP/WebSocket 服务
# 构建流程不下载任何模型权重：
#   1. 克隆 main，读取 commit
#   2. CMake Release 配置并编译全部目标
#   3. ctest 运行上游模型无关单元测试、server contract 与 Python 流式客户端测试
#   4. 校验 ELF 产物并归档二进制、LICENSE、日志、VERSION/COMMIT/sha256sums
set -euo pipefail

NAME='sensevoice'
REPO_URL='https://github.com/QwenAudio/SenseVoice.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/SenseVoice"
BUILD_DIR="$WORK_DIR/build"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run() {
    local step="$1"; shift
    local logf="$LOG_DIR/${step}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${step}: $*"
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${step} 失败（exit=${rc}），日志末尾 ----" >&2
        tail -n 260 "$logf" >&2 || true
        die "步骤 ${step} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${step}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
cmake --version | sed -n '1p'
c++ --version | sed -n '1p'
python3 --version
if command -v ninja >/dev/null 2>&1; then ninja --version; fi
for p in git cmake c++ python3 sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 取源码 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="${SHORT_COMMIT}"
log "version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. CMake 配置与编译 ===="
if command -v ninja >/dev/null 2>&1; then
    run configure cmake -S "$SRC_DIR/runtime/llama.cpp" -B "$BUILD_DIR" -G Ninja -DCMAKE_BUILD_TYPE=Release
else
    run configure cmake -S "$SRC_DIR/runtime/llama.cpp" -B "$BUILD_DIR" -DCMAKE_BUILD_TYPE=Release
fi
run build cmake --build "$BUILD_DIR" --parallel 2

echo "==== 3. 模型无关测试 ===="
run ctest ctest --test-dir "$BUILD_DIR" --output-on-failure
grep -q '100% tests passed, 0 tests failed' "$LOG_DIR/ctest.log" || { tail -n 80 "$LOG_DIR/ctest.log" >&2; die "ctest 未全部通过"; }
run server-contract env BIN_DIR="$BUILD_DIR/bin" bash "$SRC_DIR/runtime/llama.cpp/tests/run_server_contract.sh"
grep -q '0 failed' "$LOG_DIR/server-contract.log" || { cat "$LOG_DIR/server-contract.log" >&2; die "server contract 未通过"; }
run file-client python3 -O "$SRC_DIR/runtime/llama.cpp/tests/test_stream_client.py" -v
grep -q '^OK' "$LOG_DIR/file-client.log" || { tail -n 80 "$LOG_DIR/file-client.log" >&2; die "stream client 测试未通过"; }

echo "==== 4. 校验并收集二进制 ===="
for bin in llama-funasr-sensevoice llama-funasr-vad sensevoice-server; do
    [ -x "$BUILD_DIR/bin/$bin" ] || die "缺少编译产物 $bin"
    cp "$BUILD_DIR/bin/$bin" "$ART_DIR/"
done
cat > "$WORK_DIR/check_bins.py" <<'PY'
import pathlib
import sys

art = pathlib.Path(sys.argv[1])
for name in ("llama-funasr-sensevoice", "llama-funasr-vad", "sensevoice-server"):
    path = art / name
    data = path.read_bytes()
    print(f"{name}: bytes={len(data)} magic={data[:4].hex()}")
    assert data[:4] == b"\x7fELF", f"not ELF: {path}"
    assert path.stat().st_mode & 0o111, f"not executable: {path}"
print("PASS: SenseVoice runtime ELF binaries verified")
PY
run binary-check python3 "$WORK_DIR/check_bins.py" "$ART_DIR"
grep -q 'PASS: SenseVoice runtime ELF binaries verified' "$LOG_DIR/binary-check.log" || die "二进制校验失败"

echo "==== 5. 打包产物 ===="
cp "$SRC_DIR/LICENSE" "$ART_DIR/LICENSE" 2>/dev/null || true
cp "$SRC_DIR/MODEL_LICENSE.md" "$ART_DIR/MODEL_LICENSE.md" 2>/dev/null || true
cp "$SRC_DIR/runtime/llama.cpp/README.md" "$ART_DIR/README.runtime.md" 2>/dev/null || true

{
    echo "==== configure (tail) ===="
    tail -n 60 "$LOG_DIR/configure.log"
    echo "==== build (tail) ===="
    tail -n 80 "$LOG_DIR/build.log"
    echo "==== ctest ===="
    cat "$LOG_DIR/ctest.log"
    echo "==== server contract ===="
    cat "$LOG_DIR/server-contract.log"
    echo "==== stream client tests ===="
    cat "$LOG_DIR/file-client.log"
    echo "==== binary check ===="
    cat "$LOG_DIR/binary-check.log"
    echo "PASS: SenseVoice C++ runtime built + ctest + server contract + stream client verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=QwenAudio/SenseVoice
component=runtime/llama.cpp
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
host=$(uname -s)-$(uname -m)
cmake=$(cmake --version | sed -n '1p')
compiler=$(c++ --version | sed -n '1p')
binaries=llama-funasr-sensevoice,llama-funasr-vad,sensevoice-server
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 6. 归档校验 ===="
for bin in llama-funasr-sensevoice llama-funasr-vad sensevoice-server; do
    [ -s "$ART_DIR/$bin" ] || die "artifact 缺少 $bin"
done
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: SenseVoice 运行时构建完成（commit=${SHORT_COMMIT}）"
