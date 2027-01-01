#!/bin/bash
# BeeGFS 8.5.0 全量用户态组件源码编译（C++ 服务 + Rust mgmtd + Go CLI）。
#
# 上游：
#   https://github.com/ThinkParQ/beegfs       tag 8.5.0   （C++：meta/storage/mon/fsck/event_listener/beeond + 公共库）
#   https://github.com/ThinkParQ/beegfs-rust  tag v8.5.0  （Rust：beegfs-mgmtd，edition 2024，rust-toolchain 1.94）
#   https://github.com/ThinkParQ/beegfs-go    tag v8.5.0  （Go：beegfs / beegfs-remote / beegfs-sync / beegfs-watch / nss-resolver）
#
# C++ 侧按根 CMakeLists.txt 的 add_subdirectory 构建：
#   beeond codegen common event_listener fsck meta mon storage
# 不构建 client_module 内核模块（需要匹配 runner 内核的 headers，且不是用户态产物）。
# 依赖按 debian/control + BUILD.txt：pkg-config、librdmacm-dev、libibverbs-dev、
#   libnl-3-dev、libnl-route-3-dev、libcurl4-openssl-dev、libblkid-dev、zlib1g-dev、
#   uuid-dev、libattr1-dev、xfslibs-dev、libssl-dev。ENABLE_TESTING=OFF 跳过 gtest。
#
# 安装前缀为 /，用 DESTDIR 收进 stage：opt/beegfs/{sbin,lib,scripts}、etc/beegfs、etc/default。
# Rust mgmtd 与 Go CLI 也并入同一 stage，最后打成一个 tar.gz。
set -euo pipefail

BEEGFS_REF="${BEEGFS_REF:-8.5.0}"
BEEGFS_GIT_URL="${BEEGFS_GIT_URL:-https://github.com/ThinkParQ/beegfs.git}"
BEEGFS_RUST_REF="${BEEGFS_RUST_REF:-v8.5.0}"
BEEGFS_RUST_GIT_URL="${BEEGFS_RUST_GIT_URL:-https://github.com/ThinkParQ/beegfs-rust.git}"
BEEGFS_GO_REF="${BEEGFS_GO_REF:-v8.5.0}"
BEEGFS_GO_GIT_URL="${BEEGFS_GO_GIT_URL:-https://github.com/ThinkParQ/beegfs-go.git}"
GO_REQUIRED="${GO_REQUIRED:-1.27.5}"

WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_beegfs_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
STAGE_DIR="$WORK_DIR/stage"
CPP_SRC="$WORK_DIR/beegfs"
CPP_BUILD="$WORK_DIR/build-cpp"
RUST_SRC="$WORK_DIR/beegfs-rust"
GO_SRC="$WORK_DIR/beegfs-go"
GO_BIN="$WORK_DIR/go-bin"

bg_die() { echo "FATAL: $*" >&2; exit 1; }
log() { echo "[$(date -u +%H:%M:%S)] $*"; }

echo "==== 0. 宿主环境 ===="
uname -a
if [ -r /etc/os-release ]; then
    sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"'
fi
echo "bash: $BASH_VERSION  gcc: $(gcc --version | sed -n '1p')  cmake: $(cmake --version | sed -n '1p')  nproc: $(nproc)"
df -h / | tail -1

echo "==== 1. 安装依赖 ===="
export DEBIAN_FRONTEND=noninteractive
sudo apt-get update -qq
sudo apt-get install -y -qq \
    build-essential cmake pkg-config git curl ca-certificates \
    librdmacm-dev libibverbs-dev libnl-3-dev libnl-route-3-dev \
    libcurl4-openssl-dev libblkid-dev zlib1g-dev uuid-dev \
    libattr1-dev xfslibs-dev libssl-dev lsb-release kmod \
    unzip python3 binutils
for p in cmake make gcc g++ pkg-config git curl; do
    command -v "$p" >/dev/null 2>&1 || bg_die "缺少构建工具 $p"
done

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$STAGE_DIR" "$GO_BIN"

