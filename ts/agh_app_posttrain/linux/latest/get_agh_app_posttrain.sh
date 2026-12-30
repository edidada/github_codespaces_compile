#!/usr/bin/env bash
# AGH 后训练工作台插件（AgnesAI-Labs/agh-app-posttrain）Linux x86_64 源码构建。
# 上游为 Agnes Harness 插件（TypeScript + esbuild；.node-version=24.20.0，
# packageManager=pnpm@10.34.5），构建需要固定提交的 agnes-harness 预览 SDK。
# SDK 提交从插件的 .github/workflows/verify-plugin.yml（agnes-harness checkout ref）
# 解析，与插件 CI 保持一致。构建流程按上游 docs/development/source-build.md：
#   1. 克隆插件 main 与对应提交的 AGH SDK
#   2. SDK 安装依赖、编译预览声明、构建 host/system-node 原生辅助
#   3. 插件 link-local 链接 SDK，安装冻结依赖，sdk:check / check:docs / typecheck / build
#   4. 单元测试 + check:package 生成官方插件归档并复制到 artifacts
set -euo pipefail

NAME='agh_app_posttrain'
PLUGIN_URL='https://github.com/AgnesAI-Labs/agh-app-posttrain.git'
PLUGIN_BRANCH='main'
SDK_URL='https://github.com/AgnesAI-Labs/agnes-harness.git'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/plugin"
SDK_DIR="$WORK_DIR/agnes-harness-sdk"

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
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
command -v git >/dev/null || die "缺少 git"
command -v tar >/dev/null || die "缺少 tar"

if ! command -v cc >/dev/null || ! command -v python3 >/dev/null; then
    log "安装构建依赖：build-essential python3"
    sudo apt-get update -qq
    sudo apt-get install -y -qq --no-install-recommends build-essential python3
fi

echo "==== 1. 克隆插件与 AGH SDK ===="
run clone-plugin git -c core.autocrlf=false clone --depth=1 --single-branch --branch "$PLUGIN_BRANCH" "$PLUGIN_URL" "$SRC_DIR"
PLUGIN_COMMIT="$(git -C "$SRC_DIR" rev-parse HEAD)"
PLUGIN_SHORT_COMMIT="$(git -C "$SRC_DIR" rev-parse --short HEAD)"
PLUGIN_VERSION="$(node -e "const fs=require('fs');process.stdout.write(JSON.parse(fs.readFileSync(process.argv[1],'utf8')).version)" "$SRC_DIR/package.json")"

VERIFY_YML="$SRC_DIR/.github/workflows/verify-plugin.yml"
SDK_REF=""
if [ -f "$VERIFY_YML" ]; then
    SDK_REF="$(awk '
        /repository:[[:space:]]*AgnesAI-Labs\/agnes-harness/ { seen=1; next }
        seen && /^[[:space:]]*ref:/ {
            sub(/^[[:space:]]*ref:[[:space:]]*/, "");
            sub(/[[:space:]]+$/, "");
            print; exit
        }
    ' "$VERIFY_YML")"
fi
if ! [[ "$SDK_REF" =~ ^[0-9a-f]{40}$ ]] && [ -f "$SRC_DIR/docs/development/source-build.md" ]; then
    SDK_REF="$(grep -oE '[0-9a-f]{40}' "$SRC_DIR/docs/development/source-build.md" | head -n 1 || true)"
fi
[[ "$SDK_REF" =~ ^[0-9a-f]{40}$ ]] || die "无法从插件仓库解析 agnes-harness SDK 提交"
log "plugin=${PLUGIN_SHORT_COMMIT} version=${PLUGIN_VERSION} sdk=${SDK_REF}"

fetch_sdk() {
    set -euo pipefail
    local dir="$1" url="$2" ref="$3"
    mkdir -p "$dir"
    git -C "$dir" init -q
    git -C "$dir" remote add origin "$url"
    if git -C "$dir" fetch --depth=1 origin "$ref" && git -C "$dir" checkout -q FETCH_HEAD; then
        :
    else
        rm -rf "$dir"
        mkdir -p "$dir"
        curl -fsSL "https://github.com/AgnesAI-Labs/agnes-harness/archive/${ref}.tar.gz" \
            | tar -xz --strip-components=1 -C "$dir"
    fi
}
export -f fetch_sdk
run clone-sdk bash -c 'fetch_sdk "$1" "$2" "$3"' _ "$SDK_DIR" "$SDK_URL" "$SDK_REF"

