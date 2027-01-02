#!/usr/bin/env bash
# FunASR（modelscope/FunASR，含 Paraformer / SenseVoice Python 运行时）Linux x86_64 源码构建。
# 上游使用 setuptools，根包提供 funasr 训练/推理工具链与 CLI；
# runtime/python/onnxruntime 与 runtime/python/libtorch 分别提供
# funasr_onnx（ONNX Runtime 推理 Paraformer/SenseVoice）与
# funasr_torch（PyTorch 推理 Paraformer/SenseVoice）发行包。
# 构建流程：
#   1. 克隆 main，读取根包与两个运行时包版本
#   2. uv build 分别产出 funasr / funasr_onnx / funasr_torch 的 wheel 与 sdist
#   3. uvx twine check --strict 校验全部包元数据，检查 wheel 内容
#   4. 独立 venv 预装 CPU PyTorch/torchaudio，安装三个 wheel，pip check
#   5. 校验站点包导入路径、版本、Paraformer/SenseVoice 类与 funasr --help（不下载权重）
#   6. 归档 wheel/sdist、冒烟日志、VERSION/COMMIT/sha256sums
set -euo pipefail

NAME='funasr'
REPO_URL='https://github.com/modelscope/FunASR.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/FunASR"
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
VERSION="$(python3 -c "print(open('funasr/version.txt', encoding='utf-8').read().strip())")"
ONNX_VERSION="$(python3 -c "import re; t=open('runtime/python/onnxruntime/setup.py', encoding='utf-8').read(); m=re.search(r'VERSION_NUM\\s*=\\s*\"([^\"]+)\"', t); assert m, 'onnx version'; print(m.group(1))")"
TORCH_VERSION="$(python3 -c "import re; t=open('runtime/python/libtorch/setup.py', encoding='utf-8').read(); m=re.search(r'name=\"funasr_torch\"\\s*,\\s*version=\"([^\"]+)\"', t, re.S); assert m, 'torch version'; print(m.group(1))")"
[ -n "$VERSION" ] && [ -n "$ONNX_VERSION" ] && [ -n "$TORCH_VERSION" ] || die "无法解析 FunASR 版本"
log "version=${VERSION} funasr_onnx=${ONNX_VERSION} funasr_torch=${TORCH_VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 构建三个发行包 ===="
run build-main uv build --out-dir "$DIST_DIR"
run build-onnx uv build runtime/python/onnxruntime --out-dir "$DIST_DIR"
run build-torch uv build runtime/python/libtorch --out-dir "$DIST_DIR"

MAIN_WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name 'funasr-*.whl' | head -n 1)"
MAIN_SDIST="$(find "$DIST_DIR" -maxdepth 1 -name 'funasr-*.tar.gz' | head -n 1)"
ONNX_WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name 'funasr_onnx-*.whl' | head -n 1)"
ONNX_SDIST="$(find "$DIST_DIR" -maxdepth 1 -name 'funasr_onnx-*.tar.gz' | head -n 1)"
TORCH_WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name 'funasr_torch-*.whl' | head -n 1)"
TORCH_SDIST="$(find "$DIST_DIR" -maxdepth 1 -name 'funasr_torch-*.tar.gz' | head -n 1)"
for f in "$MAIN_WHEEL" "$MAIN_SDIST" "$ONNX_WHEEL" "$ONNX_SDIST" "$TORCH_WHEEL" "$TORCH_SDIST"; do
    [ -n "$f" ] && [ -s "$f" ] || die "缺少构建产物（funasr/funasr_onnx/funasr_torch）"
done
log "main=$(basename "$MAIN_WHEEL") onnx=$(basename "$ONNX_WHEEL") torch=$(basename "$TORCH_WHEEL")"

echo "==== 3. 校验发行包元数据与内容 ===="
run twine-check bash -c 'uvx twine check --strict "$1"/*' _ "$DIST_DIR"
grep -q 'PASSED' "$LOG_DIR/twine-check.log" || { cat "$LOG_DIR/twine-check.log" >&2; die "twine check 未输出 PASSED"; }

run wheel-list-main python3 -m zipfile -l "$MAIN_WHEEL"
for path in \
    'funasr/version.txt' \
    'funasr/cli.py' \
    'funasr/models/paraformer/model.py' \
    'funasr/models/sense_voice/model.py'; do
    grep -q "$path" "$LOG_DIR/wheel-list-main.log" || die "funasr wheel 缺少 ${path}"
done
grep -q 'funasr-.*\.dist-info/entry_points.txt' "$LOG_DIR/wheel-list-main.log" || die "funasr wheel 缺少 entry_points.txt"

run wheel-list-onnx python3 -m zipfile -l "$ONNX_WHEEL"
for path in 'funasr_onnx/paraformer_bin.py' 'funasr_onnx/sensevoice_bin.py' 'funasr_onnx/vad_bin.py'; do
    grep -q "$path" "$LOG_DIR/wheel-list-onnx.log" || die "funasr_onnx wheel 缺少 ${path}"
done

run wheel-list-torch python3 -m zipfile -l "$TORCH_WHEEL"
for path in 'funasr_torch/paraformer_bin.py' 'funasr_torch/sensevoice_bin.py'; do
    grep -q "$path" "$LOG_DIR/wheel-list-torch.log" || die "funasr_torch wheel 缺少 ${path}"
done

echo "==== 4. 独立 venv 安装三个 wheel ===="
run create-venv uv venv "$RUN_VENV_DIR" --python "$(command -v python3)"
[ -x "$RUN_VENV_DIR/bin/python" ] || die "uv venv 未创建运行环境"
run install-torch uv pip install --python "$RUN_VENV_DIR/bin/python" \
    --index-url https://download.pytorch.org/whl/cpu "torch==2.8.0" "torchaudio==2.8.0"
