#!/usr/bin/env bash
# AntV L7（antvis/L7）v3 Linux x86_64 源码构建脚本。
#
# AntV L7 是大规模 WebGL/WebGPU 地理空间数据可视化引擎。
# 按上游 build workflow：npm install --legacy-peer-deps 后执行 npm run build，
# 由 tsup 生成 ESM/CJS/类型声明，vite.umd.mjs 生成 5 个 UMD 浏览器包，
# 最后由 limit-size 校验包体；冒烟校验产物后打包 dist + 元数据 tarball。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='antv_l7'
VERSION="${ANTV_L7_VERSION:-v3.0.1}"
VERSION_NUM="${VERSION#v}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/L7"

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
git clone --quiet --depth=1 --branch "$VERSION" https://github.com/antvis/L7.git "$SRC_DIR" \
  || die "git clone antvis/L7 $VERSION failed"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "source ready version=$VERSION commit=$COMMIT"
[ -f package.json ] || die "missing package.json"
[ -f tsup.config.ts ] || die "missing tsup.config.ts"
[ -f vite.umd.mjs ] || die "missing vite.umd.mjs"
PKG_VERSION="$(node -p "require('./package.json').version")"
PKG_NAME="$(node -p "require('./package.json').name")"
[ "$PKG_NAME" = '@antv/l7' ] || die "unexpected package name: $PKG_NAME"
[ "$PKG_VERSION" = "$VERSION_NUM" ] || die "package version mismatch: $PKG_VERSION vs $VERSION_NUM"
log "package=$PKG_NAME@$PKG_VERSION"

echo "==== 2. npm install ===="
export PUPPETEER_SKIP_DOWNLOAD=1
export PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
set +e
npm install --legacy-peer-deps --no-audit --no-fund >"$LOG_DIR/npm_install.log" 2>&1
rc=$?
set -e
tail -n 40 "$LOG_DIR/npm_install.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 300 "$LOG_DIR/npm_install.log"
  die "npm install failed (rc=$rc)"
fi
log "PASS: npm install completed"

echo "==== 3. npm run build ===="
set +e
npm run build >"$LOG_DIR/npm_build.log" 2>&1
rc=$?
set -e
tail -n 80 "$LOG_DIR/npm_build.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 300 "$LOG_DIR/npm_build.log"
  die "npm run build failed (rc=$rc)"
fi
log "PASS: build completed"

echo "==== 4. smoke checks ===="
ls -lh dist | tee "$LOG_DIR/dist_files.log"
find dist -type f -printf '%P %s\n' | LC_ALL=C sort >"$ART_DIR/dist-files.txt"
REQUIRED_DIST=(
  index.js
  index.cjs
  index.d.ts
  index.d.cts
  analysis/index.js
  analysis/index.cjs
  analysis/index.d.ts
  webmcp/index.js
  webmcp/index.cjs
  webmcp/index.d.ts
  loader/cog.js
  loader/cog.cjs
  loader/cog.d.ts
  loader/model.js
  loader/model.cjs
  loader/model.d.ts
  loader/point-cloud.js
  loader/point-cloud.cjs
  loader/point-cloud.d.ts
  l7.min.js
  l7-analysis.min.js
  l7-loaders-cog.min.js
  l7-loaders-model.min.js
  l7-loaders-point-cloud.min.js
)
for f in "${REQUIRED_DIST[@]}"; do
  [ -s "dist/$f" ] || die "missing or empty dist/$f"
done
for f in index.js index.cjs analysis/index.js analysis/index.cjs loader/cog.js loader/model.js loader/point-cloud.js; do
  node --check "dist/$f" || die "syntax check failed: dist/$f"
done
grep -q 'export' dist/index.js || die "dist/index.js missing ESM exports"
grep -q 'exports' dist/index.cjs || die "dist/index.cjs missing CJS exports"
grep -q 'L7' dist/l7.min.js || die "dist/l7.min.js missing L7 global bundle marker"
grep -q '@antv/l7' dist/l7-analysis.min.js || grep -q 'L7Analysis' dist/l7-analysis.min.js || die "UMD analysis bundle marker not found"
# 校验 UMD 包体是自包含脚本且非空（不含 Node ESM import 语句）
if grep -qE '^import ' dist/l7.min.js; then
  die "dist/l7.min.js unexpectedly contains ESM import"
fi
UMD_TOTAL="$(wc -c dist/l7*.min.js dist/l7-loaders*.min.js 2>/dev/null | tail -n 1 | awk '{print $1}')"
[ "${UMD_TOTAL:-0}" -gt 1000000 ] || die "UMD bundle total unexpectedly small: ${UMD_TOTAL:-0}"
log "PASS: L7 ESM/CJS bundles, declarations and UMD bundles verified"

echo "==== 5. package artifacts ===="
DIST_NAME="antv-l7-${VERSION_NUM}-linux-x64"
PKG_ROOT="$WORK_DIR/pkg"
PKG_DIR="$PKG_ROOT/$DIST_NAME"
mkdir -p "$PKG_DIR"
cp -a dist "$PKG_DIR/dist"
cp -a src "$PKG_DIR/src"
cp package.json LICENSE.md README.md README.zh-CN.md "$PKG_DIR/"
PKG="$ART_DIR/${DIST_NAME}.tar.gz"
tar -C "$PKG_ROOT" -czf "$PKG" "$DIST_NAME"
{
  echo "project=antvis/L7"
  echo "version=${VERSION}"
  echo "version_num=${VERSION_NUM}"
  echo "commit=${COMMIT}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "package=${PKG_NAME}@${PKG_VERSION}"
  echo "build_cmd=npm install --legacy-peer-deps && npm run build"
  echo "scope=AntV L7 ESM/CJS modules, TypeScript declarations and UMD browser bundles"
  echo "node=$(node --version)"
  echo "npm=$(npm --version)"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum "$(basename "$PKG")" >SHA256SUMS )
ls -lh "$ART_DIR"
log "PASS: artifacts ready"
