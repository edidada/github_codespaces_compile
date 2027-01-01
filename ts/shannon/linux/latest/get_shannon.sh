#!/usr/bin/env bash
# Shannon（KeygraphHQ/shannon）Linux x86_64 源码构建。
# 上游为 pnpm workspace（TypeScript，packageManager=pnpm@10.33.0），核心 CLI
# 包为 apps/cli（@keygraph/shannon，tsdown 构建 dist/index.mjs）。构建流程：
#   1. 克隆 main
#   2. pnpm install --frozen-lockfile
#   3. pnpm --filter @keygraph/shannon build 产出 dist/index.mjs
#   4. 冒烟：源码版 version --json / help；npm pack 后用 npm install 实际安装
#      打包产物并运行 version --json，校验 dist 与 infra 已入包
set -euo pipefail

NAME='shannon'
REPO_URL='https://github.com/KeygraphHQ/shannon.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/shannon"
PACK_DIR="$WORK_DIR/pack"
NPM_SMOKE_DIR="$WORK_DIR/npm-smoke"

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
        tail -n 220 "$logf" >&2 || true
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
node --version
npm --version
pnpm --version
git --version
for p in git node npm pnpm; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(node -p "require('./apps/cli/package.json').version")"
EXPECTED_PNPM="$(node -p "require('./package.json').packageManager.replace(/^pnpm@/, '')")"
ACTUAL_PNPM="$(pnpm --version)"
[ "$ACTUAL_PNPM" = "$EXPECTED_PNPM" ] || die "pnpm 版本不匹配：期望 ${EXPECTED_PNPM}，实际 ${ACTUAL_PNPM}"
log "version=${VERSION} commit=${SHORT_COMMIT} pnpm=${ACTUAL_PNPM}"

echo "==== 2. 安装依赖并构建 CLI ===="
export CI=true
run install pnpm install --frozen-lockfile
run build pnpm --filter @keygraph/shannon build
[ -f apps/cli/dist/index.mjs ] || die "缺少构建产物 apps/cli/dist/index.mjs"
[ -f apps/cli/infra/compose.yml ] || die "缺少 apps/cli/infra/compose.yml"

echo "==== 3. 冒烟测试（源码构建） ===="
run smoke-version env SHANNON_LOCAL=1 node apps/cli/dist/index.mjs version --json
grep -q '"mode": "local"' "$LOG_DIR/smoke-version.log" || { cat "$LOG_DIR/smoke-version.log" >&2; die "version --json 输出缺少 local 模式"; }
run smoke-help env SHANNON_LOCAL=1 node apps/cli/dist/index.mjs help
grep -qi 'Usage' "$LOG_DIR/smoke-help.log" || { cat "$LOG_DIR/smoke-help.log" >&2; die "help 输出缺少 Usage"; }

echo "==== 4. 打包 npm tarball 并验证安装 ===="
mkdir -p "$PACK_DIR" "$NPM_SMOKE_DIR"
run pack bash -c 'cd "$1/apps/cli" && npm pack --pack-destination "$2"' _ "$SRC_DIR" "$PACK_DIR"
TARBALL="$(find "$PACK_DIR" -maxdepth 1 -name '*.tgz' | head -n 1)"
[ -n "$TARBALL" ] || die "npm pack 未产出 tarball"
tar -tzf "$TARBALL" > "$LOG_DIR/tarball-list.log"
grep -q '^package/dist/index.mjs$' "$LOG_DIR/tarball-list.log" || die "tarball 缺少 package/dist/index.mjs"
grep -q '^package/infra/compose.yml$' "$LOG_DIR/tarball-list.log" || die "tarball 缺少 package/infra/compose.yml"
run npm-init bash -c 'cd "$1" && npm init -y >/dev/null && npm install --no-audit --no-fund "$2"' _ "$NPM_SMOKE_DIR" "$TARBALL"
run smoke-packed node "$NPM_SMOKE_DIR/node_modules/@keygraph/shannon/dist/index.mjs" version --json
grep -q '"mode": "npx"' "$LOG_DIR/smoke-packed.log" || { cat "$LOG_DIR/smoke-packed.log" >&2; die "已安装 tarball 的 version 输出缺少 npx 模式"; }

echo "==== 5. 收集产物 ===="
cp "$TARBALL" "$ART_DIR/"
{
    echo "==== source version --json ===="
    cat "$LOG_DIR/smoke-version.log"
    echo "==== source help ===="
    cat "$LOG_DIR/smoke-help.log"
    echo "==== packed npm install version --json ===="
    cat "$LOG_DIR/smoke-packed.log"
    echo "==== tarball contents ===="
    cat "$LOG_DIR/tarball-list.log"
    echo "PASS: shannon CLI build + npm tarball install smoke verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=KeygraphHQ/shannon
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
node=$(node --version)
pnpm=${ACTUAL_PNPM}
package=@keygraph/shannon
tarball=$(basename "$TARBALL")
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 6. 归档校验 ===="
[ -s "$ART_DIR/$(basename "$TARBALL")" ] || die "npm tarball 为空"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: Shannon 源码编译完成（version=${VERSION} commit=${SHORT_COMMIT}）"
