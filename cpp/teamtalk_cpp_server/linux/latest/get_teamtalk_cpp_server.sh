#!/usr/bin/env bash
# TeamTalk C++ 服务端（蘑菇街开源 IM TeamTalk 服务端聚合仓库 epochzh/TTServer 的 cpp 部分）
# Linux x86_64 源码构建。包含 login_server、route_server、msg_server、file_server、
# msfs（文件存储）以及 daeml 守护进程工具。
# 构建：上游 cpp/src/build.sh version <ver>（make + ar + p$(nproc)）；
# 冒烟：4 个服务端执行 `-v` 校验版本输出，msfs 校验 ELF 与动态库依赖完整。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='teamtalk-cpp-server'
REPO_URL='https://github.com/epochzh/TTServer.git'
WORK_DIR="$(pwd)/_teamtalk_cpp_server_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/TTServer"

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
echo "gcc=$(gcc --version 2>&1 | head -n 1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git gcc g++ make ar tar gzip sha256sum file; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 系统依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
    build-essential git ca-certificates uuid-dev libuuid1 file

echo "==== 2. 取源码（epochzh/TTServer master） ===="
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch master "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="0.0.1-${SHORT_COMMIT}"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 编译 C++ 服务端（build.sh version ${VERSION}） ===="
cd "$SRC_DIR/cpp/src"
# 2013 年代码的 Portable.h 自定义 byte 与 C++17 std::byte 冲突，msfs 固定用 gnu++11。
sed -i 's/^CFLAGS=/CFLAGS=-std=gnu++11 /' "$SRC_DIR/cpp/src/msfs/Makefile"
grep -q '^CFLAGS=-std=gnu++11 ' "$SRC_DIR/cpp/src/msfs/Makefile" || die "未能为 msfs Makefile 注入 gnu++11"
run build ./build.sh version "$VERSION"
grep -E '^server start listen|Build OK|OK!' "$LOG_DIR/build.log" | sed -n '1,40p' || true

missing=0
for b in login_server/login_server route_server/route_server msg_server/msg_server \
         file_server/file_server msfs/msfs tools/daeml; do
    if [ ! -x "$SRC_DIR/cpp/src/$b" ]; then
        echo "缺少编译产物: $b" >&2
        missing=1
        continue
    fi
    file "$SRC_DIR/cpp/src/$b" | grep -q 'ELF 64-bit' || { echo "$b 不是 ELF 可执行文件" >&2; missing=1; }
done
if [ "$missing" -ne 0 ]; then
    echo "---- build.log 末尾 ----" >&2
    tail -n 300 "$LOG_DIR/build.log" >&2 || true
    die "部分 C++ 组件编译失败"
fi
log "PASS: 编译产物齐全（login/route/msg/file/msfs/daeml）"

echo "==== 4. 冒烟：服务端 -v 版本自检 + msfs 依赖检查 ===="
smoke_dir="$WORK_DIR/smoke"
mkdir -p "$smoke_dir"
for pair in "login_server:login_server" "route_server:route_server" \
            "msg_server:msg_server" "file_server:file_server"; do
    dir="${pair%%:*}"
    bin="${pair##*:}"
    out="$smoke_dir/${bin}_version.log"
    set +e
    "$SRC_DIR/cpp/src/$dir/$bin" -v >"$out" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        cat "$out" >&2 || true
        die "${bin} -v 失败（exit=${rc}）"
    fi
    grep -q 'Server Version:' "$out" || die "${bin} -v 未输出版本"
    log "PASS: ${bin} -v -> $(head -n 1 "$out")"
done
run ldd-msfs ldd "$SRC_DIR/cpp/src/msfs/msfs"
if grep -q 'not found' "$LOG_DIR/ldd-msfs.log"; then
    cat "$LOG_DIR/ldd-msfs.log" >&2
    die "msfs 存在缺失动态库"
fi
log "PASS: msfs 动态库依赖完整"

echo "==== 5. 打包产物 ===="
PKG_NAME="${NAME}-${VERSION}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg/${PKG_NAME}"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"/{login_server,route_server,msg_server,file_server,msfs}
cp "$SRC_DIR/cpp/src/login_server/login_server" "$PKG_ROOT/login_server/"
cp "$SRC_DIR/cpp/src/login_server/loginserver.conf" "$PKG_ROOT/login_server/"
cp "$SRC_DIR/cpp/src/route_server/route_server" "$PKG_ROOT/route_server/"
cp "$SRC_DIR/cpp/src/route_server/routeserver.conf" "$PKG_ROOT/route_server/"
cp "$SRC_DIR/cpp/src/msg_server/msg_server" "$PKG_ROOT/msg_server/"
cp "$SRC_DIR/cpp/src/msg_server/msgserver.conf" "$PKG_ROOT/msg_server/"
cp "$SRC_DIR/cpp/src/file_server/file_server" "$PKG_ROOT/file_server/"
cp "$SRC_DIR/cpp/src/file_server/fileserver.conf" "$PKG_ROOT/file_server/"
cp "$SRC_DIR/cpp/src/msfs/msfs" "$PKG_ROOT/msfs/"
cp "$SRC_DIR/cpp/src/msfs/msfs.conf.example" "$PKG_ROOT/msfs/msfs.conf"
cp "$SRC_DIR/cpp/src/tools/daeml" "$PKG_ROOT/"
cp "$SRC_DIR/cpp/run/run.sh" "$SRC_DIR/cpp/run/restart.sh" "$PKG_ROOT/" 2>/dev/null || true
chmod +x "$PKG_ROOT"/run.sh "$PKG_ROOT"/restart.sh 2>/dev/null || true
cp "$SRC_DIR/README.md" "$PKG_ROOT/README.md"
printf '%s\n' "$VERSION" >"$PKG_ROOT/VERSION.txt"

git archive --format=tar --prefix="TTServer-${VERSION}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"

{
    for f in "$smoke_dir"/*_version.log; do
        echo "==== $(basename "$f") ===="
        cat "$f"
        echo
    done
    echo "==== ldd msfs ===="
    cat "$LOG_DIR/ldd-msfs.log"
} >"$ART_DIR/BUILD_SMOKE.log"
cp "$LOG_DIR/build.log" "$ART_DIR/build.log"

printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=epochzh/TTServer (TeamTalk C++ Server)"
    echo "repo=${REPO_URL}"
    echo "ref=master"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "gcc=$(gcc --version | head -n 1)"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "checks=build-sh-version,login-server-v,route-server-v,msg-server-v,file-server-v,msfs-ldd"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 6. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "源码包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,60p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: TeamTalk C++ Server 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
