#!/bin/bash
# Claude's C Compiler（anthropics/claudes-c-compiler，Rust 从零实现的 C 编译器）
# Linux x86_64 源码编译。
#
# 上游构建方式：Cargo.toml 声明 5 个 bin（ccc / ccc-x86 / ccc-arm / ccc-riscv /
# ccc-i686），无第三方 crate 依赖，`cargo build --release` 一次产出全部二进制；
# 运行时按二进制名选择目标架构，内置汇编器与链接器（--version 显示 Backend:
# standalone），不依赖外部工具链。
# include/ 是随二进制分发的内建头文件（SIMD/NEON），编译器会从可执行文件向上
# 最多 5 层父目录查找 include/emmintrin.h，所以打包布局必须是 bin/ccc + include/。
# 产物做 --version / -dumpmachine / 原生编译运行 / 交叉编译 -c 冒烟验证后打 tar.gz。
set -euo pipefail

CCC_GIT_URL="${CLAUDES_C_COMPILER_GIT_URL:-https://github.com/anthropics/claudes-c-compiler.git}"
CCC_REF="${CLAUDES_C_COMPILER_REF:-main}"
CCC_JOBS="${CLAUDES_C_COMPILER_JOBS:-$(nproc)}"

NAME='claudes_c_compiler'
WORK_DIR="$PWD/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/claudes-c-compiler"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
rustc --version || die "缺少 rustc（workflow 需先 setup Rust stable）"
cargo --version || die "缺少 cargo"
gcc --version | sed -n '1p'
df -h / | sed -n '1,2p'

echo "==== 1. 取源码 ===="
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$CCC_REF" "$CCC_GIT_URL" "$SRC_DIR" \
    || die "git clone 失败：$CCC_GIT_URL @ $CCC_REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
COMMIT_SHORT="$(git rev-parse --short HEAD)"
VERSION="$(sed -n 's/^version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' Cargo.toml | sed -n '1p')"
[ -n "$VERSION" ] || VERSION='0.1.0'
log "ref=$CCC_REF commit=$COMMIT version=$VERSION"
[ -f Cargo.toml ] || die "源码目录缺少 Cargo.toml"
[ -f src/main.rs ] || die "源码目录缺少 src/main.rs"
[ -d include ] || die "源码目录缺少 include/（内建头文件）"

echo "==== 2. cargo build --release ===="
build_start="$(date -u +%s)"
set +e
CARGO_TERM_COLOR=never CARGO_INCREMENTAL=0 \
    cargo build --release --jobs "$CCC_JOBS" >"$LOG_DIR/build.log" 2>&1
build_rc=$?
set -e
build_end="$(date -u +%s)"
build_seconds=$((build_end - build_start))
echo "INFO: build exit=${build_rc} elapsed=${build_seconds}s"
tail -n 30 "$LOG_DIR/build.log" | sed 's/^/  /' || true
[ "$build_rc" -eq 0 ] || die "cargo build 失败（exit=${build_rc}）"
echo "PASS: 编译完成，耗时 ${build_seconds}s"

echo "==== 3. 整理 staging 布局 ===="
PKG_NAME="claudes-c-compiler-${VERSION}-linux-x64"
STAGE_PARENT="$WORK_DIR/stage"
STAGE="$STAGE_PARENT/$PKG_NAME"
rm -rf "$STAGE_PARENT"
mkdir -p "$STAGE/bin"
for b in ccc ccc-x86 ccc-arm ccc-riscv ccc-i686; do
    [ -x "target/release/$b" ] || die "构建目录缺少可执行文件 target/release/$b"
    cp -a "target/release/$b" "$STAGE/bin/$b"
done
cp -a include "$STAGE/include"
cp -a README.md LICENSE "$STAGE/" 2>/dev/null || true
cp -a BUILDING_LINUX.txt DESIGN_DOC.md "$STAGE/" 2>/dev/null || true
ls -lh "$STAGE/bin" | sed 's/^/  /'
du -sh "$STAGE" | sed 's/^/  /'

echo "==== 4. 冒烟验证 ===="
# 4.1 --version 必须是 standalone 后端（无 GCC fallback 特性）
ver_out="$("$STAGE/bin/ccc" --version 2>&1 || true)"
printf '%s\n' "$ver_out" | sed 's/^/  /'
printf '%s\n' "$ver_out" | grep -q "Claude's C Compiler" \
    || die "ccc --version 未输出 Claude's C Compiler"
