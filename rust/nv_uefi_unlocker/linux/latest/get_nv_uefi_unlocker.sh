#!/usr/bin/env bash
# nv-uefi-unlocker（physicsdolphin/nv-uefi-unlocker）Linux x86_64 源码构建。
# 上游是 Cargo workspace：
#   - host crates（assets/sim/romcore/txini/reswin）默认 release 构建
#   - loader 为 x86_64-unknown-uefi 目标 EFI 应用（stable Rust + uefi target）
#   - tools/falcgen 为独立 detached crate，构建 Linux 主机工具
# 构建流程：克隆 main -> host release / UEFI loader / falcgen 编译 ->
#   falcgen --help 与 ELF/PE 冒烟校验 -> 打包 Linux x64 二进制与 EFI 包。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='nv_uefi_unlocker'
REPO_URL='https://github.com/physicsdolphin/nv-uefi-unlocker.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/nv-uefi-unlocker"
STAGE_ROOT="$WORK_DIR/stage"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run() {
    local step="$1"; shift
    local logf="$LOG_DIR/${step}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${step}: $*"
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${step} 失败（exit=${rc}），日志末尾 ----" >&2
        tail -n 240 "$logf" >&2 || true
        die "步骤 ${step} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${step}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
rustc --version
cargo --version
python3 --version
git --version
for p in git cargo rustc python3 tar gzip sha256sum file; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done
rustup target list --installed | grep -qx 'x86_64-unknown-uefi' || die "缺少 Rust target x86_64-unknown-uefi"

echo "==== 1. 系统构建依赖 ===="
run apt-update sudo timeout --kill-after=30 300 apt-get update -qq
run apt-install sudo timeout --kill-after=60 600 apt-get install -y -q --no-install-recommends \
    build-essential pkg-config liblzma-dev zlib1g-dev file

echo "==== 2. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(sed -n '/^\[workspace\.package\]/,/^\[/s/^version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' Cargo.toml | head -n 1)"
[ -n "$VERSION" ] || die "无法从 Cargo.toml 解析 workspace.package.version"
log "version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 编译 host workspace（release） ===="
run build-host cargo build --release --locked
[ -x "$SRC_DIR/target/release/assets" ] || die "缺少 host release 二进制 target/release/assets"

echo "==== 4. 编译 UEFI loader ===="
run build-loader-readonly cargo build --release --locked -p loader --target x86_64-unknown-uefi
READONLY_EFI="$SRC_DIR/target/x86_64-unknown-uefi/release/loader.efi"
[ -s "$READONLY_EFI" ] || die "缺少默认（readonly）loader.efi"
mkdir -p "$WORK_DIR/efi"
cp "$READONLY_EFI" "$WORK_DIR/efi/BOOTX64.EFI.readonly"
run build-loader-diag cargo build --release --locked -p loader --target x86_64-unknown-uefi --features diag
DIAG_EFI="$SRC_DIR/target/x86_64-unknown-uefi/release/loader.efi"
[ -s "$DIAG_EFI" ] || die "缺少 diag loader.efi"
cp "$DIAG_EFI" "$WORK_DIR/efi/BOOTX64.EFI.diag"

echo "==== 5. 编译 detached falcgen 工具 ===="
run build-falcgen cargo build --release --locked --manifest-path tools/falcgen/Cargo.toml
FALCGEN_BIN="$SRC_DIR/tools/falcgen/target/release/falcgen"
[ -x "$FALCGEN_BIN" ] || die "缺少 falcgen 二进制"

echo "==== 6. 冒烟验证 ===="
FALCGEN_VERSION="$(sed -n '/^\[package\]/,/^\[/s/^version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' tools/falcgen/Cargo.toml | head -n 1)"
[ -n "$FALCGEN_VERSION" ] || die "无法解析 falcgen 版本"
run smoke-falcgen-help "$FALCGEN_BIN" --help
grep -qi 'falcgen' "$LOG_DIR/smoke-falcgen-help.log" || { cat "$LOG_DIR/smoke-falcgen-help.log" >&2; die "falcgen --help 输出异常"; }
grep -Fq "$FALCGEN_VERSION" "$LOG_DIR/smoke-falcgen-help.log" || die "falcgen --help 未显示内部版本 ${FALCGEN_VERSION}"
run file-assets file "$SRC_DIR/target/release/assets"
grep -q 'ELF 64-bit' "$LOG_DIR/file-assets.log" || die "assets 不是 Linux ELF 二进制"
run file-falcgen file "$FALCGEN_BIN"
grep -q 'ELF 64-bit' "$LOG_DIR/file-falcgen.log" || die "falcgen 不是 Linux ELF 二进制"
run file-efi-readonly file "$WORK_DIR/efi/BOOTX64.EFI.readonly"
grep -q 'PE32+' "$LOG_DIR/file-efi-readonly.log" || die "readonly loader 不是 PE32+ EFI"
grep -qi 'EFI' "$LOG_DIR/file-efi-readonly.log" || die "readonly loader 缺少 EFI 标识"
run file-efi-diag file "$WORK_DIR/efi/BOOTX64.EFI.diag"
grep -q 'PE32+' "$LOG_DIR/file-efi-diag.log" || die "diag loader 不是 PE32+ EFI"
grep -qi 'EFI' "$LOG_DIR/file-efi-diag.log" || die "diag loader 缺少 EFI 标识"
head -c 2 "$WORK_DIR/efi/BOOTX64.EFI.readonly" | grep -q 'MZ' || die "readonly loader 缺少 MZ 头"
head -c 2 "$WORK_DIR/efi/BOOTX64.EFI.diag" | grep -q 'MZ' || die "diag loader 缺少 MZ 头"

echo "==== 7. 打包产物 ===="
STAGE="$STAGE_ROOT/nv-uefi-unlocker-${VERSION}-linux-x64"
rm -rf "$STAGE_ROOT"
mkdir -p "$STAGE/bin" "$STAGE/efi"
cp "$SRC_DIR/target/release/assets" "$STAGE/bin/assets"
cp "$FALCGEN_BIN" "$STAGE/bin/falcgen"
cp "$WORK_DIR/efi/BOOTX64.EFI.readonly" "$STAGE/efi/BOOTX64.EFI.readonly"
cp "$WORK_DIR/efi/BOOTX64.EFI.diag" "$STAGE/efi/BOOTX64.EFI.diag"
cp "$SRC_DIR/LICENSE" "$STAGE/LICENSE" 2>/dev/null || true
cp "$SRC_DIR/README.en.md" "$STAGE/README.en.md" 2>/dev/null || true
cp "$SRC_DIR/tools/falcgen/README.en.md" "$STAGE/falcgen-README.en.md" 2>/dev/null || true
printf '%s\n' "$VERSION" > "$STAGE/VERSION.txt"
run package-tar tar -C "$STAGE_ROOT" -czf "$ART_DIR/nv-uefi-unlocker-${VERSION}-linux-x64.tar.gz" "nv-uefi-unlocker-${VERSION}-linux-x64"
run tarball-list tar -tzf "$ART_DIR/nv-uefi-unlocker-${VERSION}-linux-x64.tar.gz"
grep -q 'bin/assets$' "$LOG_DIR/tarball-list.log" || die "tar 包缺少 bin/assets"
grep -q 'bin/falcgen$' "$LOG_DIR/tarball-list.log" || die "tar 包缺少 bin/falcgen"
grep -q 'efi/BOOTX64.EFI.readonly$' "$LOG_DIR/tarball-list.log" || die "tar 包缺少 EFI readonly"
grep -q 'efi/BOOTX64.EFI.diag$' "$LOG_DIR/tarball-list.log" || die "tar 包缺少 EFI diag"

cp "$SRC_DIR/LICENSE" "$ART_DIR/LICENSE" 2>/dev/null || true
cp "$LOG_DIR/file-assets.log" "$LOG_DIR/file-falcgen.log" "$LOG_DIR/file-efi-readonly.log" "$LOG_DIR/file-efi-diag.log" "$LOG_DIR/tarball-list.log" "$ART_DIR/" 2>/dev/null || true

{
    echo "==== falcgen --help ===="
    cat "$LOG_DIR/smoke-falcgen-help.log"
    echo "==== falcgen version: ${FALCGEN_VERSION} ===="
    echo "==== file: assets ===="
    cat "$LOG_DIR/file-assets.log"
    echo "==== file: falcgen ===="
    cat "$LOG_DIR/file-falcgen.log"
    echo "==== file: BOOTX64.EFI.readonly ===="
    cat "$LOG_DIR/file-efi-readonly.log"
    echo "==== file: BOOTX64.EFI.diag ===="
    cat "$LOG_DIR/file-efi-diag.log"
    echo "==== tarball contents ===="
    cat "$LOG_DIR/tarball-list.log"
    echo "PASS: nv-uefi-unlocker host release + UEFI loader (readonly/diag) + falcgen smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=physicsdolphin/nv-uefi-unlocker
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
rustc=$(rustc --version)
cargo=$(cargo --version)
artifact=nv-uefi-unlocker-${VERSION}-linux-x64.tar.gz
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 8. 归档校验 ===="
[ -s "$ART_DIR/nv-uefi-unlocker-${VERSION}-linux-x64.tar.gz" ] || die "发行包为空"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: nv-uefi-unlocker 源码编译完成（version=${VERSION} commit=${SHORT_COMMIT}）"
