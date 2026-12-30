#!/usr/bin/env bash
# shardnet（Adel-Ayoub/shardnet）Linux x86_64 源码构建。
# 上游是 Zig 0.14.x 实现的用户态 TCP/IP 栈（CUBIC + BBRv2）。
# 构建/验证对齐上游 CI：zig build、zig build test、docs、example、bench、
# soak、interop 构建与真实 TAP 互通冒烟、macOS 交叉编译检查；随后以
# ReleaseFast 重新构建 Linux 库与示例并打包发行包与源码快照。
set -euo pipefail

NAME='shardnet'
REPO_URL='https://github.com/Adel-Ayoub/shardnet.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/shardnet"
STAGE_ROOT="$WORK_DIR/stage"
RELEASE_PREFIX="$WORK_DIR/release"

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
        tail -n 220 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "zig=$(zig version 2>&1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
command -v git >/dev/null || die "缺少 git"
command -v zig >/dev/null || die "缺少 zig"

ZIG_VERSION="$(zig version)"
case "$ZIG_VERSION" in
    0.14.*) ;;
    *) die "shardnet 需要 Zig 0.14.x，当前 ${ZIG_VERSION}" ;;
esac

echo "==== 1. 系统依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
    libev-dev netcat-openbsd dnsmasq-base iputils-ping iproute2 curl

echo "==== 2. 取源码 ===="
run clone git -c core.autocrlf=false clone --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
TAG="$(git describe --tags --always --match 'v*' 2>/dev/null || true)"
VERSION="git-${SHORT_COMMIT}"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT} describe=${TAG} zig=${ZIG_VERSION}"

echo "==== 3. 测试与全量构建（对齐上游 CI） ===="
run build-default zig build
run test zig build test
run docs zig build docs --prefix "$RELEASE_PREFIX"
run interop-build zig build interop
run interop-live sudo bash scripts/interop_smoke.sh "$SRC_DIR/zig-out/bin/interop_tap"
run example zig build example
run bench zig build bench
run soak zig build soak
run cross-aarch64-macos zig build -Dtarget=aarch64-macos --prefix "$WORK_DIR/cross-macos-aarch64"
run cross-x86_64-macos zig build -Dtarget=x86_64-macos --prefix "$WORK_DIR/cross-macos-x86_64"

echo "==== 4. ReleaseFast 发行构建 ===="
run release-build zig build -Doptimize=ReleaseFast --prefix "$RELEASE_PREFIX"
run release-example zig build example -Doptimize=ReleaseFast --prefix "$RELEASE_PREFIX"
run release-bench zig build bench -Doptimize=ReleaseFast --prefix "$RELEASE_PREFIX"
run release-soak zig build soak -Doptimize=ReleaseFast --prefix "$RELEASE_PREFIX"
run release-interop zig build interop -Doptimize=ReleaseFast --prefix "$RELEASE_PREFIX"

[ -f "$RELEASE_PREFIX/lib/libshardnet.a" ] || die "缺少 libshardnet.a"
[ -f "$RELEASE_PREFIX/lib/libshardnet.so" ] || die "缺少 libshardnet.so"
[ -x "$RELEASE_PREFIX/bin/interop_tap" ] || die "缺少 interop_tap"
[ -f "$RELEASE_PREFIX/docs/index.html" ] || die "缺少文档 index.html"

echo "==== 5. 打包产物 ===="
STAGE_PKG="$STAGE_ROOT/${NAME}-${VERSION}-linux-x64"
rm -rf "$STAGE_ROOT"
mkdir -p "$STAGE_PKG"
cp -a "$RELEASE_PREFIX/lib" "$STAGE_PKG/lib"
cp -a "$RELEASE_PREFIX/bin" "$STAGE_PKG/bin"
cp -a "$RELEASE_PREFIX/docs" "$STAGE_PKG/docs"
cp README.md LICENSE "$STAGE_PKG/"
printf '%s\n' "$VERSION" > "$STAGE_PKG/VERSION.txt"

git archive --format=tar --prefix="${NAME}-${VERSION}/" HEAD | gzip -n > "$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$STAGE_ROOT" -czf "$ART_DIR/${NAME}-${VERSION}-linux-x64.tar.gz" "${NAME}-${VERSION}-linux-x64"

cp "$LOG_DIR/test.log" "$ART_DIR/${NAME}-test.log"
cp "$LOG_DIR/interop-live.log" "$ART_DIR/${NAME}-interop.log"
{
    echo "==== zig build test ===="
    cat "$LOG_DIR/test.log"
    echo
    echo "==== live TAP interop ===="
    cat "$LOG_DIR/interop-live.log"
} > "$ART_DIR/BUILD_SMOKE.log"

printf '%s\n' "$VERSION" > "$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"
{
    echo "project=Adel-Ayoub/shardnet"
    echo "repo=${REPO_URL}"
    echo "ref=${BRANCH}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "describe=${TAG}"
    echo "zig=${ZIG_VERSION}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "artifact=${NAME}-${VERSION}-linux-x64.tar.gz"
    echo "checks=zig-build,zig-test,docs,example,bench,soak,interop-live,cross-macos,release"
} > "$ART_DIR/BUILD-INFO.txt"

echo "==== 6. 产物校验 ===="
[ -s "$ART_DIR/${NAME}-${VERSION}-linux-x64.tar.gz" ] || die "release tarball 为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "source tarball 为空"
grep -q '\[smoke\] all interop scenarios passed' "$LOG_DIR/interop-live.log" || die "互通冒烟未全部通过"
tar -tzf "$ART_DIR/${NAME}-${VERSION}-linux-x64.tar.gz" | sed -n '1,45p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: shardnet 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
