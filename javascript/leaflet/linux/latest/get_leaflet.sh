#!/usr/bin/env bash
# Leaflet（Leaflet/Leaflet）Linux x86_64 源码构建脚本。
#
# Leaflet 是移动端友好的开源交互式地图库（当前主线 2.x 使用 rolldown 打包）。
# 按上游 CI：npm ci 后执行 npm run build（rolldown 生成 ESM/IIFE 包与 CSS，
# tsc 生成类型声明），并运行上游 spec/ssr.js、spec/tree_shaking.js、
# spec/dist.js 冒烟校验；最后打包 dist + 元数据 tarball。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='leaflet'
VERSION="${LEAFLET_VERSION:-v2.0.0-beta.6}"
VERSION_NUM="${VERSION#v}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/leaflet"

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
git clone --quiet --depth=1 --branch "$VERSION" https://github.com/Leaflet/Leaflet.git "$SRC_DIR" \
  || die "git clone Leaflet $VERSION failed"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "source ready version=$VERSION commit=$COMMIT"
[ -f package.json ] || die "missing package.json"
[ -f package-lock.json ] || die "missing package-lock.json"
[ -f build/rolldown-config.js ] || die "missing build/rolldown-config.js"
PKG_VERSION="$(node -p "require('./package.json').version")"
PKG_NAME="$(node -p "require('./package.json').name")"
[ "$PKG_NAME" = 'leaflet' ] || die "unexpected package name: $PKG_NAME"
[ "$PKG_VERSION" = "$VERSION_NUM" ] || die "package version mismatch: $PKG_VERSION vs $VERSION_NUM"
log "package=$PKG_NAME@$PKG_VERSION"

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

echo "==== 3. npm run build ===="
set +e
npm run build >"$LOG_DIR/npm_build.log" 2>&1
rc=$?
set -e
tail -n 60 "$LOG_DIR/npm_build.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 300 "$LOG_DIR/npm_build.log"
  die "npm run build failed (rc=$rc)"
fi
log "PASS: build completed"

echo "==== 4. smoke checks ===="
ls -lh dist | tee "$LOG_DIR/dist_files.log"
find dist -type f -printf '%P %s\n' | LC_ALL=C sort >"$ART_DIR/dist-files.txt"
REQUIRED_DIST=(
  leaflet.js
  leaflet.js.map
  leaflet-global.js
  leaflet-global.js.map
  leaflet.css
)
for f in "${REQUIRED_DIST[@]}"; do
  [ -s "dist/$f" ] || die "missing or empty dist/$f"
done
[ -s "dist/types/Leaflet.d.ts" ] || die "missing or empty dist/types/Leaflet.d.ts"
[ "$(find dist/types -name '*.d.ts' | wc -l)" -gt 10 ] || die "too few generated declaration files"
node --check dist/leaflet.js || die "syntax check failed: dist/leaflet.js"
node --check dist/leaflet-global.js || die "syntax check failed: dist/leaflet-global.js"
grep -q '\.leaflet-container' dist/leaflet.css || die "leaflet.css missing .leaflet-container style"
for spec in spec/ssr.js spec/tree_shaking.js spec/dist.js; do
  log "running upstream smoke: $spec"
  set +e
  node "./$spec" >"$LOG_DIR/$(basename "$spec").log" 2>&1
  rc=$?
  set -e
  sed 's/^/  /' "$LOG_DIR/$(basename "$spec").log"
  if [ "$rc" -ne 0 ]; then
    cat "$LOG_DIR/$(basename "$spec").log"
    die "upstream smoke failed: $spec (rc=$rc)"
  fi
done
cp "$LOG_DIR/ssr.js.log" "$ART_DIR/ssr-smoke.txt"
cp "$LOG_DIR/tree_shaking.js.log" "$ART_DIR/tree-shaking-smoke.txt"
cp "$LOG_DIR/dist.js.log" "$ART_DIR/dist-smoke.txt"
log "PASS: Leaflet bundles, CSS, typings and upstream smoke checks verified"

echo "==== 5. package artifacts ===="
DIST_NAME="leaflet-${VERSION_NUM}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg"
PKG_DIR="$PKG_ROOT/$DIST_NAME"
mkdir -p "$PKG_DIR"
cp -a dist "$PKG_DIR/dist"
cp package.json LICENSE README.md CHANGELOG.md MIGRATION.md "$PKG_DIR/"
PKG="$ART_DIR/${DIST_NAME}.tar.gz"
tar -C "$PKG_ROOT" -czf "$PKG" "$DIST_NAME"
{
  echo "project=Leaflet/Leaflet"
  echo "version=${VERSION}"
  echo "version_num=${VERSION_NUM}"
  echo "commit=${COMMIT}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "package=${PKG_NAME}@${PKG_VERSION}"
  echo "build_cmd=npm ci && npm run build"
  echo "scope=Leaflet ESM/IIFE bundles, CSS, source maps and TypeScript declarations"
  echo "node=$(node --version)"
  echo "npm=$(npm --version)"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum "$(basename "$PKG")" >SHA256SUMS )
ls -lh "$ART_DIR"
log "PASS: artifacts ready"
