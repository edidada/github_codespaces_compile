#!/usr/bin/env bash
# Impeccable（pbakaus/impeccable）Linux x86_64 Rust 源码构建。
# 上游是 Cargo workspace，`cargo build --release -p impeccable` 产出 CLI 引擎
# 单二进制 target/release/impeccable（无 Node 运行时依赖）。
# 构建后执行 engine-probe / --version / --help 冒烟，归档二进制包与校验和。
set -euo pipefail

NAME='impeccable'
REPO_URL='https://github.com/pbakaus/impeccable.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/impeccable"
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
        tail -n 220 "$logf" >&2 || true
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
command -v git >/dev/null || die "缺少 git"
command -v cargo >/dev/null || die "缺少 cargo"
cargo --version
rustc --version

echo "==== 1. 系统依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends build-essential pkg-config libssl-dev cmake

echo "==== 2. 取源码 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(sed -n '/^\[workspace\.package\]/,/^\[/s/^version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' Cargo.toml | head -n 1)"
[ -n "$VERSION" ] || VERSION="git-${SHORT_COMMIT}"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 构建 impeccable release 二进制 ===="
# 上游 release profile 启用 fat LTO；CI 构建改为 thin LTO + 多 codegen 单元缩短时间，
# 生成的二进制行为与 release 一致。
export CARGO_PROFILE_RELEASE_LTO=thin
export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16
run build cargo build --release --locked -p impeccable
BIN="$SRC_DIR/target/release/impeccable"
[ -x "$BIN" ] || die "缺少 release 二进制 target/release/impeccable"
ls -lh "$BIN"

echo "==== 4. 冒烟验证 ===="
run probe "$BIN" engine-probe
grep -q '^impeccable-engine ' "$LOG_DIR/probe.log" || die "engine-probe 输出不符合协议"
run version "$BIN" --version
grep -q '^impeccable ' "$LOG_DIR/version.log" || die "--version 输出异常"
run help "$BIN" --help
grep -qi 'Usage' "$LOG_DIR/help.log" || die "--help 输出缺少 Usage"

echo "==== 5. 打包产物 ===="
STAGE_PKG="$STAGE_ROOT/${NAME}-${VERSION}-linux-x64"
rm -rf "$STAGE_ROOT"
mkdir -p "$STAGE_PKG/bin"
cp "$BIN" "$STAGE_PKG/bin/impeccable"
cp README.md LICENSE "$STAGE_PKG/" 2>/dev/null || true
cp "$SRC_DIR/ENGINE_VERSION" "$STAGE_PKG/" 2>/dev/null || true
printf '%s\n' "$VERSION" > "$STAGE_PKG/VERSION.txt"
tar -C "$STAGE_ROOT" -czf "$ART_DIR/${NAME}-${VERSION}-linux-x64.tar.gz" "${NAME}-${VERSION}-linux-x64"

{
    echo "==== engine-probe ===="
    cat "$LOG_DIR/probe.log"
    echo "==== --version ===="
    cat "$LOG_DIR/version.log"
    echo "==== --help (head) ===="
    sed -n '1,40p' "$LOG_DIR/help.log"
    echo "PASS: impeccable engine-probe/--version/--help verified"
} > "$ART_DIR/${NAME}-smoke.log"
cp "$LOG_DIR/build.log" "$ART_DIR/build.log" 2>/dev/null || true

cat > "$ART_DIR/VERSION.txt" <<EOF
project=pbakaus/impeccable
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
rustc=$(rustc --version)
cargo=$(cargo --version)
artifact=${NAME}-${VERSION}-linux-x64.tar.gz
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 6. 产物校验 ===="
[ -s "$ART_DIR/${NAME}-${VERSION}-linux-x64.tar.gz" ] || die "发布 tarball 为空"
tar -tzf "$ART_DIR/${NAME}-${VERSION}-linux-x64.tar.gz" | sed -n '1,40p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: impeccable 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
