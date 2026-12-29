#!/usr/bin/env bash
# MapLibre GL JS（maplibre/maplibre-gl-js）Linux x86_64 源码构建脚本。
#
# MapLibre GL JS 是 WebGL 矢量瓦片地图渲染引擎（Mapbox GL JS 的 BSD 开源分支）。
# 按上游 release workflow：npm ci（触发 prepare/codegen）后执行
# npm run build-dist，生成开发/生产 ESM bundle、worker、CSS 与类型声明；
# 冒烟校验构建产物与语法，最后打包 dist + 许可证/元数据 tarball。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='maplibre_gl_js'
VERSION="${MAPLIBRE_GL_JS_VERSION:-v6.23.1}"
VERSION_NUM="${VERSION#v}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/maplibre-gl-js"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. host ===="
uname -a || true
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
nproc || true
df -h / | sed -n '1,2p' || true

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"
log "node=$(node --version) npm=$(npm --version)"

echo "==== 1. clone source ===="
git clone --quiet --depth=1 --branch "$VERSION" https://github.com/maplibre/maplibre-gl-js.git "$SRC_DIR" \
  || die "git clone maplibre-gl-js $VERSION failed"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "source ready version=$VERSION commit=$COMMIT"
[ -f package.json ] || die "missing package.json"
[ -f package-lock.json ] || die "missing package-lock.json"
[ -f rolldown.config.ts ] || die "missing rolldown.config.ts"
PKG_VERSION="$(node -p "require('./package.json').version")"
PKG_NAME="$(node -p "require('./package.json').name")"
[ "$PKG_NAME" = 'maplibre-gl' ] || die "unexpected package name: $PKG_NAME"
[ "$PKG_VERSION" = "$VERSION_NUM" ] || die "package version mismatch: $PKG_VERSION vs $VERSION_NUM"
log "package=$PKG_NAME@$PKG_VERSION"

echo "==== 2. npm ci ===="
# 构建不需要浏览器，避免 puppeteer/playwright 下载浏览器
export PUPPETEER_SKIP_DOWNLOAD=1
export PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
set +e
npm ci --no-audit --no-fund >"$LOG_DIR/npm_ci.log" 2>&1
rc=$?
set -e
tail -n 40 "$LOG_DIR/npm_ci.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 250 "$LOG_DIR/npm_ci.log"
  die "npm ci failed (rc=$rc)"
fi
log "PASS: npm ci completed"

echo "==== 3. npm run build-dist ===="
set +e
npm run build-dist >"$LOG_DIR/npm_build.log" 2>&1
rc=$?
set -e
tail -n 60 "$LOG_DIR/npm_build.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 300 "$LOG_DIR/npm_build.log"
  die "npm run build-dist failed (rc=$rc)"
fi
log "PASS: build-dist completed"

echo "==== 4. smoke checks ===="
ls -lh dist | tee "$LOG_DIR/dist_files.log"
find dist -maxdepth 1 -type f -printf '%f %s\n' | LC_ALL=C sort >"$ART_DIR/dist-files.txt"
REQUIRED_DIST=(
  maplibre-gl.mjs
  maplibre-gl-dev.mjs
  maplibre-gl-worker.mjs
  maplibre-gl-worker-dev.mjs
  maplibre-gl.css
  maplibre-gl.d.ts
)
for f in "${REQUIRED_DIST[@]}"; do
  [ -s "dist/$f" ] || die "missing or empty dist/$f"
done
node --check dist/maplibre-gl.mjs || die "syntax check failed: dist/maplibre-gl.mjs"
node --check dist/maplibre-gl-worker.mjs || die "syntax check failed: dist/maplibre-gl-worker.mjs"
grep -q '\.maplibregl' dist/maplibre-gl.css || die "CSS missing .maplibregl rules"
grep -q 'export' dist/maplibre-gl.d.ts || die "type declarations missing exports"
# mjs 文件名/包入口一致性
node -e "const p=require('./package.json'); const fs=require('fs'); for (const f of ['dist/'+p.exports['.'].import.replace('./dist/',''), p.exports['.'].types.replace('./','')]) { if (!fs.existsSync(f)) throw new Error('package export missing: '+f); }"
log "PASS: dist bundles, worker, CSS and typings verified"

echo "==== 5. package artifacts ===="
DIST_NAME="maplibre-gl-js-${VERSION_NUM}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg"
PKG_DIR="$PKG_ROOT/$DIST_NAME"
mkdir -p "$PKG_DIR"
cp -a dist "$PKG_DIR/dist"
cp package.json LICENSE.txt README.md "$PKG_DIR/"
PKG="$ART_DIR/${DIST_NAME}.tar.gz"
tar -C "$PKG_ROOT" -czf "$PKG" "$DIST_NAME"
{
  echo "project=maplibre/maplibre-gl-js"
  echo "version=${VERSION}"
  echo "version_num=${VERSION_NUM}"
  echo "commit=${COMMIT}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "package=${PKG_NAME}@${PKG_VERSION}"
  echo "build_cmd=npm ci && npm run build-dist"
  echo "scope=MapLibre GL JS WebGL vector map engine bundles, worker, CSS and typings"
  echo "node=$(node --version)"
  echo "npm=$(npm --version)"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum "$(basename "$PKG")" >SHA256SUMS )
ls -lh "$ART_DIR"
log "PASS: artifacts ready"
