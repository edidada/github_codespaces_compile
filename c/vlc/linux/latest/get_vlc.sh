#!/bin/bash
set -euo pipefail

NAME='vlc'
REPO_URL='https://github.com/videolan/vlc.git'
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
REF="${REF_OVERRIDE:-3.0.24}"
log "ref=$REF"
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$REF" "$REPO_URL" "$SRC_DIR" || die "git clone 失败：$REPO_URL @ $REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "commit=$COMMIT"

echo "==== 2. 安装编译依赖 ===="
if ! grep -qE '^deb-src ' /etc/apt/sources.list 2>/dev/null; then
  sudo cp /etc/apt/sources.list /etc/apt/sources.list.bak 2>/dev/null || true
  sudo sed -i 's/^# deb-src/deb-src/g; s/^#deb-src/deb-src/g' /etc/apt/sources.list 2>/dev/null || true
fi
sudo apt-get update -qq >/dev/null 2>&1 || true
sudo apt-get build-dep -y vlc > "$LOG_DIR/builddep.log" 2>&1 || echo "WARN: apt-get build-dep 部分失败"
for pkg in build-essential autoconf automake libtool pkg-config gettext bison flex; do
  sudo apt-get install -y -qq "$pkg" >/dev/null 2>&1 || echo "WARN: apt $pkg failed"
done

echo "==== 3. bootstrap + configure ===="
set +e
./bootstrap > "$LOG_DIR/bootstrap.log" 2>&1
rc=$?
if [ "$rc" -eq 0 ]; then
  ./configure --disable-nls --disable-qt --disable-skins2 --disable-lua > "$LOG_DIR/configure.log" 2>&1
  rc=$?
fi
tail -n 40 "$LOG_DIR/configure.log" 2>/dev/null || tail -n 40 "$LOG_DIR/bootstrap.log"
cp "$LOG_DIR/configure.log" "$ART_DIR/configure.log" 2>/dev/null || cp "$LOG_DIR/bootstrap.log" "$ART_DIR/bootstrap.log"
set -e
[ "$rc" -eq 0 ] || die "configure 失败（rc=${rc}）"

echo "==== 4. make ===="
set +e
make -j"$(nproc)" > "$LOG_DIR/make.log" 2>&1
rc=$?
set -e
tail -n 50 "$LOG_DIR/make.log"
cp "$LOG_DIR/make.log" "$ART_DIR/make.log"
[ "$rc" -eq 0 ] || die "make 失败（rc=${rc}）"

echo "==== 5. 收集产物 ===="
mkdir -p "$ART_DIR/vlc/bin" "$ART_DIR/vlc/lib"
cp vlc "$ART_DIR/vlc/bin/" || die "缺少 vlc 可执行文件"
cp -a lib/.libs/libvlccore.so* "$ART_DIR/vlc/lib/" 2>/dev/null || cp -a src/.libs/libvlccore.so* "$ART_DIR/vlc/lib/" 2>/dev/null || true
"$ART_DIR/vlc/bin/vlc" --version 2>&1 | head -n 3 || true
ls -lh "$ART_DIR/vlc/bin/" "$ART_DIR/vlc/lib/" 2>/dev/null || true

echo "==== 6. 归档 ===="
cat > "$ART_DIR/VERSION.txt" <<EOF
project=videolan/vlc
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
echo "PASS: vlc 构建完成（ref=${REF} commit=${COMMIT}）"