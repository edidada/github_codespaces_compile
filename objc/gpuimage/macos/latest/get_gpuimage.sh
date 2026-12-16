#!/bin/bash
set -euo pipefail

NAME='gpuimage'
REPO_URL='https://github.com/BradLarson/GPUImage.git'
WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. 宿主环境 ===="
uname -a
echo "cpus=$(sysctl -n hw.ncpu 2>/dev/null || nproc)"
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
echo "==== 2. xcodebuild 构建 GPUImage.framework (macOS) ===="
xcodebuild -version
xcodebuild -project framework/GPUImageMac.xcodeproj -list
if ! xcodebuild -project framework/GPUImageMac.xcodeproj -target GPUImage -configuration Release -sdk macosx CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO MACOSX_DEPLOYMENT_TARGET=11.0 build > "$LOG_DIR/xcodebuild.log" 2>&1; then
  tail -n 40 "$LOG_DIR/xcodebuild.log"
  cp "$LOG_DIR/xcodebuild.log" "$ART_DIR/xcodebuild.log"
  die "xcodebuild failed"
fi
[ "$rc" -eq 0 ] || die "xcodebuild 失败（rc=$rc）"
echo "==== 3. 收集产出 framework ===="
found=0
while IFS= read -r fw; do
  [ -n "$fw" ] || continue
  cp -R "$fw" "$ART_DIR/" && found=1
done < <(find . -maxdepth 6 -name 'GPUImage.framework' -type d 2>/dev/null)
[ "$found" -eq 1 ] || die "未找到 GPUImage.framework"
ls -la "$ART_DIR/GPUImage.framework"

echo "==== 5. 归档 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=BradLarson/GPUImage
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -maxdepth 2 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: gpuimage 构建完成（ref=${REF} commit=${COMMIT}）"
