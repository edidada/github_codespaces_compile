#!/usr/bin/env bash
# rat_congestion（0ldm0s/rat_congestion）Linux x86_64 源码构建。
# 上游是纯 Rust 拥塞控制算法库（BBR + CUBIC + 智能切换，仅依赖 fastrand）。
# 构建流程：cargo test / cargo build --release --all-targets / cargo doc /
# 运行三个官方示例做冒烟 / cargo package 生成官方 .crate，并归档示例二进制、
# rlib、源码快照与校验和。
set -euo pipefail

NAME='rat_congestion'
REPO_URL='https://github.com/0ldm0s/rat_congestion.git'
BRANCH='master'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/rat_congestion"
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

echo "==== 3. 测试、构建、文档 ===="
export CARGO_TERM_COLOR=never
run cargo-test cargo test --all-targets
run cargo-test-doc cargo test --doc
run cargo-build cargo build --release --all-targets
run cargo-doc cargo doc --no-deps

echo "==== 4. 示例冒烟 ===="
for ex in basic_usage advanced_scenarios performance_comparison; do
    [ -x "target/release/examples/$ex" ] || die "缺少示例二进制 target/release/examples/$ex"
    run "example-$ex" timeout 120 "./target/release/examples/$ex"
done

echo "==== 5. 打包 crate ===="
run cargo-package cargo package --allow-dirty
CRATE="target/package/${NAME}-${VERSION}.crate"
[ -f "$CRATE" ] || CRATE="$(find target/package -maxdepth 1 -name '*.crate' | head -n 1)"
[ -n "$CRATE" ] && [ -f "$CRATE" ] || die "cargo package 未生成 .crate"

echo "==== 6. 归档产物 ===="
RLIB="$(find target/release -maxdepth 2 -type f -name "lib${NAME}*.rlib" | head -n 1 || true)"
[ -n "$RLIB" ] || die "未找到 rlib 产物"
STAGE_PKG="$STAGE_ROOT/${NAME}-${VERSION}-linux-x64"
rm -rf "$STAGE_ROOT"
mkdir -p "$STAGE_PKG/bin" "$STAGE_PKG/lib"
cp target/release/examples/basic_usage target/release/examples/advanced_scenarios target/release/examples/performance_comparison "$STAGE_PKG/bin/"
cp "$RLIB" "$STAGE_PKG/lib/lib${NAME}.rlib"
cp Cargo.toml Cargo.lock README.md README.en.md LICENSE "$STAGE_PKG/"
printf '%s\n' "$VERSION" > "$STAGE_PKG/VERSION.txt"

cp "$CRATE" "$ART_DIR/${NAME}-${VERSION}.crate"
git archive --format=tar --prefix="${NAME}-${VERSION}/" HEAD | gzip -n > "$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$STAGE_ROOT" -czf "$ART_DIR/${NAME}-${VERSION}-linux-x64.tar.gz" "${NAME}-${VERSION}-linux-x64"

cp "$LOG_DIR/cargo-test.log" "$ART_DIR/${NAME}-test.log"
cp "$LOG_DIR/cargo-test-doc.log" "$ART_DIR/${NAME}-doc-test.log"
{
    echo "==== cargo test --all-targets ===="
    cat "$LOG_DIR/cargo-test.log"
    echo
    echo "==== cargo test --doc ===="
    cat "$LOG_DIR/cargo-test-doc.log"
    for ex in basic_usage advanced_scenarios performance_comparison; do
        echo "==== example ${ex} ===="
        cat "$LOG_DIR/example-${ex}.log"
    done
} > "$ART_DIR/BUILD_SMOKE.log"

printf '%s\n' "$VERSION" > "$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"
{
    echo "project=0ldm0s/rat_congestion"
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
    echo "checks=cargo-test,cargo-test-doc,cargo-build-release,cargo-doc,examples,cargo-package"
} > "$ART_DIR/BUILD-INFO.txt"

echo "==== 7. 产物校验 ===="
[ -s "$ART_DIR/${NAME}-${VERSION}-linux-x64.tar.gz" ] || die "release tarball 为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "source tarball 为空"
[ -s "$ART_DIR/${NAME}-${VERSION}.crate" ] || die "crate 为空"
tar -tzf "$ART_DIR/${NAME}-${VERSION}-linux-x64.tar.gz" | sed -n '1,30p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: rat_congestion 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
