#!/usr/bin/env bash
# open_clip（mlfoundations/open_clip）Linux x86_64 源码编译。
# 上游 pyproject.toml 使用 pdm-backend 从 src/open_clip/version.py 动态取版本，
# 产物为 open_clip_torch wheel；安装到独立 venv（PyTorch 使用 CPU wheel）后做
# tokenizer / create_model / 前向推理冒烟测试。
set -euo pipefail

NAME='open_clip'
REPO_URL='https://github.com/mlfoundations/open_clip.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/open_clip"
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
VERSION="$(grep -m1 '^__version__' src/open_clip/version.py | tr -d "\"'" | sed 's/.*=[[:space:]]*//' | tr -d '[:space:]')"
[ -n "$VERSION" ] || die "无法从 src/open_clip/version.py 解析版本"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 创建构建 venv 并构建 wheel ===="
run venv python3 -m venv "$VENV_DIR"
run pip-tools "$VENV_DIR/bin/python" -m pip install --quiet --upgrade pip setuptools wheel build
run build "$VENV_DIR/bin/python" -m build --wheel --outdir "$DIST_DIR" "$SRC_DIR"
WHEEL="$(find "$DIST_DIR" -maxdepth 1 -name '*.whl' | head -n 1)"
[ -n "$WHEEL" ] || die "未生成 wheel"
log "wheel=$(basename "$WHEEL")"

echo "==== 4. 安装并冒烟测试 ===="
run pip-torch "$VENV_DIR/bin/python" -m pip install --quiet --index-url https://download.pytorch.org/whl/cpu torch torchvision
run pip-install "$VENV_DIR/bin/python" -m pip install --quiet "$WHEEL"
cat > "$WORK_DIR/smoke.py" <<'PY'
from importlib.metadata import version

import torch
import open_clip

installed = version("open_clip_torch")
print("version", installed, open_clip.__version__)
assert installed == open_clip.__version__

models = open_clip.list_models()
print("models", len(models), models[:5])
assert "ViT-B-32" in models

tokenizer = open_clip.get_tokenizer("ViT-B-32")
tokens = tokenizer(["a photo of a cat", "hello world"])
print("tokens", tuple(tokens.shape))
assert tokens.ndim == 2 and tokens.shape[0] == 2

model = open_clip.create_model(
    "ViT-B-32",
    pretrained=None,
    pretrained_text=False,
    pretrained_image=False,
    load_weights=False,
)
model.eval()
with torch.no_grad():
    images = torch.randn(2, 3, 224, 224)
    image_features = model.encode_image(images)
    text_features = model.encode_text(tokens)
    outputs = model(images, tokens)
print("features", tuple(image_features.shape), tuple(text_features.shape), len(outputs))
assert image_features.shape == (2, 512)
assert text_features.shape == (2, 512)
assert len(outputs) >= 2 and outputs[0].shape == (2, 512) and outputs[1].shape == (2, 512)
print("PASS: open_clip wheel import, tokenizer, create_model and forward")
PY
run smoke "$VENV_DIR/bin/python" "$WORK_DIR/smoke.py"

echo "==== 5. 收集产物 ===="
cp "$WHEEL" "$ART_DIR/"
install -m 0644 LICENSE "$ART_DIR/LICENSE"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=mlfoundations/open_clip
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
echo "PASS: open_clip 源码编译完成（version=${VERSION} commit=${SHORT_COMMIT}）"
