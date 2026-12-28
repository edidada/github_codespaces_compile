#!/usr/bin/env bash
# Kamailio（kamailio/kamailio）6.1.6 Linux x86_64 源码构建脚本。
#
# 构建常用标准模块组 + IMS 模块组（KIMS：cdp/cdp_avp/ims_* 等）、MySQL 驱动和 TLS，
# 按官方 Makefile 流程 make cfg -> make all -> make install 安装到 /opt/kamailio。
# 冒烟验证版本输出、IMS 模块文件动态链接及默认配置检查，最后打包安装树。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='kamailio'
VERSION="${KAMAILIO_VERSION:-6.1.6}"
INSTALL_PREFIX="/opt/kamailio"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/kamailio"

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
  ca-certificates curl git build-essential bison flex pkg-config \
  libssl-dev libxml2-dev libmnl-dev libpcre2-dev \
  default-libmysqlclient-dev libcurl4-openssl-dev libsctp-dev \
  libjson-c-dev zlib1g-dev libmicrohttpd-dev \
  >"$LOG_DIR/apt_install.log" 2>&1 || { tail -n 120 "$LOG_DIR/apt_install.log"; die "apt install failed"; }
log "gcc=$(gcc -dumpversion) make=$(make --version | sed -n '1p')"
for pkg in libssl-dev libxml2-dev libmnl-dev libpcre2-dev default-libmysqlclient-dev; do
  log "dep $pkg=$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || echo '?')"
done

echo "==== 2. clone source ===="
git clone --quiet --depth=1 --branch "$VERSION" https://github.com/kamailio/kamailio.git "$SRC_DIR" \
  || die "git clone kamailio $VERSION failed"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "source ready version=$VERSION commit=$COMMIT"
[ -f src/Makefile ] || die "missing src/Makefile"

echo "==== 3. configure module groups & build ===="
export GROUP_INCLUDE="kstandard kims kmysql ktls"
set +e
make cfg prefix="$INSTALL_PREFIX" group_include="$GROUP_INCLUDE" >"$LOG_DIR/make_cfg.log" 2>&1
rc=$?
set -e
tail -n 60 "$LOG_DIR/make_cfg.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 200 "$LOG_DIR/make_cfg.log"
  die "make cfg failed (rc=$rc)"
fi
[ -f src/modules.lst ] || die "missing src/modules.lst after make cfg"
grep -q 'ims_auth' src/modules.lst || { sed -n '1,120p' src/modules.lst; die "IMS modules missing from modules.lst"; }

set +e
make -j"$(nproc)" all prefix="$INSTALL_PREFIX" >"$LOG_DIR/make_all.log" 2>&1
rc=$?
set -e
tail -n 30 "$LOG_DIR/make_all.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 300 "$LOG_DIR/make_all.log"
  die "make all failed (rc=$rc)"
fi
log "PASS: build completed"

echo "==== 4. install ===="
set +e
sudo make install prefix="$INSTALL_PREFIX" >"$LOG_DIR/make_install.log" 2>&1
rc=$?
set -e
tail -n 30 "$LOG_DIR/make_install.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 250 "$LOG_DIR/make_install.log"
  die "make install failed (rc=$rc)"
fi

[ -x "$INSTALL_PREFIX/sbin/kamailio" ] || die "missing installed sbin/kamailio"
[ -f "$INSTALL_PREFIX/etc/kamailio/kamailio.cfg" ] || die "missing installed etc/kamailio/kamailio.cfg"
IMS_AUTH_PATH="$(find "$INSTALL_PREFIX" -type f -name 'ims_auth.so' | sed -n '1p')"
[ -n "$IMS_AUTH_PATH" ] || die "missing installed IMS module: ims_auth.so"
MOD_DIR="$(dirname "$IMS_AUTH_PATH")"
log "modules dir: $MOD_DIR"

IMS_MODULE_FILES=(
  cdp.so cdp_avp.so ims_dialog.so ims_auth.so ims_isc.so ims_icscf.so
  ims_qos.so ims_qos_npn.so ims_registrar_pcscf.so ims_registrar_scscf.so
  ims_usrloc_pcscf.so ims_usrloc_scscf.so ims_charging.so ims_ocs.so
  ims_diameter_server.so ims_ipsec_pcscf.so
)
for m in "${IMS_MODULE_FILES[@]}"; do
  [ -f "$MOD_DIR/$m" ] || die "missing IMS module: $m"
done
for m in db_mysql.so tls.so tm.so rr.so sl.so registrar.so usrloc.so; do
  [ -f "$MOD_DIR/$m" ] || die "missing required module: $m"
done
find "$INSTALL_PREFIX" -type f | LC_ALL=C sort >"$LOG_DIR/installed_files.txt"
log "installed files: $(wc -l < "$LOG_DIR/installed_files.txt")"

echo "==== 5. smoke ===="
for m in "${IMS_MODULE_FILES[@]}" db_mysql.so tls.so tm.so rr.so sl.so; do
  ldd "$MOD_DIR/$m" >"$LOG_DIR/ldd_${m}.log" 2>&1 || true
  if grep -q 'not found' "$LOG_DIR/ldd_${m}.log"; then
    cat "$LOG_DIR/ldd_${m}.log"
    die "missing shared library for module $m"
  fi
done
file "$MOD_DIR/ims_auth.so" | tee "$LOG_DIR/file_ims_auth.log"

"$INSTALL_PREFIX/sbin/kamailio" -v >"$LOG_DIR/kamailio_version.log" 2>&1
cat "$LOG_DIR/kamailio_version.log" | sed -n '1,20p' | sed 's/^/  /'
grep -q "version: kamailio .*${VERSION}" "$LOG_DIR/kamailio_version.log" \
  || die "unexpected kamailio -v output"

set +e
sudo "$INSTALL_PREFIX/sbin/kamailio" -c -L "$MOD_DIR" -f "$INSTALL_PREFIX/etc/kamailio/kamailio.cfg" \
  >"$LOG_DIR/kamailio_cfgcheck.log" 2>&1
rc=$?
set -e
tail -n 40 "$LOG_DIR/kamailio_cfgcheck.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ] || ! grep -q 'config file ok' "$LOG_DIR/kamailio_cfgcheck.log"; then
  tail -n 160 "$LOG_DIR/kamailio_cfgcheck.log"
  die "kamailio config check failed (rc=$rc)"
fi
log "PASS: kamailio version, IMS modules and config check passed"

echo "==== 6. package artifacts ===="
PKG="kamailio-${VERSION}-linux-x86_64.tar.gz"
tar -C /opt -czf "$ART_DIR/$PKG" kamailio
cp "$LOG_DIR/kamailio_version.log" "$ART_DIR/version-output.txt"
{
  echo "project=kamailio/kamailio"
  echo "version=${VERSION}"
  echo "commit=${COMMIT}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "prefix=${INSTALL_PREFIX}"
  echo "module_groups=${GROUP_INCLUDE}"
  echo "ims_modules=${IMS_MODULE_FILES[*]}"
  echo "scope=Kamailio SIP server with IMS/Diameter modules, MySQL driver and TLS"
  echo "gcc=$(gcc --version | sed -n '1p')"
  echo "make=$(make --version | sed -n '1p')"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum "$PKG" >SHA256SUMS )
ls -lh "$ART_DIR"
log "PASS: artifacts ready"
