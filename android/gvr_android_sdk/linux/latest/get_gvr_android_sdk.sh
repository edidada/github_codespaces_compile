#!/bin/bash
set -euo pipefail

NAME='gvr_android_sdk'
REPO_URL='https://github.com/googlevr/gvr-android-sdk.git'
WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. 宿主环境 ===="
uname -a
java -version 2>&1 | head -n 2

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 1. 取源码 ===="
REF="${REF_OVERRIDE:-master}"
log "ref=$REF"
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$REF" "$REPO_URL" "$SRC_DIR" || die "git clone 失败：$REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "commit=$COMMIT"

echo "==== 2. 适配已下线 jcenter 与本地 aar ===="
python3 - <<'PY'
from pathlib import Path
p = Path('build.gradle')
s = p.read_text()
s = s.replace('jcenter()', 'mavenCentral()')
p.write_text(s)
p = Path('samples/sdk-video360/build.gradle')
s = p.read_text()
s = s.replace("implementation 'com.google.vr:sdk-base:1.200.0'", "implementation files('../../libraries/sdk-base-1.200.0.aar')")
p.write_text(s)
PY
grep -n "sdk-base" samples/sdk-video360/build.gradle

echo "==== 3. Gradle 构建 sdk-video360 APK ===="
chmod +x gradlew
set +e
./gradlew --no-daemon :samples:sdk-video360:assembleDebug > "$LOG_DIR/gradle.log" 2>&1
rc=$?
set -e
tail -n 60 "$LOG_DIR/gradle.log"
cp "$LOG_DIR/gradle.log" "$ART_DIR/gradle.log"
[ "$rc" -eq 0 ] || die "gradle 构建失败（rc=${rc}）"

echo "==== 4. 收集产物 ===="
mkdir -p "$ART_DIR/apk"
find samples/sdk-video360/build/outputs -name '*.apk' -exec cp {} "$ART_DIR/apk/" \;
ls -lh "$ART_DIR/apk/"
[ -n "$(ls -A "$ART_DIR/apk")" ] || die "未找到 apk"

echo "==== 5. 归档 ===="
cat > "$ART_DIR/VERSION.txt" <<EOF
project=googlevr/gvr-android-sdk
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
sample=sdk-video360
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
echo "PASS: gvr_android_sdk 构建完成（ref=${REF} commit=${COMMIT}）"