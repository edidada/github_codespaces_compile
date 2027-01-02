#!/usr/bin/env bash
# WeNet（wenet-e2e/wenet）Linux x86_64 Python 源码构建。
# 上游使用 setuptools/setup.cfg，提供 wenet 包与 wenet CLI（Paraformer/SenseVoice/Whisper 模型实现）。
# 构建流程：
#   1. 克隆 main，从 setup.cfg 解析版本
#   2. uv build 产出 wheel 与 sdist
#   3. uvx twine check --strict 校验包元数据，检查 wheel 内容
#   4. 独立 venv 预装 CPU PyTorch/torchaudio 后安装 wheel，pip check
#   5. 验证站点包导入、版本、Paraformer/SenseVoice/Whisper 模块以及 wenet --help
#   6. 归档 wheel/sdist、冒烟日志、VERSION/COMMIT/sha256sums
set -euo pipefail

NAME='wenet'
REPO_URL='https://github.com/wenet-e2e/wenet.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/wenet"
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
import configparser

cfg = configparser.ConfigParser()
cfg.read("setup.cfg", encoding="utf-8")
print(cfg.get("metadata", "version").strip())
PY
)"
[ -n "$VERSION" ] || die "无法从 setup.cfg 解析 WeNet 版本"
log "version=${VERSION} commit=${SHORT_COMMIT}"

# 上游 README 为 Markdown 但 setup.cfg 未声明 long_description_content_type，
# 导致 twine check --strict 将其按 reStructuredText 解析而失败；仅修补本地构建副本元数据。
python3 - <<'PY'
from pathlib import Path

path = Path("setup.cfg")
text = path.read_text(encoding="utf-8")
if "long_description_content_type" not in text:
    text = text.replace(
        "[metadata]\n",
        "[metadata]\nlong_description_content_type = text/markdown\n",
        1,
    )
    path.write_text(text, encoding="utf-8")
    print("patched setup.cfg: long_description_content_type=text/markdown")
PY

echo "==== 2. 构建 wheel 与 sdist ===="
run build uv build --out-dir "$DIST_DIR"
WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name 'wenet-*.whl' | head -n 1)"
SDIST="$(find "$DIST_DIR" -maxdepth 1 -name 'wenet-*.tar.gz' | head -n 1)"
[ -n "$WHEEL" ] && [ -s "$WHEEL" ] || die "缺少 wenet wheel"
[ -n "$SDIST" ] && [ -s "$SDIST" ] || die "缺少 wenet sdist"
log "wheel=$(basename "$WHEEL") sdist=$(basename "$SDIST")"

echo "==== 3. 校验发行包元数据 ===="
run twine-check bash -c 'uvx twine check --strict "$1"/*' _ "$DIST_DIR"
grep -q 'PASSED' "$LOG_DIR/twine-check.log" || { cat "$LOG_DIR/twine-check.log" >&2; die "twine check 未输出 PASSED"; }
run wheel-list python3 -m zipfile -l "$WHEEL"
for path in \
    'wenet/__init__.py' \
    'wenet/cli/transcribe.py' \
    'wenet/models/paraformer/paraformer.py' \
    'wenet/models/sensevoice/sensevoice_small_model.py' \
    'wenet/models/whisper/whisper.py' \
    'wenet/models/finetune/lora/config.yaml'; do
    grep -q "$path" "$LOG_DIR/wheel-list.log" || die "wenet wheel 缺少 ${path}"
done
grep -q 'wenet-.*\.dist-info/entry_points.txt' "$LOG_DIR/wheel-list.log" || die "wenet wheel 缺少 entry_points.txt"

echo "==== 4. 独立 venv 安装 wheel ===="
run create-venv uv venv "$RUN_VENV_DIR" --python "$(command -v python3)"
[ -x "$RUN_VENV_DIR/bin/python" ] || die "uv venv 未创建运行环境"
run install-torch uv pip install --python "$RUN_VENV_DIR/bin/python" \
    --index-url https://download.pytorch.org/whl/cpu "torch==2.8.0" "torchaudio==2.8.0"
run install-runtime-deps uv pip install --python "$RUN_VENV_DIR/bin/python" \
    "numba>=0.61" "openai-whisper==20250625" \
    numpy requests tqdm librosa soundfile soxr pyyaml jieba sentencepiece langid
run install-wheel uv pip install --python "$RUN_VENV_DIR/bin/python" --no-deps "$WHEEL"
run pip-check uv pip check --python "$RUN_VENV_DIR/bin/python"
run freeze bash -c 'uv pip freeze --python "$1" > "$2"' _ "$RUN_VENV_DIR/bin/python" "$LOG_DIR/installed-packages.txt"

echo "==== 5. 冒烟验证 ===="
cat > "$WORK_DIR/smoke.py" <<'PY'
import importlib.metadata as md
import sys

import torch
import torchaudio
import yaml
import wenet
from wenet import load_feature, load_model, load_tokenizer
import wenet.models.paraformer.paraformer
import wenet.models.sensevoice.sensevoice_small_model
import wenet.models.whisper.whisper
from wenet.cli.transcribe import get_args as transcribe_get_args

expected = sys.argv[1]
print("torch", torch.__version__, "torchaudio", torchaudio.__version__)
print("wenet metadata", md.version("wenet"), "file", wenet.__file__)
print("wenet exports", load_feature.__name__, load_model.__name__, load_tokenizer.__name__)
path = str(wenet.__file__).replace("\\", "/")
assert "site-packages" in path, f"not installed from wheel: {path}"
assert md.version("wenet") == expected
assert callable(load_feature) and callable(load_model) and callable(load_tokenizer)
assert callable(transcribe_get_args)
print("PASS: WeNet import, Paraformer/SenseVoice/Whisper modules and metadata verified")
PY
run import-check bash -c 'cd /tmp && "$1" "$2" "$3"' _ \
    "$RUN_VENV_DIR/bin/python" "$WORK_DIR/smoke.py" "$VERSION"
grep -q 'PASS: WeNet import' "$LOG_DIR/import-check.log" || { cat "$LOG_DIR/import-check.log" >&2; die "WeNet 导入冒烟未通过"; }

run cli-help bash -c 'cd /tmp && "$1" --help' _ "$RUN_VENV_DIR/bin/wenet"
grep -q 'audio_file' "$LOG_DIR/cli-help.log" || die "wenet --help 缺少 audio_file 参数"
grep -q -- '--model' "$LOG_DIR/cli-help.log" || die "wenet --help 缺少 --model"
grep -q -- '--device' "$LOG_DIR/cli-help.log" || die "wenet --help 缺少 --device"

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
    echo "==== cli --help (head) ===="
    sed -n '1,100p' "$LOG_DIR/cli-help.log"
    echo "PASS: WeNet wheel/sdist + twine + install + model module imports + CLI verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=wenet-e2e/wenet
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
runtime=torch-2.8.0-cpu + torchaudio-2.8.0-cpu
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 7. 归档校验 ===="
[ -s "$ART_DIR/$(basename "$WHEEL")" ] || die "artifact 缺少 wheel"
[ -s "$ART_DIR/$(basename "$SDIST")" ] || die "artifact 缺少 sdist"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: WeNet 源码构建完成（version=${VERSION} commit=${SHORT_COMMIT}）"
