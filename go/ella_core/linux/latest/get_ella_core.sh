#!/usr/bin/env bash
# Ella Core（ellanetworks/core）Linux x86_64 源码构建脚本。
#
# Ella Core 是 5G 核心网（5GC）开源实现，内置 Web UI（Go embed）并提供
# NRF/AMF/SMF/UPF/AUSF/UDM/UDR/PCF 等核心网元，支持 VoNR/IMS 场景。
# 按上游 binary-build 流程：先构建 ui 前端（Node 24），再以 CGO_ENABLED=1
# 编译 cmd/core 单体二进制，冒烟校验 -h 输出与动态链接，最后打包发布 tarball。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='ella_core'
VERSION="${ELLA_CORE_VERSION:-v1.25.0}"
VERSION_NUM="${VERSION#v}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/core"
BUILD_DIR="$WORK_DIR/bin"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. host ===="
uname -a || true
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
nproc || true
df -h / | sed -n '1,2p' || true

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$BUILD_DIR"
log "go=$(go version)"
log "node=$(node --version) npm=$(npm --version) gcc=$(gcc -dumpversion)"

echo "==== 1. clone source ===="
git clone --quiet --depth=1 --branch "$VERSION" https://github.com/ellanetworks/core.git "$SRC_DIR" \
  || die "git clone ella core $VERSION failed"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "source ready version=$VERSION commit=$COMMIT"
[ -f go.mod ] || die "missing go.mod"
[ -f ui/package.json ] || die "missing ui/package.json"
[ -f cmd/core/main.go ] || die "missing cmd/core/main.go"

echo "==== 2. build UI ===="
set +e
npm install --prefix ui >"$LOG_DIR/npm_install_ui.log" 2>&1
rc=$?
set -e
tail -n 30 "$LOG_DIR/npm_install_ui.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 200 "$LOG_DIR/npm_install_ui.log"
  die "npm install --prefix ui failed (rc=$rc)"
fi

set +e
npm run build --prefix ui >"$LOG_DIR/npm_build_ui.log" 2>&1
rc=$?
set -e
tail -n 30 "$LOG_DIR/npm_build_ui.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 200 "$LOG_DIR/npm_build_ui.log"
  die "npm run build --prefix ui failed (rc=$rc)"
fi
log "PASS: UI build completed"

echo "==== 3. build Go binary ===="
set +e
CGO_ENABLED=1 go build -trimpath -o "$BUILD_DIR/core" \
  -ldflags "-s -w -X github.com/ellanetworks/core/version.GitCommit=${COMMIT}" \
  ./cmd/core >"$LOG_DIR/go_build.log" 2>&1
rc=$?
set -e
tail -n 30 "$LOG_DIR/go_build.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 250 "$LOG_DIR/go_build.log"
  die "go build failed (rc=$rc)"
fi
[ -x "$BUILD_DIR/core" ] || die "missing built core binary"
log "PASS: core binary built ($(stat -c '%s' "$BUILD_DIR/core") bytes)"

echo "==== 4. smoke ===="
file "$BUILD_DIR/core" | tee "$LOG_DIR/file_core.log"
ldd "$BUILD_DIR/core" >"$LOG_DIR/ldd_core.log" 2>&1 || true
if grep -q 'not found' "$LOG_DIR/ldd_core.log"; then
  cat "$LOG_DIR/ldd_core.log"
  die "missing shared libraries for core"
fi
objdump -T "$BUILD_DIR/core" | grep -o 'GLIBC_[0-9][0-9.]*' | sort -uV | tail -n 1 | tee "$LOG_DIR/glibc_required.log" || true

set +e
"$BUILD_DIR/core" -h >"$LOG_DIR/core_help.log" 2>&1
rc=$?
set -e
head -n 40 "$LOG_DIR/core_help.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  cat "$LOG_DIR/core_help.log"
  die "core -h failed (rc=$rc)"
fi
grep -q -- '-config' "$LOG_DIR/core_help.log" || die "core -h output missing -config flag"
log "PASS: core smoke passed"

echo "==== 5. package artifacts ===="
DIST_NAME="ella-core-linux-amd64"
DIST_DIR="$WORK_DIR/dist/$DIST_NAME"
mkdir -p "$DIST_DIR"
cp "$BUILD_DIR/core" "$DIST_DIR/"
chmod +x "$DIST_DIR/core"
cp LICENSE NOTICE "$DIST_DIR/"
cp -r LICENSES "$DIST_DIR/"
cp config/core.yaml "$DIST_DIR/core.yaml"
for f in core LICENSE NOTICE core.yaml; do
  [ -f "$DIST_DIR/$f" ] || die "missing packaged file: $f"
done
[ -d "$DIST_DIR/LICENSES" ] || die "missing packaged directory: LICENSES"
PKG="$ART_DIR/${DIST_NAME}.tar.gz"
tar -C "$WORK_DIR/dist" -czf "$PKG" "$DIST_NAME"
cp "$LOG_DIR/core_help.log" "$ART_DIR/core-help.txt"
{
  echo "project=ellanetworks/core"
  echo "version=${VERSION}"
  echo "version_num=${VERSION_NUM}"
  echo "commit=${COMMIT}"
  echo "os=linux"
  echo "arch=x86_64"
  echo "go=$(go version)"
  echo "node=$(node --version)"
  echo "scope=Ella Core 5GC single binary with embedded Web UI"
  echo "gcc=$(gcc --version | sed -n '1p')"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum "${DIST_NAME}.tar.gz" >SHA256SUMS )
ls -lh "$ART_DIR"
log "PASS: artifacts ready"
