#!/usr/bin/env bash
# Xinference（xorbitsai/inference）Linux x86_64 源码编译。
# 上游 pyproject.toml 使用仓库内自定义 PEP 517 backend（build_backend.py）：
#   1) 校验内置模型元数据
#   2) 构建 frontend Next.js 静态导出并打包进 xinference/ui/web/dist
#   3) 记录完整 git commit
# 4) 通过 setuptools 构建 xinference wheel
# 需要 Python >= 3.11 与 Node.js/npm；构建后安装到独立 venv（PyTorch CPU wheel）
# 并做版本 / CLI / 导入冒烟测试。
set -euo pipefail

NAME='xinference'
REPO_URL='https://github.com/xorbitsai/inference.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/inference"
DIST_DIR="$WORK_DIR/dist"
BUILD_VENV_DIR="$WORK_DIR/build-venv"
RUN_VENV_DIR="$WORK_DIR/run-venv"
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
node --version || true
npm --version || true

echo "==== 1. 安装基础依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends python3-venv ca-certificates

echo "==== 2. 取源码（含 shallow tag 供 setuptools-scm 解析版本） ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
# tags 不在 HEAD 深度内时补抓 tag 引用（失败不阻塞，setuptools-scm 会退化版本）
if ! git fetch --quiet --depth=1 origin "+refs/tags/*:refs/tags/*" >"$LOG_DIR/fetch-tags.log" 2>&1; then
  log "WARN: 抓取 tags 失败，继续使用 setuptools-scm 可用版本"
fi
VERSION="$(git describe --tags --always 2>/dev/null || echo unknown)"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 创建构建 venv 并构建 wheel（含 Next.js 前端） ===="
run build-venv python3 -m venv "$BUILD_VENV_DIR"
run pip-tools "$BUILD_VENV_DIR/bin/python" -m pip install --quiet --upgrade pip "setuptools>=77,<82" "setuptools-scm>=8" wheel build
run build "$BUILD_VENV_DIR/bin/python" -m build --wheel --no-isolation --outdir "$DIST_DIR" "$SRC_DIR"
WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name '*.whl' | head -n 1)"
[ -n "$WHEEL" ] || die "未生成 wheel"
WHEEL_VERSION="$(basename "$WHEEL" | cut -d- -f2)"
log "wheel=$(basename "$WHEEL") version=${WHEEL_VERSION}"
# 校验前端静态导出确实打进 wheel
run ui-check "$BUILD_VENV_DIR/bin/python" -c "import sys, zipfile; z=zipfile.ZipFile(sys.argv[1]); names=z.namelist(); hits=[n for n in names if n.endswith('xinference/ui/web/dist/index.html')]; print('ui_files', hits); assert hits, 'web UI missing in wheel'" "$WHEEL"

echo "==== 4. 安装并冒烟测试 ===="
run run-venv python3 -m venv "$RUN_VENV_DIR"
run pip-torch "$RUN_VENV_DIR/bin/python" -m pip install --quiet --index-url https://download.pytorch.org/whl/cpu torch
run pip-install "$RUN_VENV_DIR/bin/python" -m pip install --quiet "$WHEEL"
cat > "$WORK_DIR/smoke.py" <<'PY'
from importlib.metadata import version

import torch
import xinference
import xoscar
from xinference.deploy.cmdline import cli

installed = version("xinference")
print("version", installed, getattr(xinference, "__version__", None))
assert installed == xinference.__version__
print("cli", getattr(cli, "name", cli))
print("xoscar", getattr(xoscar, "__version__", "ok"), "torch", torch.__version__)
print("PASS: xinference wheel import smoke")
PY
run smoke "$RUN_VENV_DIR/bin/python" "$WORK_DIR/smoke.py"
run cli-version "$RUN_VENV_DIR/bin/xinference" --version
cat "$LOG_DIR/cli-version.log"

echo "==== 5. 收集产物 ===="
cp "$WHEEL" "$ART_DIR/"
install -m 0644 LICENSE "$ART_DIR/LICENSE"
cp "$LOG_DIR/cli-version.log" "$ART_DIR/cli-version.txt"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=xorbitsai/inference
repo=${REPO_URL}
ref=${BRANCH}
version=${WHEEL_VERSION}
git_describe=${VERSION}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version 2>&1)
node=$(node --version 2>&1 || true)
wheel=$(basename "$WHEEL")
web_ui=included
EOF
cp "$LOG_DIR/build.log" "$ART_DIR/build.log" 2>/dev/null || true

echo "==== 6. 归档校验 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: Xinference 源码编译完成（version=${WHEEL_VERSION} commit=${SHORT_COMMIT}）"
