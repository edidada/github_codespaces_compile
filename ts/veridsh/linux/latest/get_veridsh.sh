#!/usr/bin/env bash
# veriDSH（vharness/veriDSH，SJTU IPADS 形式化验证 AI Agent Harness，
# 基于 DeepSeek Harness，核心为经形式化验证的 Wasm 微内核）。
# Linux x86_64 源码编译。
#
# 上游构建方式：Node.js 24.22.3 + pnpm 11.28.5，pnpm install --frozen-lockfile，
# pnpm run build --serial，native/system 构建静态 musl Landlock 启动器
# （landlock-run）与 glibc/musl 两套 Node-API flock 扩展，然后
# vh:prepare / vh:smoke / vh:pack-release 产出 dist/veriDSH-linux-x64.tar.gz。
# 本脚本额外做完整原生负载构建与解包后 --vh-verify / --vh-status 冒烟验证。
set -euo pipefail

VERIDSH_GIT_URL="${VERIDSH_GIT_URL:-https://github.com/vharness/veriDSH.git}"
VERIDSH_REF="${VERIDSH_REF:-veriDSH}"
VERIDSH_NODE_VERSION="${VERIDSH_NODE_VERSION:-24.22.3}"
VERIDSH_PNPM_VERSION="${VERIDSH_PNPM_VERSION:-11.28.5}"

