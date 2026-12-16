#!/bin/bash
set -euo pipefail

NAME='sview'
REPO_URL='https://github.com/gkv311/sview.git'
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
git -c core.autocrlf=false clone --quiet --depth=1  --branch "$REF" "$REPO_URL" "$SRC_DIR" || die "git clone 失败：$REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "commit=$COMMIT"
echo "==== 2. 安装依赖 ===="
sudo apt-get update -qq
for pkg in libgtk2.0-dev libgl1-mesa-dev libglu1-mesa-dev libdbus-1-dev pkg-config libx11-dev libxi-dev libxext-dev libxmu-dev libavcodec-dev libavformat-dev libavutil-dev libavdevice-dev libswscale-dev libswresample-dev libjpeg-dev libpng-dev libegl1-mesa-dev libglew-dev libopenal-dev libpulse-dev libasound2-dev libfreetype6-dev libxrandr-dev libxxf86vm-dev libconfig++-dev libxpm-dev libxcursor-dev libxft-dev libxinerama-dev libxss-dev; do
  sudo apt-get install -y -qq "$pkg" || echo "WARN: apt $pkg failed"
done
echo "==== 3. CMake 配置与编译 ===="
cmake -S . -B "$WORK_DIR/build" -DCMAKE_BUILD_TYPE=Release -DUSE_OPENVR=OFF
cmake --build "$WORK_DIR/build" -j"$(nproc)"
echo "==== 4. 收集产物 ===="
ls -la "$WORK_DIR/build"
ls -la "$WORK_DIR/build/Release" 2>/dev/null || true
mkdir -p "$ART_DIR/sview"
if [ -d "$WORK_DIR/build/Release" ]; then
  cp -a "$WORK_DIR/build/Release/." "$ART_DIR/sview/"
else
  die "未找到 build/Release 输出目录"
fi
COUNT=$(find "$ART_DIR/sview" -type f | wc -l)
echo "collected files: $COUNT"
[ "$COUNT" -gt 0 ] || die "sview 产物为空"
ls -la "$ART_DIR/sview" | head -n 40

echo "==== 5. 归档 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=gkv311/sview
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -maxdepth 2 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: sview 构建完成（ref=${REF} commit=${COMMIT}）"