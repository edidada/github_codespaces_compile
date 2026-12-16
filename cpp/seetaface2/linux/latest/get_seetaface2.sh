#!/bin/bash
set -euo pipefail

NAME='seetaface2'
REPO_URL='https://github.com/SeetaFaceEngine/SeetaFace2.git'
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
echo "==== 2. 安装 OpenCV 依赖（examples 需要） ===="
sudo apt-get update -qq
sudo apt-get install -y -qq libopencv-dev
echo "==== 2b. CMake 配置与编译 ===="
cmake -S . -B "$WORK_DIR/build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DBUILD_EXAMPLE=OFF
cmake --build "$WORK_DIR/build" -j"$(nproc)"
echo "==== 3. 收集产物 ===="
mkdir -p "$ART_DIR/seetaface2/lib" "$ART_DIR/seetaface2/include"
find "$WORK_DIR/build" -maxdepth 5 -type f \( -name 'libSeeta*.so*' -o -name 'libSeeta*.a' \) -not -path '*/CMakeFiles/*' -exec cp -L {} "$ART_DIR/seetaface2/lib/" \;
find . -name '*.h' -path '*include*' -exec cp --parents {} "$ART_DIR/seetaface2/include/" \; 2>/dev/null || true
ls -la "$ART_DIR/seetaface2/lib"

echo "==== 5. 归档 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=SeetaFaceEngine/SeetaFace2
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -maxdepth 2 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: seetaface2 构建完成（ref=${REF} commit=${COMMIT}）"