cd "$SDK_DIR"
SDK_COMMIT="$(git rev-parse HEAD 2>/dev/null || echo "$SDK_REF")"
SDK_NODE_PIN="$(tr -d 'v \r\n' < .node-version)"
ACTUAL_NODE="$(node -p 'process.versions.node')"
[ "$ACTUAL_NODE" = "$SDK_NODE_PIN" ] || die "SDK Node 版本不匹配：期望 ${SDK_NODE_PIN}，实际 ${ACTUAL_NODE}"
SDK_PNPM_PIN="$(node -p "require('./package.json').packageManager.replace(/^pnpm@/, '')")"
ACTUAL_PNPM="$(pnpm --version)"
[ "$ACTUAL_PNPM" = "$SDK_PNPM_PIN" ] || die "SDK pnpm 版本不匹配：期望 ${SDK_PNPM_PIN}，实际 ${ACTUAL_PNPM}"

PLUGIN_NODE_PIN="$(tr -d 'v \r\n' < "$SRC_DIR/.node-version")"
[ "$ACTUAL_NODE" = "$PLUGIN_NODE_PIN" ] || die "插件 Node 版本不匹配：期望 ${PLUGIN_NODE_PIN}，实际 ${ACTUAL_NODE}"
PLUGIN_PNPM_PIN="$(node -p "require(process.argv[1]).packageManager.replace(/^pnpm@/, '')" "$SRC_DIR/package.json")"
[ "$ACTUAL_PNPM" = "$PLUGIN_PNPM_PIN" ] || die "插件 pnpm 版本不匹配：期望 ${PLUGIN_PNPM_PIN}，实际 ${ACTUAL_PNPM}"
log "sdk_commit=${SDK_COMMIT} node=${ACTUAL_NODE} pnpm=${ACTUAL_PNPM}"

echo "==== 2. 准备 AGH 预览 SDK ===="
export CI=true
run sdk-install node tools/toolchain/run.mjs install --frozen-lockfile --ignore-scripts
run sdk-declarations node tools/toolchain/run.mjs exec tsc -b \
    packages/plugin-runtime packages/protocol packages/resource-control-runtime \
    packages/web-client packages/web-ui
run sdk-host-native node tools/toolchain/run.mjs --filter @agnes/host build:native
run sdk-system-native node tools/toolchain/run.mjs --filter @agnes/system-node build:native

echo "==== 3. 链接 SDK 并构建插件 ===="
run plugin-link node tools/toolchain/run.mjs --dir "$SRC_DIR" exec node scripts/link-local.mjs "$SDK_DIR"
run plugin-install node tools/toolchain/run.mjs --dir "$SRC_DIR" install --frozen-lockfile --ignore-scripts
run plugin-sdk-check node tools/toolchain/run.mjs --dir "$SRC_DIR" run sdk:check
run plugin-check-docs node tools/toolchain/run.mjs --dir "$SRC_DIR" run check:docs
run plugin-typecheck node tools/toolchain/run.mjs --dir "$SRC_DIR" run typecheck
run plugin-build node tools/toolchain/run.mjs --dir "$SRC_DIR" run build

[ -f "$SRC_DIR/dist/index.js" ] || die "缺少插件后端产物 dist/index.js"
[ -f "$SRC_DIR/client/index.js" ] || die "缺少插件前端产物 client/index.js"

echo "==== 4. 测试与打包检查 ===="
run plugin-test node tools/toolchain/run.mjs --dir "$SRC_DIR" run test
RECEIPT="$WORK_DIR/package-receipt.json"
run plugin-check-package node tools/toolchain/run.mjs --dir "$SRC_DIR" run check:package --receipt "$RECEIPT"
[ -f "$RECEIPT" ] || die "缺少 check:package 回执 ${RECEIPT}"
ARCHIVE="$(node -e "process.stdout.write(JSON.parse(require('fs').readFileSync(process.argv[1],'utf8')).archive)" "$RECEIPT")"
[ -f "$ARCHIVE" ] || die "缺少插件归档 ${ARCHIVE}"

echo "==== 5. 收集产物 ===="
cp "$ARCHIVE" "$ART_DIR/agh-posttrain-plugin-${PLUGIN_VERSION}.tgz"
cp "$RECEIPT" "$ART_DIR/package-receipt.json"
printf '%s\n' "$PLUGIN_VERSION" > "$ART_DIR/VERSION.txt"
printf '%s\n' "$PLUGIN_COMMIT" > "$ART_DIR/COMMIT.txt"
{
    echo "project=agh-app-posttrain"
    echo "version=${PLUGIN_VERSION}"
    echo "commit=${PLUGIN_COMMIT}"
    echo "sdk_commit=${SDK_COMMIT}"
    echo "sdk_ref=${SDK_REF}"
    echo "node=${ACTUAL_NODE}"
    echo "pnpm=${ACTUAL_PNPM}"
    echo "arch=linux-x64"
} > "$ART_DIR/BUILD-INFO.txt"
ls -lh "$ART_DIR"
log "全部完成"
