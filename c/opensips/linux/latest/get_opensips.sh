#!/usr/bin/env bash
# OpenSIPS（OpenSIPS/opensips）3.6.9 Linux x86_64 源码构建脚本。
#
# 3.6 分支与上游 OpenSIPS IMS CE（opensips-ims-ce，Docker 镜像使用 3.6）匹配。
# 构建 IMS CE 所需模块：aaa_diameter / aka_av_diameter / proto_ipsec /
# auth_aka / rtpengine / presence_reginfo / pua_reginfo / httpd / xml / db_mysql /
# json 等，安装到 /opt/opensips，并附带上游 opensips-ims-ce 的 PCSCF/ICSCF/SCSCF
# 配置。冒烟验证 opensips -V、全部模块动态链接与默认配置检查。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='opensips'
VERSION="${OPENSIPS_VERSION:-3.6.9}"
IMS_CE_REF="${OPENSIPS_IMS_CE_REF:-main}"
INSTALL_PREFIX="/opt/opensips"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/opensips"
IMS_CE_DIR="$WORK_DIR/opensips-ims-ce"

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
  libssl-dev libxml2-dev libmnl-dev libpcre2-dev libmicrohttpd-dev \
  default-libmysqlclient-dev libjson-c-dev libfreediameter-dev \
  zlib1g-dev \
  >"$LOG_DIR/apt_install.log" 2>&1 || { tail -n 150 "$LOG_DIR/apt_install.log"; die "apt install failed"; }
log "gcc=$(gcc -dumpversion) make=$(make --version | sed -n '1p')"
for pkg in libssl-dev libxml2-dev libmnl-dev libpcre2-dev libmicrohttpd-dev default-libmysqlclient-dev libjson-c-dev libfreediameter-dev; do
  log "dep $pkg=$(dpkg-query -W -f='${Version}' "$pkg" 2>/dev/null || echo '?')"
done

echo "==== 2. clone sources ===="
git clone --quiet --depth=1 --branch "$VERSION" https://github.com/OpenSIPS/opensips.git "$SRC_DIR" \
  || die "git clone opensips $VERSION failed"
git clone --quiet --depth=1 --branch "$IMS_CE_REF" https://github.com/OpenSIPS/opensips-ims-ce.git "$IMS_CE_DIR" \
  || die "git clone opensips-ims-ce $IMS_CE_REF failed"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
IMS_CE_COMMIT="$(git -C "$IMS_CE_DIR" rev-parse HEAD)"
log "opensips source ready version=$VERSION commit=$COMMIT"
log "opensips-ims-ce ready ref=$IMS_CE_REF commit=$IMS_CE_COMMIT"
[ -f Makefile ] || die "missing OpenSIPS Makefile"

echo "==== 3. build selected modules ===="
# proto_udp / proto_tcp / event_route 是编译进 opensips 主程序的内置模块，
# 没有独立 .so 文件；其余为 IMS CE 配置 loadmodule 的外部模块。
BUILD_MODULES=(
  signaling sl tm rr maxfwd nathelper sipmsgops mi_fifo usrloc registrar
  acc dispatcher proto_ipsec dialog db_text aaa_diameter rtpengine json
  presence presence_reginfo pua pua_reginfo httpd auth_aka aka_av_diameter
  dialplan auth xml db_mysql
)
MODULE_ARG="${BUILD_MODULES[*]}"
set +e
make -j"$(nproc)" all prefix="$INSTALL_PREFIX" module="$MODULE_ARG" \
  >"$LOG_DIR/make_all.log" 2>&1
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
sudo make install prefix="$INSTALL_PREFIX" module="$MODULE_ARG" \
  >"$LOG_DIR/make_install.log" 2>&1
rc=$?
set -e
tail -n 30 "$LOG_DIR/make_install.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 250 "$LOG_DIR/make_install.log"
  die "make install failed (rc=$rc)"
fi
# 上游 install-cfg 用 umask 0077 生成示例配置；统一补回可读权限，避免非 root find 报错
sudo chmod -R a+rX "$INSTALL_PREFIX"

[ -x "$INSTALL_PREFIX/sbin/opensips" ] || die "missing installed sbin/opensips"
CFG_CURRENT="$(find "$INSTALL_PREFIX" -type f -name 'opensips.cfg' | sort | sed -n '1p')"
CFG_SAMPLE="$(find "$INSTALL_PREFIX" -type f -name 'opensips.cfg.sample' | sort | sed -n '1p')"
if [ -z "$CFG_CURRENT" ] && [ -n "$CFG_SAMPLE" ]; then
  # 上游 install-cfg 在 skip_cfg_install 为空时可能只留下 .sample，补一份正式配置
  sudo cp "$CFG_SAMPLE" "${CFG_SAMPLE%.sample}"
  CFG_CURRENT="${CFG_SAMPLE%.sample}"
