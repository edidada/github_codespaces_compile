#!/usr/bin/env bash
# Agnes Harness（AgnesAI-Labs/agnes-harness，AGH 智能体框架）Linux x86_64 源码构建。
# 上游为 pnpm workspace（TypeScript；.node-version=24.20.0，packageManager=pnpm@10.34.5）。
# 构建流程按上游 docs/guide/install.md 与 CI 执行：
#   1. 克隆 main
#   2. pnpm install --frozen-lockfile
#   3. AGNES_NATIVE_BUILDER=glibc228 在 Docker 中构建 host / system-node 原生模块（glibc 2.28+）
#   4. pnpm --filter @agnes/cli build:local 产出 packages/cli/dist/local 完整本地发行版
#      （CLI + daemon + worker + Web 工作台 + 平台原生资源）
#   5. 运行 agnes.mjs --help 冒烟，打包 tar.gz 并记录版本与提交
set -euo pipefail

NAME='agnes_harness'
REPO_URL='https://github.com/AgnesAI-Labs/agnes-harness.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/agnes-harness"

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
        tail -n 180 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "node=$(node --version 2>&1 || true)  pnpm=$(pnpm --version 2>&1 || true)"
echo "docker=$(docker --version 2>&1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
command -v git >/dev/null || die "缺少 git"
command -v docker >/dev/null || die "缺少 docker（AGNES_NATIVE_BUILDER=glibc228 需要）"

if ! command -v cc >/dev/null || ! command -v python3 >/dev/null; then
    log "安装构建依赖：build-essential python3"
    sudo apt-get update -qq
    sudo apt-get install -y -qq --no-install-recommends build-essential python3
fi

echo "==== 1. 克隆上游 ===="
run clone git -c core.autocrlf=false clone --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"

NODE_PIN="$(tr -d 'v \r\n' < .node-version)"
ACTUAL_NODE="$(node -p 'process.versions.node')"
[ "$ACTUAL_NODE" = "$NODE_PIN" ] || die "Node 版本不匹配：期望 ${NODE_PIN}，实际 ${ACTUAL_NODE}"
EXPECTED_PNPM="$(node -p "require('./package.json').packageManager.replace(/^pnpm@/, '')")"
ACTUAL_PNPM="$(pnpm --version)"
[ "$ACTUAL_PNPM" = "$EXPECTED_PNPM" ] || die "pnpm 版本不匹配：期望 ${EXPECTED_PNPM}，实际 ${ACTUAL_PNPM}"
VERSION="$(node -e "const t=require('fs').readFileSync('packages/cli/tools/release-version.mjs','utf8');const m=t.match(/PUBLIC_PACKAGE_VERSION\s*=\s*['\"]([^'\"]+)['\"]/);if(!m)process.exit(2);process.stdout.write(m[1])")"
log "commit=${SHORT_COMMIT} version=${VERSION} node=${ACTUAL_NODE} pnpm=${ACTUAL_PNPM}"

echo "==== 2. 安装依赖 ===="
export CI=true
export AGNES_NATIVE_BUILDER=glibc228
run install node tools/toolchain/run.mjs install --frozen-lockfile

echo "==== 3. 构建原生模块（glibc 2.28 兼容） ===="
run host-native node tools/toolchain/run.mjs --filter @agnes/host build:native
run system-native node tools/toolchain/run.mjs --filter @agnes/system-node build:native

echo "==== 4. 构建本地发行版 ===="
run build-local node tools/toolchain/run.mjs --filter @agnes/cli build:local
[ -f packages/cli/dist/local/agnes.mjs ] || die "缺少本地发行版入口 packages/cli/dist/local/agnes.mjs"
run smoke node packages/cli/dist/local/agnes.mjs --help

echo "==== 5. 打包产物 ===="
STAGE_DIR="$WORK_DIR/stage"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR"
cp -a packages/cli/dist/local "$STAGE_DIR/agnes-harness"
tar -czf "$ART_DIR/agnes-harness-linux-x64.tar.gz" -C "$STAGE_DIR" agnes-harness
printf '%s\n' "$VERSION" > "$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"
{
    echo "project=agnes-harness"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "node=${ACTUAL_NODE}"
    echo "pnpm=${ACTUAL_PNPM}"
    echo "arch=linux-x64"
    echo "native_builder=glibc228"
} > "$ART_DIR/BUILD-INFO.txt"
ls -lh "$ART_DIR"
log "全部完成"
