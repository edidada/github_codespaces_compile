#!/usr/bin/env bash
# Open5GS（open5gs/open5gs）Linux x86_64 源码构建脚本。
#
# Open5GS 是 4G EPC / 5G Core 开源实现，包含 AMF/SMF/UPF/PCF/UDM/UDR/AUSF/NRF
# 等网元以及 VoLTE/VoNR 相关能力。脚本按官方文档安装 meson 构建依赖，
# 检出固定 release tag v2.8.0，使用 meson + ninja 编译并运行 unit 测试套件，
# 安装到 /opt/open5gs，校验全部守护进程入口与配置模板，最后打包安装树。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='open5gs'
VERSION="${OPEN5GS_VERSION:-v2.8.0}"
VERSION_NUM="${VERSION#v}"
INSTALL_PREFIX="/opt/open5gs"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/open5gs"
BUILD_DIR="$SRC_DIR/build"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. host ===="
uname -a || true
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
nproc || true
df -h / | sed -n '1,2p' || true

sudo rm -rf "$INSTALL_PREFIX"
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

echo "==== 1. install build dependencies ===="
sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends \
  ca-certificates curl git build-essential pkg-config \
  python3 python3-pip python3-setuptools python3-wheel \
  ninja-build meson cmake flex bison \
  libsctp-dev libgnutls28-dev libgcrypt-dev libssl-dev \
  libmongoc-dev libbson-dev libyaml-dev libnghttp2-dev \
  libmicrohttpd-dev libcurl4-gnutls-dev libtins-dev libtalloc-dev \
  libidn-dev \
  >"$LOG_DIR/apt_install.log" 2>&1 || { tail -n 120 "$LOG_DIR/apt_install.log"; die "apt install failed"; }
log "meson=$(meson --version) ninja=$(ninja --version) gcc=$(gcc -dumpversion)"
for pkg in libsctp-dev libgnutls28-dev libgcrypt-dev libssl-dev libmongoc-dev libbson-dev libyaml-dev libtalloc-dev libidn-dev; do
  log "dep $pkg=$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || echo '?')"
done

echo "==== 2. clone source ===="
git clone --quiet --depth=1 --branch "$VERSION" https://github.com/open5gs/open5gs.git "$SRC_DIR" \
  || die "git clone open5gs $VERSION failed"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "source ready version=$VERSION commit=$COMMIT"
[ -f meson.build ] || die "missing meson.build"
grep -q "version : '${VERSION_NUM}'" meson.build || log "WARN: meson.build project version text differs from ${VERSION_NUM}"

echo "==== 3. configure & build ===="
set +e
meson setup "$BUILD_DIR" --prefix="$INSTALL_PREFIX" --buildtype=release >"$LOG_DIR/meson_setup.log" 2>&1
rc=$?
set -e
tail -n 40 "$LOG_DIR/meson_setup.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 200 "$LOG_DIR/meson_setup.log"
  die "meson setup failed (rc=$rc)"
fi

set +e
ninja -C "$BUILD_DIR" -j"$(nproc)" >"$LOG_DIR/ninja_build.log" 2>&1
rc=$?
set -e
tail -n 20 "$LOG_DIR/ninja_build.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 250 "$LOG_DIR/ninja_build.log"
  die "ninja build failed (rc=$rc)"
fi
log "PASS: build completed"

echo "==== 4. unit tests ===="
set +e
meson test -C "$BUILD_DIR" --suite unit --print-errorlogs >"$LOG_DIR/meson_test_unit.log" 2>&1
rc=$?
set -e
tail -n 80 "$LOG_DIR/meson_test_unit.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 250 "$LOG_DIR/meson_test_unit.log"
  die "Open5GS unit test suite failed (rc=$rc)"
fi
log "PASS: unit test suite passed"

