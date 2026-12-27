#!/bin/bash
# FTLC（rysana-os/ftlc，快速 C23/C++23 自举编译器，自带运行时与标准库）
# Linux x86_64 源码编译。
#
# 上游构建（docs/build.md + .github/workflows/release.yml）：
#   - 自动解析最新稳定 release tag（X.Y.Z，当前 0.4.26）浅克隆；
#   - 无现成 ftlc 种子时用 g++-14 编译 mkembed/mkimage 生成源码内嵌数据，
#     再以 g++-14 编出 stage0（-O0）并用它编出 stage1（-O3）；
#     g++-14 不可用时回退为下载同版本官方静态 ftlc 作为 bootstrap seed；
#   - 用 stage1 对 src/tools/train 下全部 C/C++ 训练程序在 -O0/-O3 下录制
#     runtime memo，mkembed --rtmemo 生成 rtmemo.inc，再编出携带 memo 的
#     stage2（即 ftlc-x64-linux）和 stage3；
#   - 自举不动点校验：cmp stage2 stage3，且 stage2 的 SHA-256 必须与仓库
#     checksums.txt 中 ftlc-x64-linux 完全一致；
#   - 冒烟：静态可执行检查、--version 版本校验、编译并运行 C23 与 C++23
#     示例程序；最后打包二进制、许可证、文档、SHA256 与构建信息。
set -euo pipefail

FTLC_GIT_URL="${FTLC_GIT_URL:-https://github.com/rysana-os/ftlc.git}"
FTLC_REF="${FTLC_REF:-}"
FLAGS=(-std=c++23 -O3 -Wall -Wextra -Wno-unused-parameter)