fi
[ -n "$CFG_CURRENT" ] || {
  find "$INSTALL_PREFIX" -maxdepth 4 -type f | LC_ALL=C sort | sed -n '1,120p'
  die "missing installed opensips.cfg"
}
CFG_PATH="$CFG_CURRENT"
log "config file: $CFG_PATH"
MOD_AUTH="$(find "$INSTALL_PREFIX" -type f -name 'aaa_diameter.so' | sort | sed -n '1p')"
[ -n "$MOD_AUTH" ] || die "missing installed module: aaa_diameter.so"
MOD_DIR="$(dirname "$MOD_AUTH")"
log "modules dir: $MOD_DIR"

REQUIRED_FILES=(
  signaling.so sl.so tm.so rr.so maxfwd.so nathelper.so sipmsgops.so
  mi_fifo.so usrloc.so registrar.so acc.so dispatcher.so proto_ipsec.so
  dialog.so db_text.so aaa_diameter.so rtpengine.so json.so presence.so
  presence_reginfo.so pua.so pua_reginfo.so httpd.so auth_aka.so
  aka_av_diameter.so dialplan.so auth.so xml.so db_mysql.so
)
for m in "${REQUIRED_FILES[@]}"; do
  [ -f "$MOD_DIR/$m" ] || die "missing required/IMS module: $m"
done
find "$INSTALL_PREFIX" -type f | LC_ALL=C sort >"$LOG_DIR/installed_files.txt"
log "installed files: $(wc -l < "$LOG_DIR/installed_files.txt")"

echo "==== 5. include opensips-ims-ce configs ===="
sudo mkdir -p "$INSTALL_PREFIX/share/opensips-ims-ce"
sudo cp -a "$IMS_CE_DIR/." "$INSTALL_PREFIX/share/opensips-ims-ce/"
sudo rm -rf "$INSTALL_PREFIX/share/opensips-ims-ce/.git"
for f in pcscf/opensips.cfg icscf/opensips.cfg scscf/opensips.cfg docker-compose.yml README.md; do
  [ -f "$INSTALL_PREFIX/share/opensips-ims-ce/$f" ] || die "missing ims-ce file: $f"
done

echo "==== 6. smoke ===="
for m in "${REQUIRED_FILES[@]}"; do
  ldd "$MOD_DIR/$m" >"$LOG_DIR/ldd_${m}.log" 2>&1 || true
  if grep -q 'not found' "$LOG_DIR/ldd_${m}.log"; then
    cat "$LOG_DIR/ldd_${m}.log"
    die "missing shared library for module $m"
  fi
done
file "$MOD_DIR/aaa_diameter.so" | tee "$LOG_DIR/file_aaa_diameter.log"
file "$MOD_DIR/proto_ipsec.so" | tee "$LOG_DIR/file_proto_ipsec.log"

"$INSTALL_PREFIX/sbin/opensips" -V >"$LOG_DIR/opensips_version.log" 2>&1
head -n 8 "$LOG_DIR/opensips_version.log" | sed 's/^/  /'
grep -q "$VERSION" "$LOG_DIR/opensips_version.log" \
  || die "unexpected opensips -V output"

set +e
"$INSTALL_PREFIX/sbin/opensips" -C -f "$CFG_PATH" \
  >"$LOG_DIR/opensips_cfgcheck.log" 2>&1
rc=$?
set -e
tail -n 40 "$LOG_DIR/opensips_cfgcheck.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ] || ! grep -q 'config file ok' "$LOG_DIR/opensips_cfgcheck.log"; then
  tail -n 160 "$LOG_DIR/opensips_cfgcheck.log"
  die "opensips config check failed (rc=$rc)"
fi
log "PASS: opensips version, modules and config check passed"

echo "==== 7. package artifacts ===="
PKG="opensips-${VERSION}-linux-x86_64.tar.gz"
tar -C /opt -czf "$ART_DIR/$PKG" opensips
cp "$LOG_DIR/opensips_version.log" "$ART_DIR/version-output.txt"
{
  echo "project=OpenSIPS/opensips"
  echo "version=${VERSION}"
  echo "commit=${COMMIT}"
  echo "ims_ce_project=OpenSIPS/opensips-ims-ce"
  echo "ims_ce_ref=${IMS_CE_REF}"
  echo "ims_ce_commit=${IMS_CE_COMMIT}"
  echo "os=linux"
  echo "arch=$(uname -m)"
  echo "prefix=${INSTALL_PREFIX}"
  echo "modules=${BUILD_MODULES[*]}"
  echo "scope=OpenSIPS 3.6 with IMS CE modules and upstream PCSCF/ICSCF/SCSCF configs"
  echo "gcc=$(gcc --version | sed -n '1p')"
  echo "make=$(make --version | sed -n '1p')"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum "$PKG" >SHA256SUMS )
ls -lh "$ART_DIR"
log "PASS: artifacts ready"
