#!/bin/bash
set -euo pipefail

NAME='gpupixel'
REPO_URL='https://github.com/pixpark/gpupixel.git'
WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 1. 取源码 ===="
REF="${REF_OVERRIDE:-}"
if [ -z "$REF" ]; then
  REF="$(git ls-remote --symref "$REPO_URL" HEAD 2>/dev/null | awk '/^ref:/{print $2}' | sed 's#refs/heads/##')"
  [ -n "$REF" ] || REF=main
fi
log "ref=$REF"
git -c core.autocrlf=false clone --quiet --depth=1 --recurse-submodules --shallow-submodules --branch "$REF" "$REPO_URL" "$SRC_DIR" || die "git clone 失败：$REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "commit=$COMMIT"
echo "==== 2. 安装 OpenGL 头文件 ===="
sudo apt-get update -qq
sudo apt-get install -y -qq libgl1-mesa-dev libegl1-mesa-dev libgles2-mesa-dev libx11-dev xorg-dev || true
echo "==== 3. CMake 配置与编译 ===="
cmake -S . -B "$WORK_DIR/build" -DCMAKE_BUILD_TYPE=Release -DGPUPIXEL_BUILD_SHARED_LIBS=ON -DGPUPIXEL_ENABLE_FACE_DETECTOR=OFF -DGPUPIXEL_BUILD_DESKTOP_DEMO=OFF -DGPUPIXEL_INSTALL=ON
cmake --build "$WORK_DIR/build" -j"$(nproc)"
echo "==== 4. 安装到前缀并打包 ===="
cmake --install "$WORK_DIR/build" --prefix "$WORK_DIR/install"
tar czf "$ART_DIR/gpupixel-install.tar.gz" -C "$WORK_DIR/install" .
tar tzf "$ART_DIR/gpupixel-install.tar.gz" | head -n 25 || true

echo "==== 5. 归档 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=pixpark/gpupixel
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -maxdepth 2 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: gpupixel 构建完成（ref=${REF} commit=${COMMIT}）"