NAME='veridsh'
WORK_DIR="$PWD/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/veridsh"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run_logged() {
    local label="$1"
    shift
    local logfile="$LOG_DIR/${label}.log"
    log "运行 ${label}: $*"
    set +e
    "$@" >"$logfile" 2>&1
    local rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${label} 最后 250 行日志 ----" >&2
        tail -n 250 "$logfile" >&2 || true
        die "${label} 失败（exit=${rc}）"
    fi
    tail -n 25 "$logfile" | sed 's/^/  /' || true
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h /
command -v sudo >/dev/null || die "缺少 sudo"
command -v git >/dev/null || die "缺少 git"
command -v curl >/dev/null || die "缺少 curl"

# 完整 native/system 构建需要 C 编译器（glibc flock 扩展）与 musl-gcc
# （静态 Landlock 启动器 + musl flock 扩展）；xz 用于解压官方 Node.js 包。
if ! command -v musl-gcc >/dev/null || ! command -v cc >/dev/null || ! command -v xz >/dev/null; then
    log "安装编译依赖：build-essential musl-tools xz-utils"
    sudo apt-get update -q
    sudo apt-get install -yq --no-install-recommends build-essential musl-tools xz-utils ca-certificates
fi
musl-gcc --version | sed -n '1p'
cc --version | sed -n '1p'

echo "==== 1. 安装 Node.js ${VERIDSH_NODE_VERSION} 与 pnpm ${VERIDSH_PNPM_VERSION} ===="
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$WORK_DIR/node" "$WORK_DIR/npm"
NODE_TARBALL="node-v${VERIDSH_NODE_VERSION}-linux-x64.tar.xz"
curl -fsSL --retry 5 --retry-delay 3 --connect-timeout 20 \
    "https://nodejs.org/dist/v${VERIDSH_NODE_VERSION}/${NODE_TARBALL}" \
    -o "$WORK_DIR/$NODE_TARBALL"
tar -xJf "$WORK_DIR/$NODE_TARBALL" -C "$WORK_DIR/node" --strip-components=1
rm -f "$WORK_DIR/$NODE_TARBALL"
export PATH="$WORK_DIR/node/bin:$PATH"
ACTUAL_NODE="$(node -p 'process.versions.node')"
[ "$ACTUAL_NODE" = "$VERIDSH_NODE_VERSION" ] \
    || die "Node.js 版本不匹配：期望 ${VERIDSH_NODE_VERSION}，实际 ${ACTUAL_NODE}"
node -v
npm -v
npm install --global --prefix "$WORK_DIR/npm" --no-audit --no-fund "pnpm@${VERIDSH_PNPM_VERSION}"
export PATH="$WORK_DIR/npm/bin:$PATH"
hash -r
ACTUAL_PNPM="$(pnpm --version)"
[ "$ACTUAL_PNPM" = "$VERIDSH_PNPM_VERSION" ] \
    || die "pnpm 版本不匹配：期望 ${VERIDSH_PNPM_VERSION}，实际 ${ACTUAL_PNPM}"
pnpm --version

echo "==== 2. 取源码 ===="
git -c core.autocrlf=false clone --quiet --depth=1 --single-branch \
    --branch "$VERIDSH_REF" "$VERIDSH_GIT_URL" "$SRC_DIR" \
    || die "git clone 失败：${VERIDSH_GIT_URL} @ ${VERIDSH_REF}"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
COMMIT_SHORT="$(git rev-parse --short HEAD)"
VERSION="$(node -e "console.log(JSON.parse(require('fs').readFileSync('package.json','utf8')).version)")"
log "ref=${VERIDSH_REF} commit=${COMMIT} version=${VERSION}"
[ -f package.json ] || die "源码目录缺少 package.json"
[ -f pnpm-lock.yaml ] || die "源码目录缺少 pnpm-lock.yaml"
[ -f scripts/sedsh/pack.mjs ] || die "源码目录缺少 scripts/sedsh/pack.mjs"
[ -f native/system/scripts/build.ts ] || die "源码目录缺少 native/system/scripts/build.ts"
[ -f vendor/vharness-dist/runtime.json ] || die "源码目录缺少 vendor/vharness-dist/runtime.json"

echo "==== 3. 安装依赖 ===="
export CI=true
export DSH_TELEMETRY_DISABLED=1
run_logged pnpm-install pnpm install --frozen-lockfile

echo "==== 4. 构建 veriDSH ===="
BUILD_START="$(date -u +%s)"
run_logged veridsh-build pnpm run build --serial
BUILD_END="$(date -u +%s)"
BUILD_SECONDS=$((BUILD_END - BUILD_START))
log "主构建耗时 ${BUILD_SECONDS}s"

echo "==== 5. 构建完整原生负载（Linux x64） ===="
# 上游 build 阶段只构建宿主 glibc flock 扩展；发布归档还需静态 musl
# landlock-run 与 musl flock 扩展，因此在打包前构建完整 native/system 负载。
run_logged native-build pnpm --dir native/system run build:native
node native/system/scripts/verify-launcher-binary.mjs native/system/packages/linux-x64
NATIVE_DIR="$SRC_DIR/native/system/packages/linux-x64/bin"
for f in "$NATIVE_DIR/landlock-run" "$NATIVE_DIR/glibc/system.node" "$NATIVE_DIR/musl/system.node"; do
    [ -s "$f" ] || die "缺少原生产物：$f"
done
[ -x "$NATIVE_DIR/landlock-run" ] || die "landlock-run 缺少可执行权限"
file "$NATIVE_DIR/landlock-run" "$NATIVE_DIR/glibc/system.node" "$NATIVE_DIR/musl/system.node"

echo "==== 6. 内核准备 / 冒烟 / 打包 ===="
run_logged vh-prepare pnpm vh:prepare
run_logged vh-smoke pnpm vh:smoke
run_logged vh-pack-release pnpm vh:pack-release

TARBALL="$SRC_DIR/dist/veriDSH-linux-x64.tar.gz"
SHAFILE="${TARBALL}.sha256"
[ -s "$TARBALL" ] || die "缺少发布归档：$TARBALL"
[ -s "$SHAFILE" ] || die "缺少发布归档校验文件：$SHAFILE"
(
    cd "$SRC_DIR/dist"
    sha256sum --check "$(basename "$SHAFILE")"
)
ls -lh "$TARBALL" "$SHAFILE"

echo "==== 7. 解包独立冒烟验证 ===="
SMOKE_DIR="$WORK_DIR/smoke"
rm -rf "$SMOKE_DIR"
mkdir -p "$SMOKE_DIR"
tar -xzf "$TARBALL" -C "$SMOKE_DIR"
APP_DIR="$SMOKE_DIR/veriDSH"
[ -d "$APP_DIR" ] || die "归档内缺少 veriDSH/ 目录"
for launcher in bin/vdsh bin/veridsh bin/sedsh; do
    [ -x "$APP_DIR/$launcher" ] || die "归档内缺少可执行启动器：${launcher}"
done

"$APP_DIR/bin/vdsh" --help >"$SMOKE_DIR/help.txt" 2>&1 \
    || die "vdsh --help 失败"
grep -q '^Usage: vdsh ' "$SMOKE_DIR/help.txt" || die "vdsh --help 输出异常"
grep -q -- '--vh-verify' "$SMOKE_DIR/help.txt" || die "vdsh --help 未列出 --vh-verify"

VERIFY_OUT="$("$APP_DIR/bin/vdsh" --vh-verify 2>&1)" || die "vdsh --vh-verify 失败"
printf '%s\n' "$VERIFY_OUT" >"$SMOKE_DIR/vh-verify.txt"
printf '%s\n' "$VERIFY_OUT" | sed 's/^/  /'
grep -q '^veriDSH verified SHA-256 ' "$SMOKE_DIR/vh-verify.txt" \
    || die "--vh-verify 未输出内核摘要"
grep -q 'veriDSH native session lock OK' "$SMOKE_DIR/vh-verify.txt" \
    || die "--vh-verify 未通过原生 session lock 检查"

STATUS_OUT="$("$APP_DIR/bin/vdsh" --vh-status 2>&1)" || die "vdsh --vh-status 失败"
printf '%s\n' "$STATUS_OUT" >"$SMOKE_DIR/vh-status.txt"
printf '%s\n' "$STATUS_OUT" | sed 's/^/  /'
grep -q '^veriDSH verified SHA-256 ' "$SMOKE_DIR/vh-status.txt" \
    || die "--vh-status 未输出内核摘要"

LANDLOCK_BIN="$(find "$APP_DIR" -type f -name landlock-run -print -quit)"
GLIBC_ADDON="$(find "$APP_DIR" -type f -path '*/bin/glibc/system.node' -print -quit)"
MUSL_ADDON="$(find "$APP_DIR" -type f -path '*/bin/musl/system.node' -print -quit)"
[ -n "$LANDLOCK_BIN" ] || die "归档内缺少 landlock-run"
[ -n "$GLIBC_ADDON" ] || die "归档内缺少 glibc flock 扩展"
[ -n "$MUSL_ADDON" ] || die "归档内缺少 musl flock 扩展"
[ -x "$LANDLOCK_BIN" ] || die "归档内 landlock-run 不可执行"
PROBE_OUT="$("$LANDLOCK_BIN" --probe 2>&1)" || die "landlock-run --probe 失败"
printf '%s\n' "$PROBE_OUT" >"$SMOKE_DIR/landlock-probe.txt"
printf '%s\n' "$PROBE_OUT" | sed 's/^/  /'
grep -q '^landlock: ' "$SMOKE_DIR/landlock-probe.txt" || die "landlock-run --probe 输出异常"
file "$LANDLOCK_BIN" "$GLIBC_ADDON" "$MUSL_ADDON" >"$SMOKE_DIR/native-files.txt"
cat "$SMOKE_DIR/native-files.txt" | sed 's/^/  /'

echo "==== 8. 整理 artifact ===="
cp "$TARBALL" "$ART_DIR/"
cp "$SHAFILE" "$ART_DIR/"
printf '%s\n' "$VERSION" >"$ART_DIR/version.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/commit.txt"
{
    echo "project=vharness/veriDSH (Formally Verified DeepSeek Harness)"
    echo "repo=${VERIDSH_GIT_URL}"
    echo "ref=${VERIDSH_REF}"
    echo "commit=${COMMIT}"
    echo "version=${VERSION}"
    echo "node=$(node -v)"
    echo "pnpm=$(pnpm --version)"
    echo "native=landlock-run (static musl) + flock glibc/musl N-API addons"
    echo "build_seconds=${BUILD_SECONDS}"
    echo "smoke=vdsh --help + --vh-verify + --vh-status + landlock-run --probe + native payload check"
    echo "built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} >"$ART_DIR/BUILD_INFO.txt"
cp "$SMOKE_DIR/vh-verify.txt" "$ART_DIR/vh-verify.txt"
cp "$SMOKE_DIR/vh-status.txt" "$ART_DIR/vh-status.txt"
cp "$SMOKE_DIR/landlock-probe.txt" "$ART_DIR/landlock-probe.txt"
(
    cd "$ART_DIR"
    sha256sum -- veriDSH-linux-x64.tar.gz veriDSH-linux-x64.tar.gz.sha256 \
        version.txt commit.txt BUILD_INFO.txt vh-verify.txt vh-status.txt \
        landlock-probe.txt >SHA256SUMS.txt
)
cat "$ART_DIR/SHA256SUMS.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
du -sh "$ART_DIR" | sed 's/^/  /'
log "PASS: veriDSH ${VERSION} 构建完成（commit=${COMMIT_SHORT}）"