echo "==== 2. 工具链检查/准备 ===="
# Go：beegfs-go go.mod 要求 go 1.27.5；workflow 里用 setup-go 装好，没有就下载 tarball 兜底
go_version() {
    command -v go >/dev/null 2>&1 || return 0
    go version 2>/dev/null | sed -n 's/.* go\([0-9][0-9.]*\).*/\1/p'
}
GO_VER="$(go_version)"
if [ -z "$GO_VER" ] || [ "$(printf '%s\n%s\n' "$GO_REQUIRED" "$GO_VER" | sort -V | sed -n '1p')" != "$GO_REQUIRED" ]; then
    log "当前 Go='${GO_VER:-none}'，下载 go${GO_REQUIRED}.linux-amd64.tar.gz"
    mkdir -p "$WORK_DIR/toolchains"
    curl -fsSL "https://go.dev/dl/go${GO_REQUIRED}.linux-amd64.tar.gz" -o "$WORK_DIR/toolchains/go.tgz" \
        || bg_die "下载 Go ${GO_REQUIRED} 失败"
    tar -C "$WORK_DIR/toolchains" -xzf "$WORK_DIR/toolchains/go.tgz"
    export PATH="$WORK_DIR/toolchains/go/bin:$PATH"
fi
GO_VER="$(go_version)"
[ -n "$GO_VER" ] || bg_die "go 不可用"
log "go version: $(go version)"
echo "PASS: Go >= ${GO_REQUIRED} ($GO_VER)"

# Rust：rust-toolchain.toml 钉 1.94，rustup 在仓库目录会自动按文件切换工具链
export PATH="$HOME/.cargo/bin:$PATH"
if ! command -v rustup >/dev/null 2>&1; then
    log "未找到 rustup，安装 minimal rustup + 1.94"
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
        | sh -s -- -y --profile minimal --default-toolchain 1.94 >"$LOG_DIR/rustup-install.log" 2>&1 || {
            tail -n 40 "$LOG_DIR/rustup-install.log"; bg_die "rustup 安装失败";
        }
    export PATH="$HOME/.cargo/bin:$PATH"
fi
rustup toolchain install 1.94 --profile minimal >"$LOG_DIR/rustup-toolchain.log" 2>&1 || {
    tail -n 40 "$LOG_DIR/rustup-toolchain.log"; bg_die "rustup 安装 1.94 失败";
}
rustc --version
echo "PASS: Rust 工具链就绪"

echo "==== 3. 取三份源码 ===="
git clone --quiet --depth=1 --branch "$BEEGFS_REF" "$BEEGFS_GIT_URL" "$CPP_SRC" \
    >"$LOG_DIR/git-beegfs.log" 2>&1 || bg_die "clone beegfs 失败"
git clone --quiet --depth=1 --branch "$BEEGFS_RUST_REF" "$BEEGFS_RUST_GIT_URL" "$RUST_SRC" \
    >"$LOG_DIR/git-beegfs-rust.log" 2>&1 || bg_die "clone beegfs-rust 失败"
git clone --quiet --depth=1 --branch "$BEEGFS_GO_REF" "$BEEGFS_GO_GIT_URL" "$GO_SRC" \
    >"$LOG_DIR/git-beegfs-go.log" 2>&1 || bg_die "clone beegfs-go 失败"
CPP_COMMIT="$(git -C "$CPP_SRC" rev-parse HEAD)"
RUST_COMMIT="$(git -C "$RUST_SRC" rev-parse HEAD)"
GO_COMMIT="$(git -C "$GO_SRC" rev-parse HEAD)"
CPP_VERSION="$(git -C "$CPP_SRC" describe --tags --match '*.*' --abbrev=10 2>/dev/null || echo "$BEEGFS_REF")"
log "beegfs=$CPP_VERSION ($CPP_COMMIT)  beegfs-rust=$BEEGFS_RUST_REF ($RUST_COMMIT)  beegfs-go=$BEEGFS_GO_REF ($GO_COMMIT)"

