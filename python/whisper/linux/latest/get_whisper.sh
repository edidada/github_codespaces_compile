#!/usr/bin/env bash
# openai/whisper（OpenAI Whisper Python 参考实现）Linux x86_64 源码构建。
# 上游使用 setuptools/pyproject，提供 openai-whisper 发行包与 whisper CLI。
# 构建流程：
#   1. 克隆 main，从 whisper/version.py 解析版本
#   2. uv build 产出 wheel 与 sdist
#   3. uvx twine check --strict 校验包元数据，检查 wheel 内资源文件
#   4. 独立 venv 安装 CPU PyTorch 与 wheel，pip check
#   5. 运行上游离线测试（normalizer/tokenizer/timing，不下载模型权重）
#      以及 whisper --help 冒烟
#   6. 归档 wheel/sdist、冒烟日志、VERSION/COMMIT/sha256sums
set -euo pipefail

NAME='whisper'
REPO_URL='https://github.com/openai/whisper.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/whisper"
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
VERSION="$(python3 - <<'PY'
import re

text = open("whisper/version.py", encoding="utf-8").read()
match = re.search(r'__version__\s*=\s*"([^"]+)"', text)
if not match:
    raise SystemExit("cannot parse whisper/version.py")
print(match.group(1))
PY
)"
[ -n "$VERSION" ] || die "无法从 whisper/version.py 解析版本"
log "version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 构建 wheel 与 sdist ===="
run build uv build --out-dir "$DIST_DIR"
WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name 'openai_whisper-*.whl' | head -n 1)"
SDIST="$(find "$DIST_DIR" -maxdepth 1 -name 'openai_whisper-*.tar.gz' | head -n 1)"
[ -n "$WHEEL" ] && [ -s "$WHEEL" ] || die "缺少 openai_whisper wheel"
[ -n "$SDIST" ] && [ -s "$SDIST" ] || die "缺少 openai_whisper sdist"
log "wheel=$(basename "$WHEEL") sdist=$(basename "$SDIST")"

echo "==== 3. 校验发行包元数据 ===="
run twine-check bash -c 'uvx twine check --strict "$1"/*' _ "$DIST_DIR"
grep -q 'PASSED' "$LOG_DIR/twine-check.log" || { cat "$LOG_DIR/twine-check.log" >&2; die "twine check 未输出 PASSED"; }
run wheel-list python3 -m zipfile -l "$WHEEL"
for path in \
    'whisper/assets/mel_filters.npz' \
    'whisper/assets/gpt2.tiktoken' \
    'whisper/assets/multilingual.tiktoken' \
    'whisper/normalizers/english.json'; do
    grep -q "$path" "$LOG_DIR/wheel-list.log" || die "wheel 缺少 ${path}"
done
grep -q 'openai_whisper-.*\.dist-info/entry_points.txt' "$LOG_DIR/wheel-list.log" || die "wheel 缺少 entry_points.txt"

echo "==== 4. 独立 venv 安装 wheel ===="
run create-venv uv venv "$RUN_VENV_DIR" --python "$(command -v python3)"
[ -x "$RUN_VENV_DIR/bin/python" ] || die "uv venv 未创建运行环境"
run install-torch uv pip install --python "$RUN_VENV_DIR/bin/python" \
    --index-url https://download.pytorch.org/whl/cpu "torch==2.8.0"
run install-wheel uv pip install --python "$RUN_VENV_DIR/bin/python" "$WHEEL"
run install-test-deps uv pip install --python "$RUN_VENV_DIR/bin/python" pytest scipy
run pip-check uv pip check --python "$RUN_VENV_DIR/bin/python"
run freeze bash -c 'uv pip freeze --python "$1" > "$2"' _ "$RUN_VENV_DIR/bin/python" "$LOG_DIR/installed-packages.txt"

echo "==== 5. 冒烟验证 ===="
cat > "$WORK_DIR/smoke.py" <<'PY'
import importlib.metadata as md
import sys

import torch
import whisper

print("torch", torch.__version__, "cuda", torch.cuda.is_available())
print("whisper", whisper.__version__, md.version("openai-whisper"), whisper.__file__)
assert not torch.cuda.is_available(), "expected CPU-only torch"
assert getattr(whisper, "__version__", "") == sys.argv[1], (
    whisper.__version__,
    sys.argv[1],
)
assert md.version("openai-whisper") == sys.argv[1]
assert "site-packages" in str(whisper.__file__).replace("\\", "/")
models = whisper.available_models()
print("models", len(models), ",".join(models))
assert len(models) >= 12 and "tiny" in models and "large-v3" in models
from whisper.normalizers import EnglishTextNormalizer

normalized = EnglishTextNormalizer()("Let's test 10km")
print("normalizer:", normalized)
assert "let us" in normalized and "10 km" in normalized
print("PASS: OpenAI Whisper import, bundled assets, model registry and normalizer verified")
PY
run import-check bash -c 'cd /tmp && "$1" "$2" "$3"' _ \
    "$RUN_VENV_DIR/bin/python" "$WORK_DIR/smoke.py" "$VERSION"
grep -q 'PASS: OpenAI Whisper import' "$LOG_DIR/import-check.log" || { cat "$LOG_DIR/import-check.log" >&2; die "whisper 导入冒烟未通过"; }
run pytest bash -c 'cd /tmp && "$1" -m pytest -q -m "not requires_cuda" "$2/tests/test_normalizer.py" "$2/tests/test_tokenizer.py" "$2/tests/test_timing.py"' _ \
    "$RUN_VENV_DIR/bin/python" "$SRC_DIR"
grep -q 'passed' "$LOG_DIR/pytest.log" || { cat "$LOG_DIR/pytest.log" >&2; die "whisper 离线测试未通过"; }
run cli-help bash -c 'cd /tmp && "$1" --help' _ "$RUN_VENV_DIR/bin/whisper"
grep -q -- '--model' "$LOG_DIR/cli-help.log" || die "whisper --help 缺少 --model"
grep -q -- '--output_format' "$LOG_DIR/cli-help.log" || die "whisper --help 缺少 --output_format"

echo "==== 6. 打包产物 ===="
cp "$WHEEL" "$SDIST" "$ART_DIR/"
cp "$LOG_DIR/installed-packages.txt" "$ART_DIR/"
cp "$SRC_DIR/LICENSE" "$ART_DIR/LICENSE" 2>/dev/null || true
cp "$SRC_DIR/README.md" "$ART_DIR/README.md" 2>/dev/null || true

{
    echo "==== build (tail) ===="
    tail -n 80 "$LOG_DIR/build.log"
    echo "==== twine check ===="
    cat "$LOG_DIR/twine-check.log"
    echo "==== pip check ===="
    cat "$LOG_DIR/pip-check.log"
    echo "==== import check ===="
    cat "$LOG_DIR/import-check.log"
    echo "==== pytest ===="
    cat "$LOG_DIR/pytest.log"
    echo "==== cli --help (head) ===="
    sed -n '1,80p' "$LOG_DIR/cli-help.log"
    echo "PASS: OpenAI Whisper wheel/sdist + twine + install + offline tests + CLI verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=openai/whisper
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
runtime=torch-cpu-2.8.0
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 7. 归档校验 ===="
[ -s "$ART_DIR/$(basename "$WHEEL")" ] || die "artifact 缺少 wheel"
[ -s "$ART_DIR/$(basename "$SDIST")" ] || die "artifact 缺少 sdist"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: OpenAI Whisper 源码构建完成（version=${VERSION} commit=${SHORT_COMMIT}）"
