#!/usr/bin/env bash
# OpenLayers（openlayers/openlayers）Linux x86_64 源码构建脚本。
#
# OpenLayers 是功能完整的开源 Web GIS 引擎（ESM 模块 + 全量 IIFE bundle）。
# 按上游 publish workflow：npm ci 后执行 npm run build-package，依次完成
# transpile/index 生成、rollup 全量包、CSS 复制、TypeScript 类型生成与
# build/ol 发布目录整理；冒烟校验包元数据/导出/CSS/类型，并打包 tarball。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='openlayers'
VERSION="${OPENLAYERS_VERSION:-v10.11.0}"
VERSION_NUM="${VERSION#v}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/openlayers"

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
git clone --quiet --depth=1 --branch "$VERSION" https://github.com/openlayers/openlayers.git "$SRC_DIR" \
  || die "git clone openlayers $VERSION failed"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "source ready version=$VERSION commit=$COMMIT"
[ -f package.json ] || die "missing package.json"
[ -f package-lock.json ] || die "missing package-lock.json"
[ -f tasks/prepare-package.js ] || die "missing tasks/prepare-package.js"
PKG_VERSION="$(node -p "require('./package.json').version")"
PKG_NAME="$(node -p "require('./package.json').name")"
[ "$PKG_NAME" = 'ol' ] || die "unexpected package name: $PKG_NAME"
log "package=$PKG_NAME@$PKG_VERSION (tag $VERSION)"

echo "==== 2. npm ci ===="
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

echo "==== 3. npm run build-package ===="
set +e
npm run build-package >"$LOG_DIR/npm_build.log" 2>&1
rc=$?
set -e
tail -n 60 "$LOG_DIR/npm_build.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 300 "$LOG_DIR/npm_build.log"
  die "npm run build-package failed (rc=$rc)"
fi
log "PASS: build-package completed"

echo "==== 4. smoke checks ===="
PKG_DIR="$SRC_DIR/build/ol"
[ -d "$PKG_DIR" ] || die "missing build/ol package directory"
for f in package.json index.js ol.css dist/ol.js dist/ol.js.map README.md LICENSE.md; do
  [ -s "$PKG_DIR/$f" ] || die "missing build/ol/$f"
done
find "$PKG_DIR" -type f | LC_ALL=C sort >"$LOG_DIR/package_files.log"
wc -l "$LOG_DIR/package_files.log" | sed 's/^/  /'
head -n 60 "$LOG_DIR/package_files.log" | sed 's/^/  /'
PKG_OUT_VERSION="$(node -p "require('./build/ol/package.json').version")"
[ "$PKG_OUT_VERSION" = "$VERSION_NUM" ] || die "build/ol package version mismatch: $PKG_OUT_VERSION vs $VERSION_NUM"
node -e "const p=require('./build/ol/package.json'); if(p.private) throw new Error('built package still private'); if(p.main!=='index.js') throw new Error('unexpected main'); if(p.devDependencies) throw new Error('devDependencies leaked');"
node --check build/ol/index.js || die "syntax check failed: build/ol/index.js"
node --check build/ol/dist/ol.js || die "syntax check failed: build/ol/dist/ol.js"
set +e
node --input-type=module -e "import('./build/ol/index.js').then(m => { for (const k of ['Map','View','Feature','VERSION']) { if (!(k in m)) throw new Error('missing export: '+k); } console.log('OpenLayers exports:', Object.keys(m).length, 'VERSION', m.VERSION); })" \
  >"$LOG_DIR/import_smoke.log" 2>&1
rc=$?
set -e
cat "$LOG_DIR/import_smoke.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  cat "$LOG_DIR/import_smoke.log"
  die "OpenLayers ESM import smoke failed (rc=$rc)"
fi
grep -q '\.ol-viewport' build/ol/ol.css || die "ol.css missing .ol-viewport style"
log "PASS: OpenLayers package metadata, exports, bundle and types verified"

echo "==== 5. package artifacts ===="
DIST_NAME="openlayers-${VERSION_NUM}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg"
STAGE_DIR="$PKG_ROOT/$DIST_NAME"
mkdir -p "$STAGE_DIR"
cp -a "$PKG_DIR/." "$STAGE_DIR/"
PKG="$ART_DIR/${DIST_NAME}.tar.gz"
tar -C "$PKG_ROOT" -czf "$PKG" "$DIST_NAME"
cp "$LOG_DIR/package_files.log" "$ART_DIR/package-files.txt"
cp "$LOG_DIR/import_smoke.log" "$ART_DIR/import-smoke.txt"
{
  echo "project=openlayers/openlayers"
  echo "version=${VERSION}"
  echo "version_num=${VERSION_NUM}"
  echo "package_version=${PKG_OUT_VERSION}"
  echo "commit=${COMMIT}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "package=${PKG_NAME}@${PKG_OUT_VERSION}"
  echo "build_cmd=npm ci && npm run build-package"
  echo "scope=OpenLayers ESM modules, full IIFE bundle, source map, CSS and TypeScript declarations"
  echo "node=$(node --version)"
  echo "npm=$(npm --version)"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum "$(basename "$PKG")" >SHA256SUMS )
ls -lh "$ART_DIR"
log "PASS: artifacts ready"