run install-main uv pip install --python "$RUN_VENV_DIR/bin/python" "$MAIN_WHEEL"
run install-runtimes uv pip install --python "$RUN_VENV_DIR/bin/python" "$ONNX_WHEEL" "$TORCH_WHEEL"
run pip-check uv pip check --python "$RUN_VENV_DIR/bin/python"
run freeze bash -c 'uv pip freeze --python "$1" > "$2"' _ "$RUN_VENV_DIR/bin/python" "$LOG_DIR/installed-packages.txt"

echo "==== 5. 冒烟验证 ===="
cat > "$WORK_DIR/smoke.py" <<'PY'
import importlib.metadata as md
import sys

import torch
import torchaudio
import funasr
import funasr_onnx
import funasr_torch
from funasr.models.paraformer.model import Paraformer as MainParaformer
from funasr.models.sense_voice.model import SenseVoiceSmall as MainSenseVoice
from funasr_onnx import Paraformer as OnnxParaformer
from funasr_onnx import SenseVoiceSmall as OnnxSenseVoice
from funasr_torch import Paraformer as TorchParaformer
from funasr_torch import SenseVoiceSmall as TorchSenseVoice

expected_main, expected_onnx, expected_torch = sys.argv[1:4]
print("torch", torch.__version__, "torchaudio", torchaudio.__version__)
print("funasr", funasr.__version__, md.version("funasr"), funasr.__file__)
print("funasr_onnx", md.version("funasr_onnx"), funasr_onnx.__file__)
print("funasr_torch", md.version("funasr_torch"), funasr_torch.__file__)
for mod, expected in (
    (funasr, expected_main),
    (funasr_onnx, expected_onnx),
    (funasr_torch, expected_torch),
):
    path = str(mod.__file__).replace("\\", "/")
    assert "site-packages" in path, f"not installed from wheel: {path}"
assert funasr.__version__ == expected_main
assert md.version("funasr") == expected_main
assert md.version("funasr_onnx") == expected_onnx
assert md.version("funasr_torch") == expected_torch
assert callable(funasr.AutoModel)
assert MainParaformer and MainSenseVoice
assert OnnxParaformer and OnnxSenseVoice
assert TorchParaformer and TorchSenseVoice
print("import_errors", len(funasr.get_import_errors()))
print("PASS: FunASR + funasr_onnx + funasr_torch imports, Paraformer/SenseVoice classes and versions verified")
PY
run import-check bash -c 'cd /tmp && "$1" "$2" "$3" "$4" "$5"' _ \
    "$RUN_VENV_DIR/bin/python" "$WORK_DIR/smoke.py" "$VERSION" "$ONNX_VERSION" "$TORCH_VERSION"
grep -q 'PASS: FunASR + funasr_onnx + funasr_torch' "$LOG_DIR/import-check.log" || { cat "$LOG_DIR/import-check.log" >&2; die "FunASR 导入冒烟未通过"; }

run cli-help bash -c 'cd /tmp && "$1" --help' _ "$RUN_VENV_DIR/bin/funasr"
grep -q -- '--subtitle-segment-mode' "$LOG_DIR/cli-help.log" || die "funasr --help 缺少 --subtitle-segment-mode"
grep -q 'vtt' "$LOG_DIR/cli-help.log" || die "funasr --help 缺少 vtt"

echo "==== 6. 打包产物 ===="
cp "$MAIN_WHEEL" "$MAIN_SDIST" "$ONNX_WHEEL" "$ONNX_SDIST" "$TORCH_WHEEL" "$TORCH_SDIST" "$ART_DIR/"
cp "$LOG_DIR/installed-packages.txt" "$ART_DIR/"
cp "$SRC_DIR/LICENSE" "$ART_DIR/LICENSE" 2>/dev/null || true
cp "$SRC_DIR/README.md" "$ART_DIR/README.md" 2>/dev/null || true

{
    echo "==== build main (tail) ===="
    tail -n 60 "$LOG_DIR/build-main.log"
    echo "==== build onnx (tail) ===="
    tail -n 40 "$LOG_DIR/build-onnx.log"
    echo "==== build torch (tail) ===="
    tail -n 40 "$LOG_DIR/build-torch.log"
    echo "==== twine check ===="
    cat "$LOG_DIR/twine-check.log"
    echo "==== pip check ===="
    cat "$LOG_DIR/pip-check.log"
    echo "==== import check ===="
    cat "$LOG_DIR/import-check.log"
    echo "==== cli --help (head) ===="
    sed -n '1,80p' "$LOG_DIR/cli-help.log"
    echo "PASS: FunASR + funasr_onnx + funasr_torch wheel/sdist + twine + install + Paraformer/SenseVoice imports + CLI verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=modelscope/FunASR
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
funasr_onnx_version=${ONNX_VERSION}
funasr_torch_version=${TORCH_VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version)
uv=$(uv --version)
main_wheel=$(basename "$MAIN_WHEEL")
onnx_wheel=$(basename "$ONNX_WHEEL")
torch_wheel=$(basename "$TORCH_WHEEL")
runtime=torch-2.8.0-cpu
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 7. 归档校验 ===="
for f in "$MAIN_WHEEL" "$MAIN_SDIST" "$ONNX_WHEEL" "$ONNX_SDIST" "$TORCH_WHEEL" "$TORCH_SDIST"; do
    [ -s "$ART_DIR/$(basename "$f")" ] || die "artifact 缺少 $(basename "$f")"
done
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: FunASR 源码构建完成（version=${VERSION} commit=${SHORT_COMMIT}）"
