#!/bin/bash
set -euo pipefail

NAME='ijkplayer'
REPO_URL='https://github.com/bilibili/ijkplayer.git'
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

echo "==== 2. 下载 NDK r14b ===="
for pkg in make git curl unzip nasm; do
  sudo apt-get install -y -qq "$pkg" >/dev/null 2>&1 || echo "WARN: apt $pkg failed"
done
curl -fsSL -o "$WORK_DIR/ndk.zip" https://dl.google.com/android/repository/android-ndk-r14b-linux-x86_64.zip || die "NDK 下载失败"
unzip -q "$WORK_DIR/ndk.zip" -d "$WORK_DIR"
export ANDROID_NDK="$WORK_DIR/android-ndk-r14b"
export ANDROID_NDK_ROOT="$ANDROID_NDK"
export ANDROID_SDK="${ANDROID_HOME:-/usr/local/lib/android/sdk}"
ls "$ANDROID_NDK/ndk-build"

echo "==== 3. init-android.sh ===="
set +e
bash init-android.sh > "$LOG_DIR/init.log" 2>&1
rc=$?
set -e
tail -n 30 "$LOG_DIR/init.log"
[ "$rc" -eq 0 ] || die "init-android.sh 失败（rc=${rc}）"

echo "==== 4. 编译 ffmpeg (arm64) ===="
cd android/contrib
set +e
./compile-ffmpeg.sh arm64 > "$LOG_DIR/ffmpeg.log" 2>&1
rc=$?
set -e
tail -n 50 "$LOG_DIR/ffmpeg.log"
cp "$LOG_DIR/ffmpeg.log" "$ART_DIR/ffmpeg.log"
[ "$rc" -eq 0 ] || die "ffmpeg arm64 编译失败（rc=${rc}）"

echo "==== 5. 编译 ijkplayer (arm64) ===="
cd "$SRC_DIR/android"
set +e
./compile-ijk.sh arm64 > "$LOG_DIR/ijk.log" 2>&1
rc=$?
set -e
tail -n 50 "$LOG_DIR/ijk.log"
cp "$LOG_DIR/ijk.log" "$ART_DIR/ijk.log"
[ "$rc" -eq 0 ] || die "ijkplayer arm64 编译失败（rc=${rc}）"

echo "==== 6. 收集产物 ===="
mkdir -p "$ART_DIR/ijkplayer"
find "$SRC_DIR/android" -path '*arm64*' -name '*.so' -type f -exec cp {} "$ART_DIR/ijkplayer/" \;
cnt=$(ls -1 "$ART_DIR/ijkplayer/"*.so 2>/dev/null | wc -l)
echo "found .so: $cnt"
[ "$cnt" -gt 0 ] || die "未找到 arm64 .so"
ls -lh "$ART_DIR/ijkplayer/"

echo "==== 7. 归档 ===="
cat > "$ART_DIR/VERSION.txt" <<EOF
project=bilibili/ijkplayer
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
abi=arm64-v8a
ndk=r14b
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
echo "PASS: ijkplayer 构建完成（ref=${REF} commit=${COMMIT}）"