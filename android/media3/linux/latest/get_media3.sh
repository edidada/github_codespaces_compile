#!/bin/bash
set -euo pipefail

NAME='media3'
REPO_URL='https://github.com/androidx/media.git'
WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. 宿主环境 ===="
uname -a
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
java -version 2>&1 | head -n 3
df -h / | sed -n '1,2p'

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 1. 取源码 ===="
REF="${REF_OVERRIDE:-release}"
log "ref=$REF"
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$REF" "$REPO_URL" "$SRC_DIR" || die "git clone 失败：$REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "commit=$COMMIT"

echo "==== 2. Android SDK 平台 ===="
export ANDROID_HOME="${ANDROID_HOME:-/usr/local/lib/android/sdk}"
export ANDROID_SDK_ROOT="$ANDROID_HOME"
yes | sdkmanager --licenses >/dev/null 2>&1 || true
for p in "platforms;android-36" "build-tools;36.0.0" "platforms;android-35"; do
  sdkmanager "$p" >/dev/null 2>&1 || echo "WARN: sdkmanager $p failed"
done
ls "$ANDROID_HOME/platforms" 2>/dev/null || true

echo "==== 3. Gradle 构建 lib-exoplayer ===="
chmod +x gradlew
set +e
./gradlew --no-daemon --stacktrace :lib-exoplayer:assembleRelease > "$LOG_DIR/gradle.log" 2>&1
rc=$?
set -e
tail -n 60 "$LOG_DIR/gradle.log"
cp "$LOG_DIR/gradle.log" "$ART_DIR/gradle.log"
[ "$rc" -eq 0 ] || die "gradle 构建失败（rc=${rc}）"

echo "==== 4. 收集产物 ===="
mkdir -p "$ART_DIR/aar"
find . -maxdepth 5 -name '*.aar' -type f | head -n 40
cnt=$(find . -name '*.aar' -type f | wc -l)
echo "found aar: $cnt"
[ "$cnt" -gt 0 ] || die "未找到 aar 产物"
find . -name '*.aar' -type f -exec cp {} "$ART_DIR/aar/" \;
ls -lh "$ART_DIR/aar/" | head -n 40

echo "==== 5. 归档 ===="
cat > "$ART_DIR/VERSION.txt" <<EOF
project=androidx/media
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
module=lib-exoplayer
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
echo "PASS: media3 构建完成（ref=${REF} commit=${COMMIT}）"