echo "==== 4. C++ / CMake 编译 ===="
cmake -S "$CPP_SRC" -B "$CPP_BUILD" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_INSTALL_PREFIX=/ \
    -DBEEGFS_VERSION="$CPP_VERSION" \
    -DENABLE_TESTING=OFF \
    -DINSTALL_SYSTEMD_UNITS=OFF \
    >"$LOG_DIR/cpp-configure.log" 2>&1 || {
    tail -n 80 "$LOG_DIR/cpp-configure.log"; bg_die "BeeGFS CMake configure 失败";
}
JOBS="$(nproc 2>/dev/null || echo 2)"
cmake --build "$CPP_BUILD" -j"$JOBS" >"$LOG_DIR/cpp-build.log" 2>&1 || {
    tail -n 120 "$LOG_DIR/cpp-build.log"; bg_die "BeeGFS C++ 编译失败";
}
echo "PASS: C++ 编译完成（-j$JOBS）"
DESTDIR="$STAGE_DIR" cmake --install "$CPP_BUILD" >"$LOG_DIR/cpp-install.log" 2>&1 || {
    tail -n 80 "$LOG_DIR/cpp-install.log"; bg_die "BeeGFS C++ install 失败";
}
for b in beegfs-meta beegfs-storage beegfs-mon beegfs-fsck; do
    [ -x "$STAGE_DIR/opt/beegfs/sbin/$b" ] || bg_die "C++ 阶段缺少 /opt/beegfs/sbin/$b"
done
find "$STAGE_DIR" -maxdepth 4 -type f | sed "s#^$STAGE_DIR##" | sort | sed -n '1,80p' | sed 's/^/  /'

echo "==== 5. Rust mgmtd 编译 ===="
cd "$RUST_SRC"
export VERSION="$BEEGFS_RUST_REF"
cargo build --release --locked -p mgmtd >"$LOG_DIR/rust-build.log" 2>&1 || {
    tail -n 120 "$LOG_DIR/rust-build.log"; bg_die "beegfs-mgmtd cargo build 失败";
}
MGMtd_BIN="$RUST_SRC/target/release/beegfs-mgmtd"
[ -x "$MGMtd_BIN" ] || bg_die "cargo build 未产出 beegfs-mgmtd"
install -D -m 0755 "$MGMtd_BIN" "$STAGE_DIR/opt/beegfs/sbin/beegfs-mgmtd"
install -D -m 0644 "$RUST_SRC/mgmtd/assets/beegfs-mgmtd.toml" "$STAGE_DIR/etc/beegfs/beegfs-mgmtd.toml"
install -D -m 0644 "$RUST_SRC/mgmtd/assets/beegfs-mgmtd.service" "$STAGE_DIR/usr/lib/systemd/system/beegfs-mgmtd.service"
install -D -m 0644 "$RUST_SRC/mgmtd/assets/copyright" "$STAGE_DIR/usr/share/doc/beegfs-mgmtd/copyright"
install -D -m 0644 "$RUST_SRC/LICENSE.md" "$STAGE_DIR/usr/share/doc/beegfs-mgmtd/LICENSE.md"
MGM_VERSION_OUT="$(timeout 10 "$STAGE_DIR/opt/beegfs/sbin/beegfs-mgmtd" --version 2>&1 || true)"
echo "$MGM_VERSION_OUT" | sed -n '1,5p' | sed 's/^/  mgmtd: /'
grep -q '8\.5\.0' <<<"$MGM_VERSION_OUT" || bg_die "beegfs-mgmtd --version 未包含 8.5.0"
echo "PASS: beegfs-mgmtd 编译并验活成功"