echo "==== 5. install ===="
set +e
sudo ninja -C "$BUILD_DIR" install >"$LOG_DIR/ninja_install.log" 2>&1
rc=$?
set -e
tail -n 30 "$LOG_DIR/ninja_install.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 200 "$LOG_DIR/ninja_install.log"
  die "ninja install failed (rc=$rc)"
fi

EXPECTED_BINS=(
  open5gs-amfd open5gs-ausfd open5gs-bsfd open5gs-hssd open5gs-mmed
  open5gs-nrfd open5gs-nssfd open5gs-pcfd open5gs-pcrfd open5gs-scpd
  open5gs-seppd open5gs-sgwcd open5gs-sgwud open5gs-smfd open5gs-udmd
  open5gs-udrd open5gs-upfd
)
for b in "${EXPECTED_BINS[@]}"; do
  [ -x "$INSTALL_PREFIX/bin/$b" ] || die "missing installed binary: bin/$b"
done
EXPECTED_CONFS=(
  amf.yaml ausf.yaml bsf.yaml hss.yaml mme.yaml nrf.yaml nssf.yaml
  pcf.yaml pcrf.yaml scp.yaml sepp1.yaml sepp2.yaml sgwc.yaml sgwu.yaml
  smf.yaml udm.yaml udr.yaml upf.yaml
)
for c in "${EXPECTED_CONFS[@]}"; do
  [ -f "$INSTALL_PREFIX/etc/open5gs/$c" ] || die "missing installed config: etc/open5gs/$c"
done
find "$INSTALL_PREFIX" -type f | LC_ALL=C sort >"$LOG_DIR/installed_files.txt"
log "installed files: $(wc -l < "$LOG_DIR/installed_files.txt")"

echo "==== 6. smoke version & dynamic links ===="
"$INSTALL_PREFIX/bin/open5gs-amfd" -v >"$LOG_DIR/open5gs_amfd_version.log" 2>&1
cat "$LOG_DIR/open5gs_amfd_version.log" | sed 's/^/  /'
grep -q "Open5GS .*${VERSION_NUM}" "$LOG_DIR/open5gs_amfd_version.log" \
  || die "unexpected open5gs-amfd -v output"
for b in open5gs-smfd open5gs-upfd open5gs-pcfd open5gs-udmd open5gs-nrfd open5gs-ausfd open5gs-udrd; do
  "$INSTALL_PREFIX/bin/$b" -v >"$LOG_DIR/${b}_version.log" 2>&1
  grep -q "Open5GS .*${VERSION_NUM}" "$LOG_DIR/${b}_version.log" \
    || die "unexpected $b -v output"
done
file "$INSTALL_PREFIX/bin/open5gs-amfd" | tee "$LOG_DIR/file_amfd.log"
ldd "$INSTALL_PREFIX/bin/open5gs-amfd" >"$LOG_DIR/ldd_amfd.log" 2>&1 || true
if grep -q 'not found' "$LOG_DIR/ldd_amfd.log"; then
  cat "$LOG_DIR/ldd_amfd.log"
  die "missing shared libraries for open5gs-amfd"
fi
log "PASS: daemon binaries and configs smoke passed"

echo "==== 7. package artifacts ===="
PKG="open5gs-${VERSION_NUM}-linux-x86_64.tar.gz"
tar -C /opt -czf "$ART_DIR/$PKG" open5gs
cp "$LOG_DIR/open5gs_amfd_version.log" "$ART_DIR/version-output.txt"
{
  echo "project=open5gs/open5gs"
  echo "version=${VERSION}"
  echo "commit=${COMMIT}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "prefix=${INSTALL_PREFIX}"
  echo "scope=Open5GS 4G/5G core network functions with VoLTE/VoNR support"
  echo "configs=etc/open5gs/*.yaml etc/freeDiameter/*.conf"
  echo "gcc=$(gcc --version | sed -n '1p')"
  echo "meson=$(meson --version)"
  echo "ninja=$(ninja --version)"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum "$PKG" >SHA256SUMS )
ls -lh "$ART_DIR"
log "PASS: artifacts ready"
