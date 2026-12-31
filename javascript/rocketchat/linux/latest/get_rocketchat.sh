#!/usr/bin/env bash
# Rocket.Chat（RocketChat/Rocket.Chat）Linux x86_64 源码构建。
# Rocket.Chat 是 Node.js 编写的开源即时通讯平台，monorepo（yarn 4 workspace +
# turbo），服务端与 Web 客户端位于 apps/meteor。动态解析最新稳定 tag（vX.Y.Z），
# 浅克隆源码；使用仓库内 .yarn/releases/yarn-4.18.1.cjs 安装依赖，按上游 CI
# 执行 `BABEL_ENV=production yarn turbo run build:ci --filter=@rocket.chat/meteor`，
# 输出 apps/meteor/dist（服务端 + 客户端静态资源）。
# 冒烟：校验 dist/server/start.js 与 dist/_public，并按上游 .docker 脚本
# stage-context + release-bundle 生成可部署的 Rocket.Chat release tar.gz。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='rocketchat'
REPO_URL='https://github.com/RocketChat/Rocket.Chat.git'
DEFAULT_BRANCH='develop'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$SRC_DIR"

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
node --version
npm --version
git --version
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git node npm tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 解析最新稳定版本并克隆源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v?[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
if [ -n "${TAG:-}" ]; then REF="$TAG"; else REF="$DEFAULT_BRANCH"; fi
log "解析版本: REF=${REF}"
run clone git clone --depth=1 --branch "$REF" --single-branch "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
VER="${REF#v}"
log "version=${VER} commit=${COMMIT}"

YARN_RELEASE="$SRC_DIR/.yarn/releases/yarn-4.18.1.cjs"
[ -s "$YARN_RELEASE" ] || YARN_RELEASE="$(find "$SRC_DIR/.yarn/releases" -maxdepth 1 -type f -name 'yarn-*.cjs' | head -n 1 || true)"
[ -n "${YARN_RELEASE:-}" ] && [ -s "$YARN_RELEASE" ] || die "未找到仓库内 yarn release cjs"
BIN_DIR="$WORK_DIR/bin"
mkdir -p "$BIN_DIR"
cat > "$BIN_DIR/yarn" <<EOF
#!/usr/bin/env bash
exec node "$YARN_RELEASE" "\$@"
EOF
chmod +x "$BIN_DIR/yarn"
export PATH="$BIN_DIR:$PATH"
export npm_config_nodedir
npm_config_nodedir="$(node -p "require('node:path').resolve(process.execPath, '../..')")"
export NODE_OPTIONS="${NODE_OPTIONS:---max-old-space-size=8192}"

echo "==== 2. 安装依赖（yarn 4） ===="
run yarn-version yarn --version
run yarn-config yarn config set supportedArchitectures --json '{"os":["linux"],"cpu":["x64"],"libc":["glibc"]}'
run yarn-install env YARN_ENABLE_HARDENED_MODE=0 yarn install --immutable

echo "==== 3. 构建 Rocket.Chat（workspace packages + apps/meteor build:ci） ===="
# 与上游 .github/workflows/ci.yml 一致：先执行根目录 yarn build 生成各 workspace 包产物
# （如 packages/fuselage/dist/fuselage.production.js），再构建 apps/meteor。
run build-packages env BABEL_ENV=production NODE_ENV=production NODE_OPTIONS="$NODE_OPTIONS" yarn build
run install-meteor bash -lc 'command -v meteor >/dev/null 2>&1 || curl -fsSL https://install.meteor.com | sed s/--progress-bar/-sL/g | sh'
export PATH="$HOME/.meteor:$PATH"
run build-ci env BABEL_ENV=production NODE_OPTIONS="$NODE_OPTIONS" yarn turbo run build:ci --filter=@rocket.chat/meteor --concurrency=3
ls -la "$SRC_DIR/apps/meteor/dist" | head -n 30 || true
ls -la "$SRC_DIR/apps/meteor/dist/server" | head -n 15 || true

echo "==== 4. 冒烟校验 ===="
DIST="$SRC_DIR/apps/meteor/dist"
[ -f "$DIST/server/start.js" ] || die "缺少 dist/server/start.js"
[ -d "$DIST/_public" ] || die "缺少 dist/_public"
[ -d "$DIST/private" ] || die "缺少 dist/private"
CLIENT_FILES="$(find "$DIST/_public" -type f | wc -l)"
[ "$CLIENT_FILES" -gt 50 ] || die "dist/_public 文件数量异常: $CLIENT_FILES"
log "PASS: apps/meteor/dist 完整（server/start.js 存在，_public 文件数=${CLIENT_FILES}）"

echo "==== 5. 打包可部署 release tar.gz ===="
run stage-context bash apps/meteor/.docker/stage-context.sh "$WORK_DIR/build-context"
du -sh "$WORK_DIR/build-context"
[ -f "$WORK_DIR/build-context/apps/meteor/dist/server/start.js" ] || die "prune 后的 build context 缺少 dist/server/start.js"
run release-bundle bash apps/meteor/.docker/release-bundle.sh "$WORK_DIR/build-context" "$ART_DIR/Rocket.Chat-linux-amd64.tar.gz"
tar -tzf "$ART_DIR/Rocket.Chat-linux-amd64.tar.gz" > "$LOG_DIR/smoke-release-list.log"
grep -q 'bundle/main.js' "$LOG_DIR/smoke-release-list.log" || die "release tar.gz 缺少 bundle/main.js"
grep -q 'bundle/apps/meteor/dist/server/start.js' "$LOG_DIR/smoke-release-list.log" || die "release tar.gz 缺少服务端构建产物"
log "PASS: Rocket.Chat release tar.gz 校验通过"

cat > "$ART_DIR/BUILD_INFO.txt" <<EOF
name=rocketchat
version=${VER}
ref=${REF}
commit=${COMMIT}
node_version=$(node --version 2>&1)
npm_version=$(npm --version 2>&1)
yarn_version=$(node "$YARN_RELEASE" --version 2>&1)
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
artifact=Rocket.Chat-linux-amd64.tar.gz
EOF
(cd "$ART_DIR" && sha256sum * > SHA256SUMS)
ls -lh "$ART_DIR"
log "PASS: Rocket.Chat 构建打包完成（version=${VER} commit=${COMMIT}）"
