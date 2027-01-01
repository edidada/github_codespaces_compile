#!/usr/bin/env bash
# Hatchet（hatchet-dev/hatchet）Linux x86_64 Go 源码构建。
# 上游 Go module（go 1.26.10），CLI 位于 cmd/hatchet-cli；按 .goreleaser.yml：
# 先运行 hack/build/embedded-ui.sh 用 Node/pnpm 构建内嵌 Web 控制台到
# cmd/hatchet-cli/cli/internal/ui/assets，再 CGO_ENABLED=0 编译 hatchet 二进制
#（ldflags 注入 cli.Version）。动态解析最新稳定 tag 并浅克隆，冒烟
# `hatchet --version` / `--help` 与嵌入 UI 校验，打包 tar.gz。
set -euo pipefail

NAME='hatchet'
REPO_URL='https://github.com/hatchet-dev/hatchet.git'
DEFAULT_BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/hatchet"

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
go version
node --version
pnpm --version
python3 --version
git --version
for p in git go node pnpm python3 tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 解析最新稳定版本并克隆源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v?[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
if [ -n "${TAG:-}" ]; then REF="$TAG"; else REF="$DEFAULT_BRANCH"; fi
log "解析版本: REF=${REF}"
run clone git -c core.autocrlf=false clone --quiet --depth=1 --branch "$REF" --single-branch "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VER="${REF#v}"
log "version=${VER} ref=${REF} commit=${SHORT_COMMIT}"

echo "==== 2. 构建内嵌 Web 控制台（Node/pnpm） ===="
run embedded-ui bash hack/build/embedded-ui.sh
[ -f cmd/hatchet-cli/cli/internal/ui/assets/index.html ] || die "缺少内嵌前端 cmd/hatchet-cli/cli/internal/ui/assets/index.html"
UI_FILES="$(find cmd/hatchet-cli/cli/internal/ui/assets -type f | wc -l)"
log "embedded_ui_files=${UI_FILES}"

echo "==== 3. 编译 hatchet CLI（Go） ===="
mkdir -p "$WORK_DIR/bin"
BIN="$WORK_DIR/bin/hatchet"
run go-build env CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath \
    -ldflags "-s -w -X github.com/hatchet-dev/hatchet/cmd/hatchet-cli/cli.Version=${REF}" \
    -o "$BIN" ./cmd/hatchet-cli
[ -x "$BIN" ] || die "缺少构建产物 $BIN"
ls -lh "$BIN"

echo "==== 4. 冒烟校验 ===="
go version -m "$BIN" > "$LOG_DIR/smoke-goversion.log" 2>&1
grep -q 'github.com/hatchet-dev/hatchet' "$LOG_DIR/smoke-goversion.log" \
    || { cat "$LOG_DIR/smoke-goversion.log" >&2; die "hatchet 二进制的 Go 模块信息异常"; }
run smoke-version "$BIN" --version
grep -Fxq "$REF" "$LOG_DIR/smoke-version.log" || { cat "$LOG_DIR/smoke-version.log" >&2; die "hatchet --version 输出异常（期望 ${REF}）"; }
run smoke-help timeout 60 "$BIN" --help
grep -qi 'Usage' "$LOG_DIR/smoke-help.log" || { cat "$LOG_DIR/smoke-help.log" >&2; die "hatchet --help 输出缺少 Usage"; }

echo "==== 5. 打包产物 ===="
STAGE="$WORK_DIR/stage/hatchet-${VER}-linux-x86_64"
mkdir -p "$STAGE/bin"
cp -a "$BIN" "$STAGE/bin/hatchet"
for f in LICENSE README.md CHANGELOG.md; do
    [ -f "$SRC_DIR/$f" ] && cp -a "$SRC_DIR/$f" "$STAGE/" || true
done
run package-tar tar -czf "$ART_DIR/hatchet-${VER}-linux-x86_64.tar.gz" \
    -C "$WORK_DIR/stage" "hatchet-${VER}-linux-x86_64"
tar -tzf "$ART_DIR/hatchet-${VER}-linux-x86_64.tar.gz" > "$LOG_DIR/tarball-list.log"
grep -q "hatchet-${VER}-linux-x86_64/bin/hatchet" "$LOG_DIR/tarball-list.log" || die "tar 包缺少 hatchet 二进制"

{
    echo "==== hatchet --version ===="
    cat "$LOG_DIR/smoke-version.log"
    echo "==== hatchet --help (head) ===="
    sed -n '1,60p' "$LOG_DIR/smoke-help.log"
    echo "==== go version -m (head) ===="
    sed -n '1,40p' "$LOG_DIR/smoke-goversion.log"
    echo "==== embedded UI files ===="
    echo "$UI_FILES"
    echo "==== tarball contents ===="
    cat "$LOG_DIR/tarball-list.log"
    echo "PASS: hatchet CLI + embedded UI + version/help smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=hatchet-dev/hatchet
repo=${REPO_URL}
ref=${REF}
version=${VER}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
go=$(go version)
node=$(node --version)
pnpm=$(pnpm --version)
embedded_ui_files=${UI_FILES}
binary=$(basename "$ART_DIR/hatchet-${VER}-linux-x86_64.tar.gz")
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 6. 归档校验 ===="
[ -s "$ART_DIR/hatchet-${VER}-linux-x86_64.tar.gz" ] || die "hatchet tar 包为空"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: Hatchet 源码编译完成（version=${VER} ref=${REF} commit=${SHORT_COMMIT}）"
