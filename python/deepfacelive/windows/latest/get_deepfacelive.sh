#!/bin/bash
set -euo pipefail

NAME='deepfacelive'
REPO_URL='https://github.com/iperov/DeepFaceLive.git'
WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. 宿主环境 ===="
uname -a || true
python --version || python3 --version

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 1. 取源码 ===="
REF="${REF_OVERRIDE:-master}"
log "ref=$REF"
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$REF" "$REPO_URL" "$SRC_DIR" || die "git clone 失败：$REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "commit=$COMMIT"

echo "==== 2. Python 语法编译校验 ===="
set +e
python -m compileall -q apps xlib modelhub main.py > "$LOG_DIR/compileall.log" 2>&1
rc=$?
set -e
cat "$LOG_DIR/compileall.log"
[ "$rc" -eq 0 ] || die "compileall 失败（rc=${rc}）"

echo "==== 3. 官方 Windows 便携版构建 ===="
set +e
python build/windows/WindowsBuilder.py --build-type dfl-windows \
  --release-dir "$WORK_DIR/release" --cache-dir "$WORK_DIR/cache" \
  --python-ver 3.8.10 --backend directml > "$LOG_DIR/builder.log" 2>&1
rc=$?
set -e
tail -n 60 "$LOG_DIR/builder.log"
cp "$LOG_DIR/builder.log" "$ART_DIR/builder.log"
if [ "$rc" -ne 0 ]; then
  die "WindowsBuilder 失败（rc=${rc}）"
fi

echo "==== 4. 收集产物 ===="
mkdir -p "$ART_DIR/deepfacelive"
cp -a "$WORK_DIR/release/." "$ART_DIR/deepfacelive/"
du -sh "$ART_DIR/deepfacelive"

echo "==== 5. 归档 ===="
cat > "$ART_DIR/VERSION.txt" <<EOF
project=iperov/DeepFaceLive
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
backend=directml
python=3.8.10
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -maxdepth 2 -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt 2>/dev/null || true )
echo "PASS: deepfacelive 构建完成（ref=${REF} commit=${COMMIT}）"