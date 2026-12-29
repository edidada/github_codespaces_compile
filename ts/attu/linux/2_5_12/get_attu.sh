#!/usr/bin/env bash
# Attu（zilliztech/attu）v2.5.12 Linux x86_64 构建脚本。
#
# Attu 是 Milvus 的 Web 管理界面，v2.5.12 是上游最后一个 Apache-2.0 开源版本
# （v2.6.0 起仓库仅保留部署文档与闭源发布物，不再提供源码）。
# 按上游 Dockerfile / release workflow：
#   - client（React + Vite）：yarn install && yarn build -> client/build
#   - server（Node + TypeScript/Express）：yarn install && yarn build -> server/dist
# 随后按 Docker 运行布局组装 dist + build + 生产依赖 node_modules，
# 启动服务冒烟检查 /api/v1/healthy、首页与 SPA 回退路由，最后打包 tarball。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='attu'
VERSION="${ATTU_VERSION:-v2.5.12}"
VERSION_NUM="${VERSION#v}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/attu"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run_logged() {
  local desc="$1"
  local logfile="$2"
  shift 2
  set +e
  "$@" >"$logfile" 2>&1
  local rc=$?
  set -e
  tail -n 50 "$logfile" | sed 's/^/  /'
  if [ "$rc" -ne 0 ]; then
    tail -n 250 "$logfile"
    die "$desc failed (rc=$rc)"
  fi
  log "PASS: $desc"
}

echo "==== 0. host ===="
uname -a || true
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
nproc || true
df -h / | sed -n '1,2p' || true

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

if [ "$(yarn --version 2>/dev/null || true)" != '1.22.22' ]; then
  npm install -g yarn@1.22.22 >"$LOG_DIR/yarn_setup.log" 2>&1 || true
fi
YARN_VER="$(yarn --version)"
log "node=$(node --version) npm=$(npm --version) yarn=$YARN_VER"
case "$YARN_VER" in
  1.*) ;;
  *) die "yarn 1.x required, got $YARN_VER" ;;
esac

echo "==== 1. clone source ===="
git clone --quiet --depth=1 --branch "$VERSION" https://github.com/zilliztech/attu.git "$SRC_DIR" \
  || die "git clone zilliztech/attu $VERSION failed"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "source ready version=$VERSION commit=$COMMIT"
[ -f Dockerfile ] || die "missing Dockerfile"
[ -f client/package.json ] || die "missing client/package.json"
[ -f server/package.json ] || die "missing server/package.json"
[ -f server/tsconfig.json ] || die "missing server/tsconfig.json"
SERVER_PKG_VERSION="$(node -p "require('./server/package.json').version")"
[ "$SERVER_PKG_VERSION" = "$VERSION_NUM" ] || die "server package version mismatch: $SERVER_PKG_VERSION vs $VERSION_NUM"
log "package=attu@$SERVER_PKG_VERSION"

export PUPPETEER_SKIP_DOWNLOAD=1
export PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
export ELECTRON_SKIP_BINARY_DOWNLOAD=1
export HUSKY=0

echo "==== 2. build client ===="
cd "$SRC_DIR/client"
run_logged "client yarn install" "$LOG_DIR/client_yarn_install.log" \
  yarn install --frozen-lockfile --network-timeout 1000000 --non-interactive
run_logged "client yarn build" "$LOG_DIR/client_yarn_build.log" \
  yarn build
[ -s build/index.html ] || die "missing client/build/index.html"
[ -s build/env-config.js ] || die "missing client/build/env-config.js"
CLIENT_JS_COUNT="$(find build -type f -name '*.js' | wc -l)"
[ "$CLIENT_JS_COUNT" -ge 1 ] || die "client build has no JS bundles"
find build -type f -printf '%P %s\n' | LC_ALL=C sort >"$ART_DIR/client-build-files.txt"
log "client build files=$(wc -l <"$ART_DIR/client-build-files.txt") js=$CLIENT_JS_COUNT"

echo "==== 3. build server ===="
cd "$SRC_DIR/server"
run_logged "server yarn install" "$LOG_DIR/server_yarn_install.log" \
  yarn install --frozen-lockfile --network-timeout 1000000 --non-interactive
run_logged "server yarn build" "$LOG_DIR/server_yarn_build.log" \
  yarn build
SERVER_ENTRY="$(find dist -type f -name 'app.js' | LC_ALL=C sort | head -n 1)"
[ -n "$SERVER_ENTRY" ] || { find dist -maxdepth 4 -type f | sed -n '1,80p'; die "server build produced no app.js"; }
SERVER_JS_COUNT="$(find dist -type f -name '*.js' | wc -l)"
[ "$SERVER_JS_COUNT" -ge 10 ] || die "server dist has too few JS files: $SERVER_JS_COUNT"
find dist -type f -printf '%P %s\n' | LC_ALL=C sort >"$ART_DIR/server-dist-files.txt"
log "server entry=$SERVER_ENTRY js_files=$SERVER_JS_COUNT"

