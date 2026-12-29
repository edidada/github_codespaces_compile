#!/usr/bin/env bash
# ColPali / ColQwen2（illuin-tech/colpali）Linux x86_64 源码编译。
# 上游 pyproject.toml 使用 hatchling + hatch-vcs 从 git tag 动态取版本，
# 产物为 colpali_engine wheel；完整 clone（带 tag）以解析版本；安装到独立 venv
# （PyTorch 使用 CPU wheel）后导入 ColPali / ColQwen2 等模型类做冒烟测试。
set -euo pipefail

NAME='colpali'
REPO_URL='https://github.com/illuin-tech/colpali.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/colpali"
DIST_DIR="$WORK_DIR/dist"
VENV_DIR="$WORK_DIR/venv"
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$DIST_DIR"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run() {
  local name="$1"; shift
  local logf="$LOG_DIR/${name}.log"
  local start end rc
  start="$(date -u +%s)"
  log "开始 ${name} ..."
  set +e
  "$@" >"$logf" 2>&1
  rc=$?
  set -e
  if [ "$rc" -ne 0 ]; then
    echo "---- ${name} 输出末尾（exit=${rc}）----" >&2
    tail -n 250 "$logf" >&2 || true
    die "步骤 ${name} 失败（exit=${rc}）"
  fi
  end="$(date -u +%s)"
  log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
python3 --version

echo "==== 1. 安装基础依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends python3-venv ca-certificates

echo "==== 2. 取源码（含 tag 供 hatch-vcs 解析版本） ===="
run clone git -c core.autocrlf=false clone --quiet --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(git describe --tags --always 2>/dev/null || true)"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 创建构建 venv 并构建 wheel ===="
run venv python3 -m venv "$VENV_DIR"
run pip-tools "$VENV_DIR/bin/python" -m pip install --quiet --upgrade pip setuptools wheel build
run build "$VENV_DIR/bin/python" -m build --wheel --outdir "$DIST_DIR" "$SRC_DIR"
WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name '*.whl' | head -n 1)"
[ -n "$WHEEL" ] || die "未生成 wheel"
WHEEL_VERSION="$(basename "$WHEEL" | cut -d- -f2)"
log "wheel=$(basename "$WHEEL") version=${WHEEL_VERSION}"

echo "==== 4. 安装并冒烟测试 ===="
run pip-torch "$VENV_DIR/bin/python" -m pip install --quiet --index-url https://download.pytorch.org/whl/cpu torch torchvision
run pip-install "$VENV_DIR/bin/python" -m pip install --quiet "$WHEEL"
cat > "$WORK_DIR/smoke.py" <<'PY'
from importlib.metadata import version

import torch
import colpali_engine
from colpali_engine import (
    ColPali,
    ColPaliProcessor,
    ColQwen2,
    ColQwen2_5,
    ColQwen2Processor,
)

installed = version("colpali_engine")
print("version", installed)
assert callable(ColPali) and callable(ColQwen2) and callable(ColQwen2_5)
assert callable(ColPaliProcessor) and callable(ColQwen2Processor)
print("classes", ColPali.__name__, ColQwen2.__name__, ColQwen2_5.__name__)
print("torch", torch.__version__, "cuda_available", torch.cuda.is_available())
print("PASS: colpali_engine wheel import smoke")
PY
run smoke "$VENV_DIR/bin/python" "$WORK_DIR/smoke.py"

echo "==== 5. 收集产物 ===="
cp "$WHEEL" "$ART_DIR/"
install -m 0644 LICENSE "$ART_DIR/LICENSE"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=illuin-tech/colpali
repo=${REPO_URL}
ref=${BRANCH}
version=${WHEEL_VERSION}
git_describe=${VERSION}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version 2>&1)
wheel=$(basename "$WHEEL")
EOF
cp "$LOG_DIR/build.log" "$ART_DIR/build.log" 2>/dev/null || true

echo "==== 6. 归档校验 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: ColPali 源码编译完成（version=${WHEEL_VERSION} commit=${SHORT_COMMIT}）"
