#!/usr/bin/env bash
# DINOv2（facebookresearch/dinov2）Linux x86_64 源码编译。
# 上游 setup.py 为纯 Python setuptools 包，从 dinov2/__init__.py 读取版本，
# 构建 dinov2 wheel；安装到独立 venv（PyTorch 使用 CPU wheel）后做
# 小型 DinoVisionTransformer forward_features 冒烟测试（避开 CUDA-only xformers）。
set -euo pipefail

NAME='dinov2'
REPO_URL='https://github.com/facebookresearch/dinov2.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/dinov2"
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

echo "==== 2. 取源码 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(grep -m1 '^__version__' dinov2/__init__.py | sed 's/.*=[[:space:]]*//' | tr -d "\"'")"
[ -n "$VERSION" ] || die "无法从 dinov2/__init__.py 解析版本"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 创建构建 venv 并构建 wheel ===="
run venv python3 -m venv "$VENV_DIR"
run pip-tools "$VENV_DIR/bin/python" -m pip install --quiet --upgrade pip setuptools wheel build
run build "$VENV_DIR/bin/python" -m build --wheel --outdir "$DIST_DIR" "$SRC_DIR"
WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name '*.whl' | head -n 1)"
[ -n "$WHEEL" ] || die "未生成 wheel"
log "wheel=$(basename "$WHEEL")"

echo "==== 4. 安装并冒烟测试 ===="
# 上游 requirements.txt 固定 CUDA 版 torch==2.0.0 + xformers，这里改用 CPU torch 做导入/前向验证。
run pip-torch "$VENV_DIR/bin/python" -m pip install --quiet --index-url https://download.pytorch.org/whl/cpu torch numpy
run pip-install "$VENV_DIR/bin/python" -m pip install --quiet --no-deps "$WHEEL"
cat > "$WORK_DIR/smoke.py" <<'PY'
import os
os.environ.setdefault("XFORMERS_DISABLED", "1")

from importlib.metadata import version

import torch
import dinov2
from dinov2.models.vision_transformer import DinoVisionTransformer

installed = version("dinov2")
print("version", installed, dinov2.__version__)
assert installed == dinov2.__version__

model = DinoVisionTransformer(
    img_size=32,
    patch_size=16,
    embed_dim=32,
    depth=2,
    num_heads=2,
    block_chunks=1,
    num_register_tokens=0,
)
model.eval()
with torch.no_grad():
    ret = model.forward_features(torch.randn(1, 3, 32, 32))
print("clstoken", tuple(ret["x_norm_clstoken"].shape), "patchtokens", tuple(ret["x_norm_patchtokens"].shape))
assert ret["x_norm_clstoken"].shape == (1, 32)
assert ret["x_norm_patchtokens"].shape == (1, 4, 32)
print("PASS: DINOv2 wheel import and tiny DinoVisionTransformer forward")
PY
run smoke env XFORMERS_DISABLED=1 "$VENV_DIR/bin/python" "$WORK_DIR/smoke.py"

echo "==== 5. 收集产物 ===="
cp "$WHEEL" "$ART_DIR/"
install -m 0644 LICENSE "$ART_DIR/LICENSE"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=facebookresearch/dinov2
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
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
echo "PASS: DINOv2 源码编译完成（version=${VERSION} commit=${SHORT_COMMIT}）"