NAME='ftlc'
WORK_DIR="$PWD/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/ftlc"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run_step() {
    local name="$1"
    shift
    local logf="$LOG_DIR/${name}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${name} ..."
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${name} 输出末尾（exit=${rc}）----" >&2
        tail -n 160 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "完成 ${name}（$((end - start))s）"
    tail -n 6 "$logf" | sed 's/^/  /' || true
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G  swap=$(free -g | awk '/^Swap:/{print $2}')G"
df -h / | sed -n '1,2p'
free -h | sed -n '1,2p'

echo "==== 1. 解析最新稳定 tag 并取源码 ===="
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

if [ -z "$FTLC_REF" ]; then
    FTLC_REF="$(git ls-remote --tags --refs "$FTLC_GIT_URL" 2>/dev/null \
        | sed -n 's#.*refs/tags/\([0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\)$#\1#p' \
        | sort -V | tail -n 1)"
    [ -n "$FTLC_REF" ] || die "无法解析最新稳定 tag，可用 FTLC_REF 显式指定"
fi
log "FTLC_REF = $FTLC_REF"
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$FTLC_REF" \
    "$FTLC_GIT_URL" "$SRC_DIR" || die "git clone 失败：$FTLC_GIT_URL @ $FTLC_REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
for required in src/unity.cpp src/version.h src/tools/mkembed.cpp src/tools/mkimage.cpp \
                checksums.txt LICENSE docs/apache-2.0.txt; do
    [ -f "$required" ] || die "源码缺少 $required"
done
VER="$(sed -n 's/.*ftlc_public_version = "\([^"]*\)".*/\1/p' src/version.h)"
[ -n "$VER" ] || die "无法从 src/version.h 读取 ftlc_public_version"
if printf '%s\n' "$FTLC_REF" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$' && [ "$VER" != "$FTLC_REF" ]; then
    die "src/version.h 版本 ($VER) 与 tag ($FTLC_REF) 不一致"
fi
log "commit=$COMMIT  version=$VER"

echo "==== 2. 准备 bootstrap 编译器（优先 g++-14）===="
CXX_BIN=''
if command -v g++-14 >/dev/null 2>&1; then
    CXX_BIN='g++-14'
elif command -v g++ >/dev/null 2>&1 \
    && [ "$(g++ -dumpversion 2>/dev/null | sed 's/\..*//' | tr -cd '0-9')" -ge 14 ] 2>/dev/null; then
    CXX_BIN='g++'
fi
if [ -z "$CXX_BIN" ]; then
    log "未找到 g++-14，尝试 apt-get 安装..."
    set +e
    sudo env DEBIAN_FRONTEND=noninteractive apt-get update -qq >"$LOG_DIR/apt-gxx14.log" 2>&1
    rc_apt=$?
    if [ "$rc_apt" -eq 0 ]; then
        sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends g++-14 \
            >>"$LOG_DIR/apt-gxx14.log" 2>&1
        rc_apt=$?
    fi
    set -e
    if [ "$rc_apt" -eq 0 ] && command -v g++-14 >/dev/null 2>&1; then
        CXX_BIN='g++-14'
    else
        tail -n 60 "$LOG_DIR/apt-gxx14.log" | sed 's/^/  /' || true
    fi
fi

BOOTSTRAP=''
if [ -n "$CXX_BIN" ]; then
    BOOTSTRAP='gcc'
    echo "bootstrap=g++-14 ($("$CXX_BIN" --version | sed -n '1p'))"
else
    BOOTSTRAP='seed'
    log "g++-14 不可用，下载同版本官方 ftlc-x64-linux 作为 bootstrap seed..."
    mkdir -p build
    SEED_URL="https://github.com/rysana-os/ftlc/releases/download/${FTLC_REF}/ftlc-x64-linux"
    curl -fsSL "$SEED_URL" -o build/seed-ftlc \
        || die "下载 bootstrap seed 失败：$SEED_URL"
    chmod +x build/seed-ftlc
    EXPECTED_SEED="$(awk '$2 == "ftlc-x64-linux" {print $1}' checksums.txt)"
    ACTUAL_SEED="$(sha256sum build/seed-ftlc | awk '{print $1}')"
    [ -n "$EXPECTED_SEED" ] || die "checksums.txt 中缺少 ftlc-x64-linux 校验值"
    [ "$ACTUAL_SEED" = "$EXPECTED_SEED" ] \
        || die "bootstrap seed 校验失败：$ACTUAL_SEED != $EXPECTED_SEED"
    mkdir -p seed
    cp build/seed-ftlc seed/ftlc
    chmod +x seed/ftlc
    echo "bootstrap=official ftlc-$VER seed ($SEED_URL)"
fi
command -v file >/dev/null 2>&1 || sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends file >/dev/null 2>&1 || true

echo "==== 3. 构建生成工具与 stage1 ===="
TOP="$SRC_DIR"
mkdir -p build/gen
if [ "$BOOTSTRAP" = 'seed' ]; then
    run_step mkembed-seed seed/ftlc -std=c++23 -O3 src/tools/mkembed.cpp -o build/mkembed
    run_step mkembed build/mkembed src build/gen
    run_step mkimage-seed seed/ftlc -std=c++23 -O3 -Isrc -Ibuild/gen src/tools/mkimage.cpp -o build/mkimage
    run_step mkimage build/mkimage build/gen/libimage.bin build/gen/libimage_embed.cpp
    run_step stage1-seed seed/ftlc "${FLAGS[@]}" -Isrc -Ibuild/gen src/unity.cpp -static -o build/stage1
else
    # 与上游 release.yml 的 g++-14 fallback 分支保持一致
    run_step mkembed-gcc "$CXX_BIN" -std=c++23 -O2 src/tools/mkembed.cpp -o build/mkembed
    run_step mkembed build/mkembed src build/gen
    run_step mkimage-gcc "$CXX_BIN" -std=c++23 -O1 -Isrc -Ibuild/gen src/tools/mkimage.cpp -o build/mkimage
    run_step mkimage build/mkimage build/gen/libimage.bin build/gen/libimage_embed.cpp
    run_step stage0-gcc "$CXX_BIN" -std=c++23 -O0 -w -Isrc -Ibuild/gen src/unity.cpp -static -o build/stage0
    run_step stage1 build/stage0 "${FLAGS[@]}" -Isrc -Ibuild/gen src/unity.cpp -static -o build/stage1
fi
[ -x build/stage1 ] || die "未生成 build/stage1"

echo "==== 4. 录制 runtime memo ===="
rm -rf build/rtmemo
mkdir -p build/rtmemo
: >"$LOG_DIR/rtmemo.log"
train_files=(src/tools/train/*.c src/tools/train/*.cpp)
total=$(( ${#train_files[@]} * 2 ))
n=0
memo_start="$(date -u +%s)"
for f in "${train_files[@]}"; do
    for o in -O0 -O3; do
        n=$((n + 1))
        mkdir -p "build/rtmemo/$n"
        if ! ( cd build/rtmemo && FTLC_RTMEMO_RECORD="$PWD/$n" FTLC_NOCACHE=1 \
                ../stage1 "$o" "../../$f" -o /dev/null ) >>"$LOG_DIR/rtmemo.log" 2>&1; then
            tail -n 120 "$LOG_DIR/rtmemo.log"
            die "runtime memo 录制失败（$n/$total：$f $o）"
        fi
        if [ "$n" -eq 1 ] || [ $((n % 20)) -eq 0 ] || [ "$n" -eq "$total" ]; then
            log "  rtmemo ${n}/${total}（${f} ${o}）"
        fi
    done
done
memo_seconds=$(( $(date -u +%s) - memo_start ))
log "runtime memo 录制完成：${total} 次编译，耗时 ${memo_seconds}s"
run_step mkembed-rtmemo build/mkembed --rtmemo build/rtmemo build/gen
[ -s build/gen/rtmemo.inc ] || die "mkembed --rtmemo 未生成 build/gen/rtmemo.inc"
MEMO_HASH="$(sha256sum build/gen/rtmemo.inc | cut -c1-64)"
MEMO=(-DFTLC_RTMEMO_IMAGE="$MEMO_HASH")
log "RTMEMO_IMAGE sha256=$MEMO_HASH"

echo "==== 5. stage2/stage3 自举与可复现校验 ===="
build_start="$(date -u +%s)"
run_step stage2 build/stage1 "${FLAGS[@]}" "${MEMO[@]}" -Isrc -Ibuild/gen src/unity.cpp -static -o build/stage2
run_step stage3 build/stage2 "${FLAGS[@]}" "${MEMO[@]}" -Isrc -Ibuild/gen src/unity.cpp -static -o build/stage3
[ -x build/stage2 ] || die "未生成 build/stage2"
[ -x build/stage3 ] || die "未生成 build/stage3"
cmp build/stage2 build/stage3 || die "自举不动点失败：stage2 与 stage3 字节不一致"
build_seconds=$(( $(date -u +%s) - build_start ))
log "stage2 与 stage3 字节一致（构建耗时 ${build_seconds}s）"

EXPECTED_SHA="$(awk '$2 == "ftlc-x64-linux" {print $1}' checksums.txt)"
ACTUAL_SHA="$(sha256sum build/stage2 | awk '{print $1}')"
[ -n "$EXPECTED_SHA" ] || die "checksums.txt 中缺少 ftlc-x64-linux 校验值"
log "stage2 sha256=$ACTUAL_SHA"
log "官方 checksums.txt ftlc-x64-linux=$EXPECTED_SHA"
[ "$ACTUAL_SHA" = "$EXPECTED_SHA" ] \
    || die "stage2 校验值与上游发布 checksums.txt 不一致（可复现性校验失败）"
echo "PASS: stage2/stage3 一致且 SHA-256 与上游发布一致"

echo "==== 6. 冒烟测试（静态性、版本、C23/C++23 编译运行）===="
if command -v file >/dev/null 2>&1; then
    file build/stage2 >"$LOG_DIR/file.log" 2>&1
    cat "$LOG_DIR/file.log" | sed 's/^/  /'
    grep -Eq 'statically linked|static-pie linked' "$LOG_DIR/file.log" \
        || die "build/stage2 不是静态可执行文件"
else
    die "缺少 file 命令，无法检查静态可执行属性"
fi
echo "PASS: ftlc 为静态可执行文件"

build/stage2 --version >"$LOG_DIR/version-output.log" 2>&1 || {
    cat "$LOG_DIR/version-output.log"
    die "ftlc --version 执行失败"
}
cat "$LOG_DIR/version-output.log" | sed 's/^/  /'
PRINTED_VER="$(sed -n '1s/^ftlc \([^ ]*\) (.*)$/\1/p' "$LOG_DIR/version-output.log")"
[ "$PRINTED_VER" = "$VER" ] \
    || die "ftlc --version 版本为 '$PRINTED_VER'，预期 '$VER'"
echo "PASS: ftlc --version 匹配 $VER"

cat >"$WORK_DIR/smoke.c" <<'EOF'
#include <stdio.h>

int main(void) {
    puts("ftlc-c23-smoke");
    return 0;
}
EOF
run_step smoke-c-build build/stage2 -O3 "$WORK_DIR/smoke.c" -o "$WORK_DIR/smoke_c"
[ -x "$WORK_DIR/smoke_c" ] || die "C23 冒烟程序未生成"
if command -v file >/dev/null 2>&1; then
    file "$WORK_DIR/smoke_c" | tee "$LOG_DIR/smoke-c-file.log" | sed 's/^/  /'
    grep -Eq 'statically linked|static-pie linked' "$LOG_DIR/smoke-c-file.log" \
        || die "C23 冒烟程序不是静态可执行文件"
fi
C_OUT="$("$WORK_DIR/smoke_c")" || die "C23 冒烟程序运行失败"
[ "$C_OUT" = "ftlc-c23-smoke" ] || die "C23 冒烟输出异常：$C_OUT"
printf 'output=%s\n' "$C_OUT" >"$LOG_DIR/smoke-c.log"
echo "PASS: C23 示例编译运行正常（$C_OUT）"

cat >"$WORK_DIR/smoke.cpp" <<'EOF'
#include <iostream>
#include <numeric>
#include <vector>

int main() {
    std::vector<int> values{1, 2, 3, 4, 5};
    int sum = std::accumulate(values.begin(), values.end(), 0);
    std::cout << "ftlc-cpp23-smoke=" << sum << '\n';
    return 0;
}
EOF
run_step smoke-cpp-build build/stage2 -std=c++23 -O3 "$WORK_DIR/smoke.cpp" -o "$WORK_DIR/smoke_cpp"
[ -x "$WORK_DIR/smoke_cpp" ] || die "C++23 冒烟程序未生成"
if command -v file >/dev/null 2>&1; then
    file "$WORK_DIR/smoke_cpp" | tee "$LOG_DIR/smoke-cpp-file.log" | sed 's/^/  /'
    grep -Eq 'statically linked|static-pie linked' "$LOG_DIR/smoke-cpp-file.log" \
        || die "C++23 冒烟程序不是静态可执行文件"
fi
CPP_OUT="$("$WORK_DIR/smoke_cpp")" || die "C++23 冒烟程序运行失败"
[ "$CPP_OUT" = "ftlc-cpp23-smoke=15" ] || die "C++23 冒烟输出异常：$CPP_OUT"
printf 'output=%s\n' "$CPP_OUT" >"$LOG_DIR/smoke-cpp.log"
echo "PASS: C++23 示例编译运行正常（$CPP_OUT）"

echo "==== 7. 打包产物与元数据 ===="
PKG_PARENT="$WORK_DIR/package"
PKG_NAME="ftlc-${VER}-linux-x86_64"
PKG_ROOT="$PKG_PARENT/$PKG_NAME"
rm -rf "$PKG_PARENT"
mkdir -p "$PKG_ROOT/bin" "$PKG_ROOT/share/doc/ftlc" "$PKG_ROOT/share/licenses/ftlc"
install -m 0755 build/stage2 "$PKG_ROOT/bin/ftlc"
printf '%s\n' "$VER" >"$PKG_ROOT/VERSION"
cp LICENSE "$PKG_ROOT/LICENSE"
cp readme.md "$PKG_ROOT/README.md"
cp docs/apache-2.0.txt "$PKG_ROOT/share/licenses/ftlc/apache-2.0.txt"
cp docs/build.md docs/install.md docs/command-line.md "$PKG_ROOT/share/doc/ftlc/"
cp checksums.txt "$PKG_ROOT/share/doc/ftlc/upstream-checksums.txt"

tar -czf "$ART_DIR/${PKG_NAME}.tar.gz" -C "$PKG_PARENT" "$PKG_NAME"
cp build/stage2 "$ART_DIR/ftlc-x64-linux"
chmod 0755 "$ART_DIR/ftlc-x64-linux"
cp "$LOG_DIR/version-output.log" "$ART_DIR/version-output.txt"
cp "$LOG_DIR/file.log" "$ART_DIR/file.txt"
cp "$LOG_DIR/smoke-c.log" "$ART_DIR/smoke-c.log"
cp "$LOG_DIR/smoke-cpp.log" "$ART_DIR/smoke-cpp.log"
printf '%s\n' "$VER" >"$ART_DIR/version.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/commit.txt"
printf 'ref=%s\ncommit=%s\nversion=%s\n' "$FTLC_REF" "$COMMIT" "$VER" >"$ART_DIR/revision.txt"
cat >"$ART_DIR/BUILD_INFO.txt" <<EOF
project=rysana-os/ftlc (FTLC)
repo=${FTLC_GIT_URL}
ref=${FTLC_REF}
commit=${COMMIT}
version=${VER}
bootstrap=${BOOTSTRAP} ($([ "$BOOTSTRAP" = gcc ] && "$CXX_BIN" --version | sed -n '1p' || echo "official ftlc-${VER} seed"))
flags=${FLAGS[*]}
rtmemo_image=${MEMO_HASH}
self_host_seconds=${build_seconds}
smoke=stage2==stage3 + sha256 匹配 checksums.txt + 静态 ELF + --version + C23/C++23 编译运行
upstream_ftlc_x64_linux_sha256=${ACTUAL_SHA}
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
(
    cd "$ART_DIR"
    sha256sum "${PKG_NAME}.tar.gz" ftlc-x64-linux > SHA256SUMS.txt
)
cat "$ART_DIR/SHA256SUMS.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
du -sh "$ART_DIR" | sed 's/^/  /'
echo "PASS: FTLC ${VER} 源码构建与打包完成（commit=${COMMIT}）"
