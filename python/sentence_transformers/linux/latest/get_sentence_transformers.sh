#!/usr/bin/env bash
# sentence-transformers（huggingface/sentence-transformers）Linux x86_64 源码编译。
# 上游 pyproject.toml 使用 setuptools 构建 backend，产物为 wheel；构建后安装到独立
# venv（PyTorch 使用 CPU wheel）并做离线导入 / 基础工具函数冒烟测试。
set -euo pipefail

NAME='sentence_transformers'
REPO_URL='https://github.com/huggingface/sentence-transformers.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/sentence-transformers"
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

echo "==== 1. 取源码 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' pyproject.toml | head -n 1)"
[ -n "$VERSION" ] || die "无法从 pyproject.toml 解析版本"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 创建构建 venv 并构建 wheel ===="
run venv python3 -m venv "$VENV_DIR"
run pip-tools "$VENV_DIR/bin/python" -m pip install --quiet --upgrade pip setuptools wheel build
run build "$VENV_DIR/bin/python" -m build --wheel --outdir "$DIST_DIR" "$SRC_DIR"
WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name '*.whl' | head -n 1)"
[ -n "$WHEEL" ] || die "未生成 wheel"
log "wheel=$(basename "$WHEEL")"

echo "==== 3. 安装并冒烟测试 ===="
run pip-torch "$VENV_DIR/bin/python" -m pip install --quiet --index-url https://download.pytorch.org/whl/cpu torch
run pip-install "$VENV_DIR/bin/python" -m pip install --quiet "$WHEEL"
cat > "$WORK_DIR/smoke.py" <<'PY'
import torch
import sentence_transformers as st
from importlib.metadata import version
from sentence_transformers import SentenceTransformer, SentenceTransformerTrainer, models
from sentence_transformers.util import cos_sim

installed = version("sentence-transformers")
print("version", installed, st.__version__)
assert installed == st.__version__
pooling = models.Pooling(word_embedding_dimension=4)
print("pooling", pooling)
sim = cos_sim(torch.tensor([[1.0, 0.0]]), torch.tensor([[1.0, 0.0]]))
print("cos_sim", float(sim.item()))
assert abs(float(sim.item()) - 1.0) < 1e-6
print("classes", SentenceTransformer.__name__, SentenceTransformerTrainer.__name__)
print("PASS: sentence_transformers wheel import and CPU smoke")
PY
run smoke "$VENV_DIR/bin/python" "$WORK_DIR/smoke.py"

echo "==== 4. 收集产物 ===="
cp "$WHEEL" "$ART_DIR/"
install -m 0644 LICENSE "$ART_DIR/LICENSE"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=huggingface/sentence-transformers
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
python=$(python3 --version 2>&1)
wheel=$(basename "$WHEEL")
EOF
cp "$LOG_DIR/build.log" "$ART_DIR/build.log" 2>/dev/null || true

echo "==== 5. 归档校验 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: sentence-transformers 源码编译完成（version=${VERSION} commit=${SHORT_COMMIT}）"
