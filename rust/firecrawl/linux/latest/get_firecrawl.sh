#!/usr/bin/env bash
# Firecrawl Local（firecrawl/firecrawl 仓库 apps/local）Linux x86_64 Rust 源码构建。
# 上游 README：Firecrawl Local 是独立 Rust crate（firecrawl-local 0.1.x），
# 通过 apps/local/Cargo.toml 引用 apps/api/native/crates/firecrawl-core，
# 产出单文件二进制，提供 scrape/crawl/map/serve/mcp 等命令。构建流程：
#   1. 克隆 main，从 apps/local/Cargo.toml 解析版本
#   2. 在 apps/local 执行 cargo build --release --locked
#   3. 冒烟 `firecrawl-local --version` 与 `--help`，打包二进制 tar.gz
set -euo pipefail

NAME='firecrawl'
REPO_URL='https://github.com/firecrawl/firecrawl.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/firecrawl"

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
        tail -n 260 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
rustc --version
cargo --version
git --version
command -v cc >/dev/null 2>&1 || die "缺少 C 编译器 cc"
for p in git tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
COMMIT="$(git -C "$SRC_DIR" rev-parse HEAD)"
SHORT_COMMIT="$(git -C "$SRC_DIR" rev-parse --short HEAD)"
VERSION="$(sed -n 's/^version = "\([^"]*\)".*/\1/p' "$SRC_DIR/apps/local/Cargo.toml" | head -n 1)"
[ -n "$VERSION" ] || die "无法从 apps/local/Cargo.toml 解析版本"
log "version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 2. 构建 firecrawl-local（release） ===="
cd "$SRC_DIR/apps/local"
export CARGO_TERM_COLOR=never
run cargo-build cargo build --release --locked
BIN="$SRC_DIR/apps/local/target/release/firecrawl-local"
[ -x "$BIN" ] || die "缺少构建产物 $BIN"
ls -lh "$BIN"

echo "==== 3. 冒烟校验 ===="
run smoke-version "$BIN" --version
grep -Fq "$VERSION" "$LOG_DIR/smoke-version.log" || { cat "$LOG_DIR/smoke-version.log" >&2; die "firecrawl-local --version 输出未包含版本 ${VERSION}"; }
run smoke-help "$BIN" --help
grep -qi 'scrape' "$LOG_DIR/smoke-help.log" || { cat "$LOG_DIR/smoke-help.log" >&2; die "firecrawl-local --help 输出异常"; }
run smoke-file file "$BIN"
run smoke-ldd ldd "$BIN" || true

echo "==== 4. 打包产物 ===="
STAGE="$WORK_DIR/stage/firecrawl-local-${VERSION}-linux-x86_64"
mkdir -p "$STAGE/bin" "$STAGE/share"
cp -a "$BIN" "$STAGE/bin/"
cp -a "$SRC_DIR/apps/local/README.md" "$STAGE/" 2>/dev/null || true
cp -a "$SRC_DIR/LICENSE" "$STAGE/" 2>/dev/null || true
cp -a "$SRC_DIR/apps/local/Cargo.toml" "$STAGE/share/" 2>/dev/null || true
run package-tar tar -czf "$ART_DIR/firecrawl-local-${VERSION}-linux-x86_64.tar.gz" \
    -C "$WORK_DIR/stage" "firecrawl-local-${VERSION}-linux-x86_64"
tar -tzf "$ART_DIR/firecrawl-local-${VERSION}-linux-x86_64.tar.gz" > "$LOG_DIR/tarball-list.log"
grep -q "firecrawl-local-${VERSION}-linux-x86_64/bin/firecrawl-local" "$LOG_DIR/tarball-list.log" || die "tar 包缺少二进制"

{
    echo "==== firecrawl-local --version ===="
    cat "$LOG_DIR/smoke-version.log"
    echo "==== firecrawl-local --help (head) ===="
    sed -n '1,60p' "$LOG_DIR/smoke-help.log"
    echo "==== file ===="
    cat "$LOG_DIR/smoke-file.log"
    echo "==== ldd ===="
    cat "$LOG_DIR/smoke-ldd.log" 2>/dev/null || true
    echo "==== tarball contents ===="
    cat "$LOG_DIR/tarball-list.log"
    echo "PASS: firecrawl-local release binary + --version/--help smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=firecrawl/firecrawl
component=apps/local (firecrawl-local)
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
rustc=$(rustc --version)
cargo=$(cargo --version)
artifact=$(basename "$ART_DIR/firecrawl-local-${VERSION}-linux-x86_64.tar.gz")
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 5. 归档校验 ===="
[ -s "$ART_DIR/firecrawl-local-${VERSION}-linux-x86_64.tar.gz" ] || die "二进制 tar 包为空"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: Firecrawl Local 源码编译完成（version=${VERSION} commit=${SHORT_COMMIT}）"