printf '%s\n' "$ver_out" | grep -q 'Backend: standalone' \
    || die "ccc --version 未显示 Backend: standalone"
echo "PASS: ccc --version 正常（standalone）"

# 4.2 五个二进制名各自解析到正确的目标 triple
for pair in \
    'ccc:x86_64-linux-gnu' \
    'ccc-x86:x86_64-linux-gnu' \
    'ccc-arm:aarch64-linux-gnu' \
    'ccc-riscv:riscv64-linux-gnu' \
    'ccc-i686:i686-linux-gnu'; do
    bin="${pair%%:*}"
    want="${pair#*:}"
    got="$("$STAGE/bin/$bin" -dumpmachine 2>&1 || true)"
    echo "  $bin -dumpmachine => $got"
    [ "$got" = "$want" ] || die "$bin -dumpmachine 期望 $want，实际 $got"
done
echo "PASS: 五个二进制目标架构正确"

# 4.3 内建头文件路径应解析到包内 include/
got_inc="$("$STAGE/bin/ccc" -print-file-name=include 2>&1 || true)"
want_inc="$(readlink -f "$STAGE/include")"
got_inc_real="$(readlink -f "$got_inc" 2>/dev/null || printf '%s' "$got_inc")"
echo "  -print-file-name=include => $got_inc"
[ "$got_inc_real" = "$want_inc" ] \
    || die "内建 include 路径解析错误：期望 $want_inc，实际 $got_inc_real"
echo "PASS: 内建头文件路径正确"

# 4.4 原生编译 + 运行 hello.c（使用内置汇编器与链接器）
SMOKE="$WORK_DIR/smoke"
mkdir -p "$SMOKE"
cat >"$SMOKE/hello.c" <<'EOF'
#include <stdio.h>
int main(void) {
    printf("Hello from CCC!\n");
    return 0;
}
EOF
for b in ccc ccc-x86; do
    "$STAGE/bin/$b" -o "$SMOKE/hello-$b" "$SMOKE/hello.c" \
        || die "$b 编译 hello.c 失败"
    out="$("$SMOKE/hello-$b")"
    echo "  $b run => $out"
    [ "$out" = "Hello from CCC!" ] || die "$b 生成的 hello 输出不正确：$out"
done
echo "PASS: ccc / ccc-x86 编译并运行 hello.c 正常"

# 4.5 交叉目标 -c 编译（不带头文件的最小 C 文件，验证后端 + 内置汇编器）
printf 'int add(int a, int b) { return a + b; }\n' >"$SMOKE/tiny.c"
for b in ccc-arm ccc-riscv ccc-i686; do
    "$STAGE/bin/$b" -c -o "$SMOKE/tiny-$b.o" "$SMOKE/tiny.c" \
        || die "$b 交叉编译 -c 失败"
    [ -s "$SMOKE/tiny-$b.o" ] || die "$b 未产出目标文件"
    file "$SMOKE/tiny-$b.o" | sed 's/^/  /'
done
echo "PASS: ccc-arm / ccc-riscv / ccc-i686 交叉编译目标文件正常"

echo "==== 5. 归档 ===="
cat >"$STAGE/VERSION.txt" <<EOF
project=anthropics/claudes-c-compiler (Claude's C Compiler)
repo=${CCC_GIT_URL}
ref=${CCC_REF}
commit=${COMMIT}
version=${VERSION}
build_type=Release
rustc=$(rustc --version)
cargo=$(cargo --version)
jobs=${CCC_JOBS}
build_seconds=${build_seconds}
smoke=--version standalone + 5x -dumpmachine + bundled include + native hello compile/run + cross -c
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

tar -czf "$ART_DIR/${PKG_NAME}.tar.gz" -C "$STAGE_PARENT" "$PKG_NAME"
printf '%s\n' "$VERSION" >"$ART_DIR/version.txt"
printf 'version=%s\nref=%s\ncommit=%s\n' "$VERSION" "$CCC_REF" "$COMMIT" >"$ART_DIR/revision.txt"
cp "$STAGE/VERSION.txt" "$ART_DIR/build-info.txt"
(
    cd "$ART_DIR"
    sha256sum -- "${PKG_NAME}.tar.gz" version.txt revision.txt build-info.txt >sha256sums.txt
)
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
du -sh "$ART_DIR" | sed 's/^/  /'
echo "PASS: Claude's C Compiler ${VERSION} 构建完成（commit=${COMMIT_SHORT}）"