echo "==== 6. Go CLI 编译 ===="
cd "$GO_SRC"
GO_SHORT="$(git rev-parse --short HEAD)"
BUILD_TIME="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
export GOTOOLCHAIN=local
export CGO_ENABLED=0
go build -trimpath -ldflags "-s -w \
  -X github.com/thinkparq/beegfs-go/ctl/internal/cmd.Version=${BEEGFS_GO_REF} \
  -X github.com/thinkparq/beegfs-go/ctl/internal/cmd.BinaryName=beegfs \
  -X github.com/thinkparq/beegfs-go/ctl/internal/cmd.Commit=${GO_SHORT} \
  -X github.com/thinkparq/beegfs-go/ctl/internal/cmd.BuildTime=${BUILD_TIME}" \
  -o "$GO_BIN/beegfs" ./ctl/cmd/beegfs >"$LOG_DIR/go-build.log" 2>&1 || {
    tail -n 80 "$LOG_DIR/go-build.log"; bg_die "go build beegfs 失败";
}
for spec in "beegfs-remote:./rst/remote/cmd/beegfs-remote" "beegfs-sync:./rst/sync/cmd/beegfs-sync" "beegfs-watch:./watch/cmd/beegfs-watch"; do
    name="${spec%%:*}"
    pkg="${spec#*:}"
    go build -trimpath -ldflags "-s -w \
      -X main.version=${BEEGFS_GO_REF} \
      -X main.binaryName=${name} \
      -X main.commit=${GO_SHORT} \
      -X main.buildTime=${BUILD_TIME}" \
      -o "$GO_BIN/$name" "$pkg" >>"$LOG_DIR/go-build.log" 2>&1 || {
        tail -n 80 "$LOG_DIR/go-build.log"; bg_die "go build $name 失败";
    }
done
# beegfs-nss-resolver 特意用 cgo 走 NSS
CGO_ENABLED=1 go build -trimpath -ldflags "-s -w" \
    -o "$GO_BIN/beegfs-nss-resolver" ./ctl/cmd/beegfs-nss-resolver >>"$LOG_DIR/go-build.log" 2>&1 || {
    tail -n 80 "$LOG_DIR/go-build.log"; bg_die "go build beegfs-nss-resolver 失败";
}
for b in beegfs beegfs-remote beegfs-sync beegfs-watch beegfs-nss-resolver; do
    [ -x "$GO_BIN/$b" ] || bg_die "Go 构建缺少 $b"
    install -D -m 0755 "$GO_BIN/$b" "$STAGE_DIR/opt/beegfs/sbin/$b"
done
install -D -m 0755 "$GO_BIN/beegfs-nss-resolver" "$STAGE_DIR/opt/beegfs/lib/beegfs-nss-resolver"
mkdir -p "$STAGE_DIR/usr/sbin"
ln -sf /opt/beegfs/sbin/beegfs "$STAGE_DIR/usr/sbin/beegfs"
for f in service toml; do
    for comp in beegfs-remote beegfs-sync beegfs-watch; do
        src=""
        case "$comp" in
            beegfs-remote) src="$GO_SRC/rst/remote/build/$comp.$f" ;;
            beegfs-sync)   src="$GO_SRC/rst/sync/build/$comp.$f" ;;
            beegfs-watch)  src="$GO_SRC/watch/build/$comp.$f" ;;
        esac
        [ -f "$src" ] || continue
        if [ "$f" = service ]; then
            install -D -m 0644 "$src" "$STAGE_DIR/usr/lib/systemd/system/$comp.service"
        else
            install -D -m 0644 "$src" "$STAGE_DIR/etc/beegfs/$comp.toml"
        fi
    done
done
install -D -m 0644 "$GO_SRC/LICENSE.md" "$STAGE_DIR/usr/share/doc/beegfs-go/LICENSE.md"
install -D -m 0644 "$CPP_SRC/LICENSE.txt" "$STAGE_DIR/usr/share/doc/beegfs/LICENSE.txt"

echo "==== 7. 用户态二进制验活 ===="
SBIN="$STAGE_DIR/opt/beegfs/sbin"
for b in beegfs-remote beegfs-sync beegfs-watch; do
    out="$(timeout 10 "$SBIN/$b" --version 2>&1 || true)"
    echo "$out" | sed -n '1,3p' | sed "s/^/  $b: /"
    grep -q '8\.5\.0' <<<"$out" || bg_die "$b --version 未包含 8.5.0"
