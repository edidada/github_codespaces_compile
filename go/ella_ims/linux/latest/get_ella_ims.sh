#!/usr/bin/env bash
# Ella IMS（ellanetworks/ims）Linux x86_64 源码构建脚本。
#
# Ella IMS 是 IMS（P-CSCF/I-CSCF/S-CSCF 等）开源实现，与 Ella Core 5GC 配合
# 提供 VoLTE/VoNR 业务。按上游 binary-build 流程：先 npm ci 构建 ui 前端
# （Node 24），再以 CGO_ENABLED=1 编译 cmd/ims 单体二进制，冒烟校验 -h 输出
# 与动态链接，最后打包发布 tarball。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='ella_ims'
VERSION="${ELLA_IMS_VERSION:-v0.0.4}"
VERSION_NUM="${VERSION#v}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/ims"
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
git clone --quiet --depth=1 --branch "$VERSION" https://github.com/ellanetworks/ims.git "$SRC_DIR" \
  || die "git clone ella ims $VERSION failed"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "source ready version=$VERSION commit=$COMMIT"
[ -f go.mod ] || die "missing go.mod"
[ -f ui/package.json ] || die "missing ui/package.json"
[ -f cmd/ims/main.go ] || die "missing cmd/ims/main.go"
[ -f ims.yaml ] || die "missing ims.yaml"

echo "==== 2. build UI ===="
set +e
npm ci --prefix ui >"$LOG_DIR/npm_ci_ui.log" 2>&1
rc=$?
set -e
tail -n 30 "$LOG_DIR/npm_ci_ui.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 200 "$LOG_DIR/npm_ci_ui.log"
  die "npm ci --prefix ui failed (rc=$rc)"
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
CGO_ENABLED=1 go build -trimpath -o "$BUILD_DIR/ims" \
  -ldflags "-s -w -X github.com/ellanetworks/ims/version.GitCommit=${COMMIT}" \
  ./cmd/ims >"$LOG_DIR/go_build.log" 2>&1
rc=$?
set -e
tail -n 30 "$LOG_DIR/go_build.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 250 "$LOG_DIR/go_build.log"
  die "go build failed (rc=$rc)"
fi
[ -x "$BUILD_DIR/ims" ] || die "missing built ims binary"
log "PASS: ims binary built ($(stat -c '%s' "$BUILD_DIR/ims") bytes)"

echo "==== 4. smoke ===="
file "$BUILD_DIR/ims" | tee "$LOG_DIR/file_ims.log"
ldd "$BUILD_DIR/ims" >"$LOG_DIR/ldd_ims.log" 2>&1 || true
if grep -q 'not found' "$LOG_DIR/ldd_ims.log"; then
  cat "$LOG_DIR/ldd_ims.log"
  die "missing shared libraries for ims"
fi
objdump -T "$BUILD_DIR/ims" | grep -o 'GLIBC_[0-9][0-9.]*' | sort -uV | tail -n 1 | tee "$LOG_DIR/glibc_required.log" || true

set +e
"$BUILD_DIR/ims" -h >"$LOG_DIR/ims_help.log" 2>&1
rc=$?
set -e
head -n 40 "$LOG_DIR/ims_help.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  cat "$LOG_DIR/ims_help.log"
  die "ims -h failed (rc=$rc)"
fi
grep -q -- '-config' "$LOG_DIR/ims_help.log" || die "ims -h output missing -config flag"
log "PASS: ims smoke passed"

echo "==== 5. package artifacts ===="
DIST_NAME="ella-ims-linux-amd64"
DIST_DIR="$WORK_DIR/dist/$DIST_NAME"
mkdir -p "$DIST_DIR"
cp "$BUILD_DIR/ims" "$DIST_DIR/"
chmod +x "$DIST_DIR/ims"
cp LICENSE ims.yaml "$DIST_DIR/"
for f in ims LICENSE ims.yaml; do
  [ -f "$DIST_DIR/$f" ] || die "missing packaged file: $f"
done
PKG="$ART_DIR/${DIST_NAME}.tar.gz"
tar -C "$WORK_DIR/dist" -czf "$PKG" "$DIST_NAME"
cp "$LOG_DIR/ims_help.log" "$ART_DIR/ims-help.txt"
{
  echo "project=ellanetworks/ims"
  echo "version=${VERSION}"
  echo "version_num=${VERSION_NUM}"
  echo "commit=${COMMIT}"
  echo "os=linux"
  echo "arch=x86_64"
  echo "go=$(go version)"
  echo "node=$(node --version)"
  echo "scope=Ella IMS single binary with embedded Web UI"
  echo "gcc=$(gcc --version | sed -n '1p')"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum "${DIST_NAME}.tar.gz" >SHA256SUMS )
ls -lh "$ART_DIR"
log "PASS: artifacts ready"
