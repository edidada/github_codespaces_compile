#!/usr/bin/env bash
# TeamTalk 5 SDK（BearWare/TeamTalk5）Linux x86_64 核心库构建。
# 上游 C++ 源码用 CMake 构建 libTeamTalk5.so / libTeamTalk5Pro.so。
# 本脚本动态解析最新 v5.x 稳定 tag，使用发行版 ACE/OpenSSL/zlib，
# 关闭 FFmpeg/WebRTC/VPX/Opus/Ogg/Speex/PortAudio 等可选媒体可选件以控制体积与耗时。
# 冒烟：gcc 编译链接 libTeamTalk5.so 的小程序并调用 TT_GetVersion()，
# 并用 readelf/nm 校验共享库 SONAME 与导出符号。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='teamtalk5'
REPO_URL='https://github.com/BearWare/TeamTalk5.git'
WORK_DIR="$(pwd)/_teamtalk5_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/TeamTalk5"
BUILD_DIR="$WORK_DIR/cmake-build"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run() {
    local name="$1"; shift
    local logf="$LOG_DIR/${name}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${name}: $*"
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${name} 失败（exit=${rc}），日志末尾 ----" >&2
        tail -n 240 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "gcc=$(gcc --version | head -n 1 || true)"
echo "cmake=$(cmake --version | head -n 1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git gcc g++ cmake make pkg-config readelf nm tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 安装系统依赖（ACE/ACE_INet/ACE_SSL/OpenSSL/zlib/tinyxml2/miniupnpc） ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
    build-essential ca-certificates git cmake make pkg-config \
    libace-dev libace-inet-dev libace-ssl-dev libace-inet-ssl-dev \
    libssl-dev zlib1g-dev libtinyxml2-dev libminiupnpc-dev \
    libspeex-dev libspeexdsp-dev binutils file
sudo apt-get clean

echo "==== 2. 解析最新 v5 稳定 tag 并取源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" 'v[0-9]*' \
    | sed 's#.*refs/tags/##' | grep -E '^v5(\.[0-9]+)+$' \
    | sort -V | tail -n 1)"
[ -n "$TAG" ] || die "未解析到 TeamTalk5 稳定 tag"
log "最新稳定 tag=${TAG}"
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch "$TAG" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="${TAG#v}-${SHORT_COMMIT}"
log "PASS: source ready version=${VERSION} tag=${TAG} commit=${SHORT_COMMIT}"

echo "==== 3. CMake 配置与编译（Release，关闭可选媒体组件） ===="
run cmake-configure cmake -S "$SRC_DIR" -B "$BUILD_DIR" -G "Unix Makefiles" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_POSITION_INDEPENDENT_CODE=ON \
    -DCMAKE_INSTALL_PREFIX="$WORK_DIR/install" \
    -DBUILD_TEAMTALK_CORE=ON \
    -DBUILD_TEAMTALK_LIBRARIES=OFF \
    -DBUILD_TEAMTALK_CLIENTS=OFF \
    -DBUILD_TEAMTALK_SERVERS=OFF \
    -DBUILD_TEAMTALK_DOCUMENTATION=OFF \
    -DBUILD_TEAMTALK_LIBRARY_DLL=ON \
    -DBUILD_TEAMTALK_LIBRARY_LIB=OFF \
    -DBUILD_TEAMTALK_LIBRARY_DLLPRO=ON \
    -DBUILD_TEAMTALK_LIBRARY_LIBPRO=OFF \
    -DBUILD_TEAMTALK_LIBRARY_UNITTEST_CATCH2=OFF \
    -DBUILD_TEAMTALK_SERVER_SRVEXE=OFF \
    -DBUILD_TEAMTALK_SERVER_SRVEXEPRO=OFF \
    -DFEATURE_FFMPEG=OFF -DFEATURE_LIBVPX=OFF -DFEATURE_OGG=OFF \
    -DFEATURE_OPUS=OFF -DFEATURE_OPUSTOOLS=OFF -DFEATURE_SPEEX=OFF \
    -DFEATURE_SPEEXDSP=OFF -DFEATURE_WEBRTC=OFF -DFEATURE_PORTAUDIO=OFF \
    -DTOOLCHAIN_ACE=OFF -DTOOLCHAIN_OPENSSL=OFF -DTOOLCHAIN_ZLIB=OFF \
    -DTOOLCHAIN_MINIUPNPC=OFF -DTOOLCHAIN_TINYXML2=OFF -DTOOLCHAIN_CATCH2=OFF \
    -DTOOLCHAIN_FFMPEG=OFF -DTOOLCHAIN_OGG=OFF -DTOOLCHAIN_OPUS=OFF \
    -DTOOLCHAIN_PORTAUDIO=OFF -DTOOLCHAIN_SPEEX=OFF -DTOOLCHAIN_SPEEXDSP=OFF \
    -DTOOLCHAIN_LIBVPX=OFF

run cmake-build cmake --build "$BUILD_DIR" --target TeamTalk5DLL TeamTalk5ProDLL -j"$(nproc)"

