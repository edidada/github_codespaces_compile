#!/bin/bash
set -euo pipefail

NAME='spectaculum'
REPO_URL='https://github.com/protyposis/Spectaculum.git'
WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. 宿主环境 ===="
uname -a
echo "nproc=$(nproc)"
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
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$REF" "$REPO_URL" "$SRC_DIR" || die "git clone 失败：$REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "commit=$COMMIT"
echo "==== 2. Gradle 构建 Core / Effect-Immersive ===="
java -version 2>&1 | head -n 2
chmod +x gradlew
(./gradlew --no-daemon :Spectaculum-Core:assembleRelease :Spectaculum-Effect-Immersive:assembleRelease) > "$LOG_DIR/gradle.log" 2>&1 || {
  echo "---- 指定模块失败，尝试全量 assembleRelease ----"
  tail -n 40 "$LOG_DIR/gradle.log"
  ./gradlew --no-daemon assembleRelease > "$LOG_DIR/gradle.log" 2>&1 || { tail -n 80 "$LOG_DIR/gradle.log"; die "gradle 构建失败"; }
}
cp "$LOG_DIR/gradle.log" "$ART_DIR/gradle.log"
echo "==== 3. 收集 aar ===="
mkdir -p "$ART_DIR/spectaculum"
find . -path '*/build/outputs/aar/*.aar' -exec cp {} "$ART_DIR/spectaculum/" \;
ls -la "$ART_DIR/spectaculum"

echo "==== 5. 归档 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=protyposis/Spectaculum
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -maxdepth 2 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: spectaculum 构建完成（ref=${REF} commit=${COMMIT}）"