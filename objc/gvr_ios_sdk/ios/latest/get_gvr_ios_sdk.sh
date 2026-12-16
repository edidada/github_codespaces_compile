#!/bin/bash
set -euo pipefail

NAME='gvr_ios_sdk'
REPO_URL='https://github.com/googlevr/gvr-ios-sdk.git'
WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. 宿主环境 ===="
uname -a
echo "cpus=$(sysctl -n hw.ncpu 2>/dev/null || nproc)"
xcodebuild -version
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

echo "==== 2. CocoaPods ===="
if ! command -v pod >/dev/null 2>&1; then
  brew install cocoapods > "$LOG_DIR/cocoapods_install.log" 2>&1 || sudo gem install cocoapods --no-document > "$LOG_DIR/cocoapods_install.log" 2>&1 || { tail -n 40 "$LOG_DIR/cocoapods_install.log"; die "cocoapods 安装失败"; }
fi
pod --version

echo "==== 3. pod install ===="
cd Samples/Panorama
set +e
pod install --repo-update > "$LOG_DIR/pod.log" 2>&1
rc=$?
set -e
tail -n 40 "$LOG_DIR/pod.log"
cp "$LOG_DIR/pod.log" "$ART_DIR/pod.log"
[ "$rc" -eq 0 ] || die "pod install 失败（rc=$rc）"

echo "==== 4. xcodebuild Panorama (iOS Simulator) ===="
set +e
xcodebuild -workspace Panorama.xcworkspace -scheme Panorama -configuration Release -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath "$WORK_DIR/dd" \
  IPHONEOS_DEPLOYMENT_TARGET=12.0 CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build > "$LOG_DIR/xcodebuild.log" 2>&1
rc=$?
set -e
tail -n 60 "$LOG_DIR/xcodebuild.log"
cp "$LOG_DIR/xcodebuild.log" "$ART_DIR/xcodebuild.log"
[ "$rc" -eq 0 ] || die "xcodebuild 失败（rc=$rc）"

echo "==== 5. 收集产物 ===="
mkdir -p "$ART_DIR/app"
find "$WORK_DIR/dd/Build/Products" -maxdepth 2 -name '*.app' -type d -exec cp -R {} "$ART_DIR/app/" \;
ls -la "$ART_DIR/app/"

echo "==== 6. 归档 ===="
cat > "$ART_DIR/VERSION.txt" <<EOF
project=googlevr/gvr-ios-sdk
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
sample=Panorama
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
echo "PASS: gvr_ios_sdk 构建完成（ref=${REF} commit=${COMMIT}）"