#!/bin/bash
set -euo pipefail

NAME='mediapipe'
REPO_URL='https://github.com/google/mediapipe.git'
WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. 宿主环境 ===="
uname -a
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 1. 取源码 ===="
REF="${REF_OVERRIDE:-master}"
log "ref=$REF"
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$REF" "$REPO_URL" "$SRC_DIR" || die "git clone 失败：$REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "commit=$COMMIT"

echo "==== 2. 安装 Bazel 7.7.0 与编译依赖 ===="
for pkg in build-essential python3-dev python3-numpy libopencv-dev libx11-dev libxcomposite-dev libxcursor-dev libxi-dev libxext-dev libxfixes-dev libxrandr-dev libgl1-mesa-dev libegl1-mesa-dev; do
  sudo apt-get install -y -qq "$pkg" >/dev/null 2>&1 || echo "WARN: apt $pkg failed"
done
mkdir -p "$WORK_DIR/bin"
curl -fsSL -o "$WORK_DIR/bin/bazel" https://github.com/bazelbuild/bazel/releases/download/7.7.0/bazel-7.7.0-linux-x86_64 || die "bazel 下载失败"
chmod +x "$WORK_DIR/bin/bazel"
export PATH="$WORK_DIR/bin:$PATH"
bazel --version

echo "==== 3. bazel build hello_world ===="
set +e
bazel --output_user_root="$WORK_DIR/bazel_root" build -c opt \
  --define MEDIAPIPE_DISABLE_GPU=1 \
  --action_env=PYTHON_BIN_PATH=/usr/bin/python3 \
  //mediapipe/examples/desktop/hello_world:hello_world > "$LOG_DIR/bazel.log" 2>&1
rc=$?
set -e
tail -n 40 "$LOG_DIR/bazel.log"
cp "$LOG_DIR/bazel.log" "$ART_DIR/bazel.log"
[ "$rc" -eq 0 ] || die "bazel 构建失败（rc=${rc}）"

echo "==== 4. 收集产物 ===="
mkdir -p "$ART_DIR/mediapipe/bin"
cp -L bazel-bin/mediapipe/examples/desktop/hello_world/hello_world "$ART_DIR/mediapipe/bin/" || die "缺少 hello_world"
chmod +x "$ART_DIR/mediapipe/bin/hello_world"
ls -lh "$ART_DIR/mediapipe/bin/"

echo "==== 5. 归档 ===="
cat > "$ART_DIR/VERSION.txt" <<EOF
project=google/mediapipe
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
target=//mediapipe/examples/desktop/hello_world:hello_world
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "PASS: mediapipe 构建完成（ref=${REF} commit=${COMMIT}）"