TT_DLL_DIR="$SRC_DIR/Library/TeamTalk_DLL"
[ -s "$TT_DLL_DIR/libTeamTalk5.so" ] || die "未生成 libTeamTalk5.so"
[ -s "$TT_DLL_DIR/libTeamTalk5Pro.so" ] || die "未生成 libTeamTalk5Pro.so"
TT_DLL_REAL="$(readlink -f "$TT_DLL_DIR/libTeamTalk5.so")"
TT_PRO_REAL="$(readlink -f "$TT_DLL_DIR/libTeamTalk5Pro.so")"
log "PASS: 编译产物 libTeamTalk5.so=$(stat -c%s "$TT_DLL_REAL") bytes, libTeamTalk5Pro.so=$(stat -c%s "$TT_PRO_REAL") bytes"
readelf -d "$TT_DLL_REAL" >"$LOG_DIR/readelf-teamttalk5.log" 2>&1 || true
readelf -d "$TT_PRO_REAL" >"$LOG_DIR/readelf-teamttalk5pro.log" 2>&1 || true
nm -D --defined-only "$TT_DLL_REAL" >"$LOG_DIR/nm-teamttalk5.log" 2>&1 || true
grep -qE 'TT_GetVersion' "$LOG_DIR/nm-teamttalk5.log" || die "libTeamTalk5.so 缺少导出符号 TT_GetVersion"
grep -qE 'SONAME.*libTeamTalk5\.so' "$LOG_DIR/readelf-teamttalk5.log" || die "libTeamTalk5.so 缺少 SONAME"
grep -qE 'SONAME.*libTeamTalk5Pro\.so' "$LOG_DIR/readelf-teamttalk5pro.log" || die "libTeamTalk5Pro.so 缺少 SONAME"

echo "==== 4. 冒烟：编译并运行链接 libTeamTalk5.so 的 C 程序 ===="
SMOKE_DIR="$WORK_DIR/smoke"
mkdir -p "$SMOKE_DIR"
cat >"$SMOKE_DIR/tt5_smoke.c" <<'EOF'
#include "TeamTalk.h"
#include <stdio.h>
#include <string.h>

int main(void) {
    const TTCHAR* v = TT_GetVersion();
    if (v == NULL) {
        fprintf(stderr, "TT_GetVersion returned NULL\n");
        return 1;
    }
    if (strlen((const char*) v) == 0) {
        fprintf(stderr, "TT_GetVersion returned empty string\n");
        return 2;
    }
    printf("TeamTalk5 version: %s\n", (const char*) v);
    return 0;
}
EOF
export LD_LIBRARY_PATH="$TT_DLL_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
run smoke-compile gcc -O2 -Wall -Wextra \
    -I"$TT_DLL_DIR" "$SMOKE_DIR/tt5_smoke.c" \
    -L"$TT_DLL_DIR" -Wl,-rpath,'$ORIGIN/../lib' -lTeamTalk5 \
    -o "$SMOKE_DIR/tt5_smoke"
run smoke-run "$SMOKE_DIR/tt5_smoke"
grep -Eq '^TeamTalk5 version: [0-9]+\.[0-9]+' "$LOG_DIR/smoke-run.log" \
    || die "TT_GetVersion 输出异常"
log "PASS: $(cat "$LOG_DIR/smoke-run.log" | tr '\n' ' ')"

echo "==== 5. 打包产物 ===="
PKG_NAME="${NAME}-${VERSION}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg/${PKG_NAME}"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT/lib" "$PKG_ROOT/include" "$PKG_ROOT/smoke"
find "$TT_DLL_DIR" -maxdepth 1 -name 'libTeamTalk5*.so*' -exec cp -a {} "$PKG_ROOT/lib/" \;
cp "$TT_DLL_DIR/TeamTalk.h" "$TT_DLL_DIR/TeamTalkSrv.h" "$PKG_ROOT/include/"
cp "$SMOKE_DIR/tt5_smoke.c" "$PKG_ROOT/smoke/"
cp "$SRC_DIR/LICENSE.txt" "$PKG_ROOT/LICENSE.txt" 2>/dev/null || true
printf '%s\n' "$VERSION" >"$PKG_ROOT/VERSION.txt"

git archive --format=tar --prefix="TeamTalk5-${VERSION}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"

{
    echo "==== gcc ===="
    gcc --version | head -n 1
    echo "==== cmake ===="
    cmake --version | head -n 1
    echo "==== readelf libTeamTalk5.so ===="
    cat "$LOG_DIR/readelf-teamttalk5.log"
    echo "==== readelf libTeamTalk5Pro.so ===="
    cat "$LOG_DIR/readelf-teamttalk5pro.log"
    echo "==== exported TT_ symbols ===="
    grep -E ' TT_' "$LOG_DIR/nm-teamttalk5.log" | sed -n '1,40p'
    echo "==== smoke ===="
    cat "$LOG_DIR/smoke-run.log"
} >"$ART_DIR/BUILD_SMOKE.log"
cp "$LOG_DIR/cmake-configure.log" "$ART_DIR/configure.log"
cp "$LOG_DIR/cmake-build.log" "$ART_DIR/build.log"
cp "$LOG_DIR/nm-teamttalk5.log" "$ART_DIR/nm-teamttalk5.log"

printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=BearWare/TeamTalk5 (TeamTalk 5 SDK core libraries)"
    echo "repo=${REPO_URL}"
    echo "tag=${TAG}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "gcc=$(gcc --version | head -n 1)"
    echo "cmake=$(cmake --version | head -n 1)"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "libs=libTeamTalk5.so,libTeamTalk5Pro.so"
    echo "features=ace,openssl,zlib; ffmpeg/webRTC/vpx/opus/ogg/speex/portaudio disabled"
    echo "checks=cmake-configure,cmake-build,elf-soname,tt-get-version"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 6. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "源码包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,60p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: TeamTalk5 构建打包完成（version=${VERSION} tag=${TAG} commit=${SHORT_COMMIT}）"
