#!/usr/bin/env bash
# speech-to-speech（huggingface/speech-to-speech）Linux x86_64 Python 源码构建。
# 上游 pyproject.toml 使用 setuptools，提供 speech-to-speech CLI 与 speech_to_speech 库。
# 构建流程参考上游 publish/install-smoke CI：
#   1. 克隆 main，从 pyproject.toml 解析版本
#   2. uv build 产出 wheel 与 sdist
#   3. uvx twine check --strict 校验包元数据与 README
#   4. 独立 venv 安装 wheel（解析全部运行依赖）并 pip check
#   5. 运行上游 tests/install_smoke.py（校验模块导入、默认参数、CLI help 与包数据），
#      不下载模型权重、不调用外部 API
#   6. 归档 wheel/sdist、冒烟日志、VERSION/COMMIT/sha256sums
set -euo pipefail

NAME='speech_to_speech'
REPO_URL='https://github.com/huggingface/speech-to-speech.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/speech-to-speech"
DIST_DIR="$WORK_DIR/dist"
RUN_VENV_DIR="$WORK_DIR/run-venv"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$DIST_DIR"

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
        tail -n 240 "$logf" >&2 || true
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
python3 --version
uv --version
git --version
for p in git python3 uv tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(python3 -c "import tomllib; print(tomllib.load(open('pyproject.toml','rb'))['project']['version'])")"
[ -n "$VERSION" ] || die "无法从 pyproject.toml 解析版本"
log "version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 构建 wheel 与 sdist ===="
run build uv build --out-dir "$DIST_DIR"
WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name 'speech_to_speech-*.whl' | head -n 1)"
SDIST="$(find "$DIST_DIR" -maxdepth 1 -name 'speech_to_speech-*.tar.gz' | head -n 1)"
[ -n "$WHEEL" ] && [ -s "$WHEEL" ] || die "缺少 speech_to_speech wheel"
[ -n "$SDIST" ] && [ -s "$SDIST" ] || die "缺少 speech_to_speech sdist"
log "wheel=$(basename "$WHEEL") sdist=$(basename "$SDIST")"

echo "==== 3. 校验发行包元数据 ===="
run twine-check bash -c 'uvx twine check --strict "$1"/*' _ "$DIST_DIR"
grep -q 'PASSED' "$LOG_DIR/twine-check.log" || { cat "$LOG_DIR/twine-check.log" >&2; die "twine check 未输出 PASSED"; }
run wheel-list python3 -m zipfile -l "$WHEEL"
grep -q 'speech_to_speech/TTS/ref_audio.wav' "$LOG_DIR/wheel-list.log" || die "wheel 缺少 TTS/ref_audio.wav"
grep -q 'speech_to_speech/STV/phoneme_viseme_map.json' "$LOG_DIR/wheel-list.log" || die "wheel 缺少 STV/phoneme_viseme_map.json"
grep -q 'speech_to_speech-.*\.dist-info/entry_points.txt' "$LOG_DIR/wheel-list.log" || die "wheel 缺少 entry_points.txt"

echo "==== 4. 独立 venv 安装 wheel ===="
run create-venv uv venv "$RUN_VENV_DIR" --python "$(command -v python3)"
[ -x "$RUN_VENV_DIR/bin/python" ] || die "uv venv 未创建运行环境"
run install-wheel uv pip install --python "$RUN_VENV_DIR/bin/python" "$WHEEL"
run pip-check uv pip check --python "$RUN_VENV_DIR/bin/python"
run freeze bash -c 'uv pip freeze --python "$1" > "$2"' _ "$RUN_VENV_DIR/bin/python" "$LOG_DIR/installed-packages.txt"

echo "==== 5. 冒烟验证 ===="
run install-smoke bash -c 'cd /tmp && export PATH="$1:$PATH" && unset OPENAI_API_KEY SPEECH_TO_SPEECH_SMOKE_EXTRA && "$2" "$3"' _ "$RUN_VENV_DIR/bin" "$RUN_VENV_DIR/bin/python" "$SRC_DIR/tests/install_smoke.py"
grep -q 'speech-to-speech installed package smoke test passed' "$LOG_DIR/install-smoke.log" || { cat "$LOG_DIR/install-smoke.log" >&2; die "install_smoke 未输出通过标记"; }
run cli-help bash -c 'cd /tmp && "$1" --help' _ "$RUN_VENV_DIR/bin/speech-to-speech"
grep -q 'serve' "$LOG_DIR/cli-help.log" || die "speech-to-speech --help 缺少 serve"
grep -q 'talk' "$LOG_DIR/cli-help.log" || die "speech-to-speech --help 缺少 talk"
grep -q 'local' "$LOG_DIR/cli-help.log" || die "speech-to-speech --help 缺少 local"

echo "==== 6. 打包产物 ===="
cp "$WHEEL" "$SDIST" "$ART_DIR/"
cp "$LOG_DIR/installed-packages.txt" "$ART_DIR/"
cp "$SRC_DIR/LICENSE" "$ART_DIR/LICENSE" 2>/dev/null || true
cp "$SRC_DIR/README.md" "$ART_DIR/README.md" 2>/dev/null || true

{
    echo "==== build (tail) ===="
    tail -n 100 "$LOG_DIR/build.log"
    echo "==== twine check ===="
    cat "$LOG_DIR/twine-check.log"
    echo "==== pip check ===="
    cat "$LOG_DIR/pip-check.log"
    echo "==== install smoke ===="
    cat "$LOG_DIR/install-smoke.log"
    echo "==== cli --help ===="
    cat "$LOG_DIR/cli-help.log"
    echo "PASS: speech-to-speech wheel/sdist build + twine + install smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=huggingface/speech-to-speech
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version)
uv=$(uv --version)
wheel=$(basename "$WHEEL")
sdist=$(basename "$SDIST")
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 7. 归档校验 ===="
[ -s "$ART_DIR/$(basename "$WHEEL")" ] || die "artifact 缺少 wheel"
[ -s "$ART_DIR/$(basename "$SDIST")" ] || die "artifact 缺少 sdist"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: speech-to-speech 源码构建完成（version=${VERSION} commit=${SHORT_COMMIT}）"