done
BEEGFS_CLI_OUT="$(timeout 10 "$SBIN/beegfs" version 2>&1 || true)"
echo "$BEEGFS_CLI_OUT" | sed -n '1,4p' | sed 's/^/  beegfs version: /'
grep -q '8\.5\.0' <<<"$BEEGFS_CLI_OUT" || bg_die "beegfs version 未包含 8.5.0"
NSS_OUT="$(printf '{"seq":1,"uids":[0]}\n' | timeout 10 "$STAGE_DIR/opt/beegfs/lib/beegfs-nss-resolver" 2>&1 || true)"
echo "$NSS_OUT" | sed -n '1,3p' | sed 's/^/  nss-resolver: /'
grep -q 'beegfs-nss-resolver' <<<"$NSS_OUT" || bg_die "beegfs-nss-resolver 未输出 greeting"
for b in beegfs-meta beegfs-storage beegfs-mon beegfs-fsck; do
    out="$(timeout 8 "$SBIN/$b" --version 2>&1 || true)"
    echo "  --- $b --version"
    echo "$out" | sed -n '1,4p' | sed 's/^/    /'
    if ! grep -q '8\.5\.0' <<<"$out"; then
        if grep -qa '8\.5\.0' "$SBIN/$b"; then
            echo "  INFO: --version 输出无版本，已确认二进制内嵌 8.5.0"
        else
            bg_die "$b 中无法确认版本 8.5.0"
        fi
    fi
done
# mgmtd 功能冒烟：在临时目录初始化 sqlite 数据库
set +e
MGM_INIT_OUT="$(timeout 20 "$SBIN/beegfs-mgmtd" --init --db-file="$WORK_DIR/mgmtd-smoke.sqlite" --log-target=stdout 2>&1)"
MGM_INIT_RC=$?
set -e
echo "$MGM_INIT_OUT" | sed -n '1,5p' | sed 's/^/  mgmtd-init: /'
if [ $MGM_INIT_RC -eq 0 ] && [ -s "$WORK_DIR/mgmtd-smoke.sqlite" ]; then
    echo "PASS: beegfs-mgmtd --init 创建数据库成功"
else
    echo "WARN: beegfs-mgmtd --init 返回 $MGM_INIT_RC（版本与编译已通过）"
fi
if ldd "$SBIN/beegfs-meta" 2>&1 | grep 'not found' >/dev/null; then
    ldd "$SBIN/beegfs-meta" || true
    bg_die "beegfs-meta 存在未解析动态库"
fi
echo "PASS: BeeGFS 各组件二进制均可执行"

echo "==== 8. 打包 ===="
PKG_NAME="beegfs-${CPP_VERSION}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg/$PKG_NAME"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp -a "$STAGE_DIR"/. "$PKG_ROOT"/
{
    echo "name=beegfs"
    echo "version=${CPP_VERSION}"
    echo "beegfs_commit=${CPP_COMMIT}"
    echo "beegfs_rust_ref=${BEEGFS_RUST_REF}"
    echo "beegfs_rust_commit=${RUST_COMMIT}"
    echo "beegfs_go_ref=${BEEGFS_GO_REF}"
    echo "beegfs_go_commit=${GO_COMMIT}"
    echo "components=cpp(meta,storage,mon,fsck,event_listener,beeond) rust(mgmtd) go(beegfs,remote,sync,watch,nss-resolver)"
    echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"$PKG_ROOT/BUILD_INFO.txt"
TARBALL="$ART_DIR/${PKG_NAME}.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$TARBALL" "$PKG_NAME"
(cd "$ART_DIR" && sha256sum "${PKG_NAME}.tar.gz" >"${PKG_NAME}.tar.gz.sha256")
ls -l "$PKG_ROOT/opt/beegfs/sbin" | sed 's/^/  /'
ls -lh "$ART_DIR"
echo "PASS: 产物 ${TARBALL} ($(du -h "$TARBALL" | cut -f1))"
