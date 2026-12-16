#!/bin/bash
set -euo pipefail

NAME='freefall'
REPO_URL='https://github.com/walidboulanouar/freefall.git'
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
REF="${REF_OVERRIDE:-main}"
log "ref=$REF"
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$REF" "$REPO_URL" "$SRC_DIR" || die "git clone 失败：$REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "commit=$COMMIT"

echo "==== 2. Swift 6 工具链 ===="
swift --version

echo "==== 3. 构建 Freefall.app（bundle.sh） ===="
sh app/scripts/bundle.sh > "$LOG_DIR/bundle.log" 2>&1 || { tail -n 80 "$LOG_DIR/bundle.log"; die "bundle.sh 构建失败"; }
tail -n 15 "$LOG_DIR/bundle.log"
cp "$LOG_DIR/bundle.log" "$ART_DIR/bundle.log"

echo "==== 4. 构建 Python brain wheel ===="
python3 --version
python3 -m pip wheel --quiet --no-deps -w "$ART_DIR" . > "$LOG_DIR/pip-wheel.log" 2>&1 || { tail -n 60 "$LOG_DIR/pip-wheel.log"; die "python wheel 构建失败"; }

echo "==== 5. 收集产物 ===="
mkdir -p "$ART_DIR/app"
cp -R app/build/Freefall.app "$ART_DIR/app/" || die "缺少 Freefall.app"
cp -R app/build/FixtureApp.app "$ART_DIR/app/" || die "缺少 FixtureApp.app"
cp app/build/freefall-client "$ART_DIR/app/" || die "缺少 freefall-client"
codesign --verify --strict "$ART_DIR/app/Freefall.app" || die "codesign 校验失败"
du -sh "$ART_DIR/app/"*

echo "==== 6. 归档 ===="
[ -n "$(ls -A "$ART_DIR" 2>/dev/null)" ] || die "产物目录为空"
cat > "$ART_DIR/VERSION.txt" <<EOF
project=walidboulanouar/freefall
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
echo "---- 产物清单 ----"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: freefall 构建完成（ref=${REF} commit=${COMMIT}）"