echo "==== 4. assemble runtime layout ===="
STAGE_NAME="attu-${VERSION_NUM}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg"
APP_DIR="$PKG_ROOT/$STAGE_NAME"
mkdir -p "$PKG_ROOT" "$APP_DIR/dist" "$APP_DIR/build"
cp -a "$SRC_DIR/server/dist/." "$APP_DIR/dist/"
cp -a "$SRC_DIR/client/build/." "$APP_DIR/build/"
# app.ts 的 SPA 回退路径为 path.join(__dirname, '../build/index.html')：
# 若编译入口在 dist/src/app.js，则需同时提供 dist/build。
case "$SERVER_ENTRY" in
  dist/src/*)
    mkdir -p "$APP_DIR/dist/build"
    cp -a "$SRC_DIR/client/build/." "$APP_DIR/dist/build/"
    ;;
esac
cp "$SRC_DIR/server/package.json" "$SRC_DIR/server/yarn.lock" "$APP_DIR/"
# 统一 start:prod 与检测到的实际入口，并生成可执行启动脚本
node -e "
const fs = require('fs');
const file = process.argv[1];
const entry = process.argv[2];
const pkg = JSON.parse(fs.readFileSync(file, 'utf8'));
pkg.scripts = pkg.scripts || {};
pkg.scripts['start:prod'] = 'node ' + entry;
fs.writeFileSync(file, JSON.stringify(pkg, null, 2) + '\n');
" "$APP_DIR/package.json" "$SERVER_ENTRY"
{
  echo '#!/usr/bin/env bash'
  echo 'set -euo pipefail'
  echo 'cd "$(dirname "$0")"'
  echo "exec node ${SERVER_ENTRY} \"\$@\""
} >"$APP_DIR/start.sh"
chmod +x "$APP_DIR/start.sh"

cd "$APP_DIR"
run_logged "production yarn install" "$LOG_DIR/server_yarn_prod_install.log" \
  yarn install --production --frozen-lockfile --network-timeout 1000000 --non-interactive
[ -d node_modules/express ] || die "production node_modules missing express"
[ -d node_modules/@zilliz/milvus2-sdk-node ] || die "production node_modules missing milvus sdk"

echo "==== 5. smoke test server ===="
SMOKE_PORT=18480
SERVER_PID=''
cleanup() {
  if [ -n "${SERVER_PID:-}" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
}
trap cleanup EXIT
(
  cd "$APP_DIR"
  SERVER_PORT="$SMOKE_PORT" PORT="$SMOKE_PORT" MILVUS_URL="127.0.0.1:19530" \
    node "$SERVER_ENTRY" >"$LOG_DIR/server_smoke.log" 2>&1 &
  echo $! >"$LOG_DIR/server_smoke.pid"
)
SERVER_PID="$(cat "$LOG_DIR/server_smoke.pid")"
HEALTH_OK=0
for _ in $(seq 1 40); do
  if curl --max-time 3 -fsS "http://127.0.0.1:${SMOKE_PORT}/api/v1/healthy" >"$LOG_DIR/health.json" 2>/dev/null; then
    HEALTH_OK=1
    break
  fi
  if ! kill -0 "$SERVER_PID" 2>/dev/null; then
    break
  fi
  sleep 1
done
if [ "$HEALTH_OK" -ne 1 ]; then
  sed -n '1,200p' "$LOG_DIR/server_smoke.log" || true
  die "server did not answer /api/v1/healthy"
fi
cat "$LOG_DIR/health.json" | sed 's/^/  health: /'
grep -q '200' "$LOG_DIR/health.json" || die "unexpected health response"

curl --max-time 5 -fsS "http://127.0.0.1:${SMOKE_PORT}/" -o "$LOG_DIR/index.html" \
  || die "GET / failed"
grep -q 'id="root"' "$LOG_DIR/index.html" || die "index.html missing React root"
if ! grep -q 'assets/' "$LOG_DIR/index.html"; then
  die "index.html does not reference built assets"
fi
curl --max-time 5 -fsS "http://127.0.0.1:${SMOKE_PORT}/collections" -o "$LOG_DIR/spa.html" \
  || die "GET /collections SPA fallback failed"
grep -q 'id="root"' "$LOG_DIR/spa.html" || die "SPA fallback did not return index.html"
sleep 1
if ! kill -0 "$SERVER_PID" 2>/dev/null; then
  sed -n '1,200p' "$LOG_DIR/server_smoke.log" || true
  die "server exited during smoke test"
fi
cleanup
SERVER_PID=''
cp "$LOG_DIR/health.json" "$ART_DIR/health-smoke.json"
cp "$LOG_DIR/index.html" "$ART_DIR/index-smoke.html"
cp "$LOG_DIR/spa.html" "$ART_DIR/spa-smoke.html"
log "PASS: server health, static client and SPA fallback verified"

echo "==== 6. package artifacts ===="
DIST_NAME="attu-${VERSION_NUM}-linux-x64"
PKG="$ART_DIR/${DIST_NAME}.tar.gz"
tar -C "$PKG_ROOT" -czf "$PKG" "$STAGE_NAME"
{
  echo "project=zilliztech/attu"
  echo "version=${VERSION}"
  echo "version_num=${VERSION_NUM}"
  echo "commit=${COMMIT}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "package=attu@${SERVER_PKG_VERSION}"
  echo "server_entry=${SERVER_ENTRY}"
  echo "build_cmd=client: yarn install && yarn build; server: yarn install && yarn build"
  echo "scope=Attu web client, Express server dist and production node_modules (official Docker runtime layout)"
  echo "license=Apache-2.0 (last open-source release; v2.6.0+ is proprietary)"
  echo "node=$(node --version)"
  echo "yarn=$(yarn --version)"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum "$(basename "$PKG")" >SHA256SUMS )
ls -lh "$ART_DIR"
du -sh "$APP_DIR" | sed 's/^/  /' || true
log "PASS: artifacts ready"
