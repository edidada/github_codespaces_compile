#!/usr/bin/env bash
# congestion-control（SuperInstance/congestion-control）Linux x86_64 源码构建。
# 上游是零外部依赖的纯 Rust TCP 拥塞控制库：Reno、CUBIC、BBR 与带宽估计器。
# 构建流程按上游 CI 执行 clippy -D warnings、cargo test、cargo build --release、
# cargo doc，并运行 cargo package 生成官方 .crate，归档 rlib 与源码快照。
set -euo pipefail

NAME='congestion_control'
REPO_URL='https://github.com/SuperInstance/congestion-control.git'
BRANCH='main'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/congestion-control"
STAGE_ROOT="$WORK_DIR/stage"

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
        tail -n 200 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "rustc=$(rustc --version 2>&1 || true)  cargo=$(cargo --version 2>&1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
command -v git >/dev/null || die "缺少 git"
command -v cargo >/dev/null || die "缺少 cargo"

echo "==== 1. 系统依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends build-essential pkg-config

echo "==== 2. 取源码 ===="
run clone git -c core.autocrlf=false clone --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(sed -n 's/^version[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' Cargo.toml | head -n 1)"
[ -n "$VERSION" ] || die "无法从 Cargo.toml 解析版本"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 上游 CI：clippy / test / build / doc ===="
export CARGO_TERM_COLOR=never
command -v cargo-clippy >/dev/null || rustup component add clippy
run cargo-clippy cargo clippy --all-targets -- -D warnings
run cargo-test cargo test
run cargo-build cargo build --release
run cargo-doc cargo doc --no-deps

echo "==== 4. 打包 crate ===="
run cargo-package cargo package --allow-dirty
CRATE="target/package/${NAME}-${VERSION}.crate"
[ -f "$CRATE" ] || CRATE="$(find target/package -maxdepth 1 -name '*.crate' | head -n 1)"
[ -n "$CRATE" ] && [ -f "$CRATE" ] || die "cargo package 未生成 .crate"

echo "==== 5. 归档产物 ===="
RLIB="$(find target/release -maxdepth 2 -type f -name "lib${NAME}*.rlib" | head -n 1 || true)"
[ -n "$RLIB" ] || die "未找到 rlib 产物"
STAGE_PKG="$STAGE_ROOT/${NAME}-${VERSION}-linux-x64"
rm -rf "$STAGE_ROOT"
mkdir -p "$STAGE_PKG/lib"
cp "$RLIB" "$STAGE_PKG/lib/lib${NAME}.rlib"
cp Cargo.toml Cargo.lock README.md LICENSE "$STAGE_PKG/"
printf '%s\n' "$VERSION" > "$STAGE_PKG/VERSION.txt"

cp "$CRATE" "$ART_DIR/${NAME}-${VERSION}.crate"
git archive --format=tar --prefix="${NAME}-${VERSION}/" HEAD | gzip -n > "$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$STAGE_ROOT" -czf "$ART_DIR/${NAME}-${VERSION}-linux-x64.tar.gz" "${NAME}-${VERSION}-linux-x64"

cp "$LOG_DIR/cargo-test.log" "$ART_DIR/${NAME}-test.log"
cp "$LOG_DIR/cargo-clippy.log" "$ART_DIR/${NAME}-clippy.log"
{
    echo "==== cargo clippy --all-targets -- -D warnings ===="
    cat "$LOG_DIR/cargo-clippy.log"
    echo
    echo "==== cargo test ===="
    cat "$LOG_DIR/cargo-test.log"
} > "$ART_DIR/BUILD_SMOKE.log"

printf '%s\n' "$VERSION" > "$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"
{
    echo "project=SuperInstance/congestion-control"
    echo "repo=${REPO_URL}"
    echo "ref=${BRANCH}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "rustc=$(rustc --version)"
    echo "cargo=$(cargo --version)"
    echo "artifact=${NAME}-${VERSION}-linux-x64.tar.gz"
    echo "crate=${NAME}-${VERSION}.crate"
    echo "checks=cargo-clippy,cargo-test,cargo-build-release,cargo-doc,cargo-package"
} > "$ART_DIR/BUILD-INFO.txt"

echo "==== 6. 产物校验 ===="
[ -s "$ART_DIR/${NAME}-${VERSION}-linux-x64.tar.gz" ] || die "release tarball 为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "source tarball 为空"
[ -s "$ART_DIR/${NAME}-${VERSION}.crate" ] || die "crate 为空"
tar -tzf "$ART_DIR/${NAME}-${VERSION}-linux-x64.tar.gz" | sed -n '1,30p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: congestion-control 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
