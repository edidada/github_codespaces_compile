#!/usr/bin/env bash
# Pixel IMS Module（cxOrz/pixel_ims_module）Magisk 模块打包脚本。
#
# 该项目是纯配置/脚本型 Magisk 模块（无编译步骤）：通过 service.sh 在开机后
# 修改 Pixel 设备的 carrier config 文件（打开 VoLTE/VoNR/Wi-Fi Calling 等
# 布尔开关）。脚本检出源码，校验模块元数据与 shell 脚本语法，按 Magisk 模块
# 规范打包 zip（含 META-INF 安装器、module.prop、service.sh 等），并验证 zip
# 完整性、条目清单和脚本权限位。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='pixel_ims_module'
BRANCH="${PIXEL_IMS_MODULE_BRANCH:-main}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/pixel_ims_module"
STAGE_DIR="$WORK_DIR/stage"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. host ===="
uname -a || true
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
nproc || true
df -h / | sed -n '1,2p' || true

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$STAGE_DIR"
command -v git >/dev/null || die "missing git"
command -v zip >/dev/null || die "missing zip"
command -v unzip >/dev/null || die "missing unzip"
command -v sha256sum >/dev/null || die "missing sha256sum"

echo "==== 1. clone source ===="
git clone --quiet --depth=1 --branch "$BRANCH" https://github.com/cxOrz/pixel_ims_module.git "$SRC_DIR" \
  || die "git clone cxOrz/pixel_ims_module $BRANCH failed"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "source ready branch=$BRANCH commit=$COMMIT"

REQUIRED_FILES=(
  META-INF/com/google/android/update-binary
  META-INF/com/google/android/updater-script
  module.prop
  service.sh
  skip_mount
  uninstall.sh
  LICENSE
  README.md
)
for f in "${REQUIRED_FILES[@]}"; do
  [ -f "$f" ] || die "missing required module file: $f"
done

MODULE_ID="$(sed -n 's/^id=//p' module.prop | tr -d '\r')"
MODULE_NAME="$(sed -n 's/^name=//p' module.prop | tr -d '\r')"
MODULE_VERSION="$(sed -n 's/^version=//p' module.prop | tr -d '\r')"
MODULE_AUTHOR="$(sed -n 's/^author=//p' module.prop | tr -d '\r')"
[ -n "$MODULE_ID" ] || die "module.prop missing id"
[ -n "$MODULE_VERSION" ] || die "module.prop missing version"
log "module id=$MODULE_ID name=$MODULE_NAME version=$MODULE_VERSION author=$MODULE_AUTHOR"

echo "==== 2. smoke checks ===="
for shf in service.sh uninstall.sh META-INF/com/google/android/update-binary; do
  sh -n "$shf" || die "shell syntax error in $shf"
done
grep -q '^#!/sbin/sh' META-INF/com/google/android/update-binary || die "update-binary missing Magisk shebang"
grep -q 'carrier_volte_available_bool' service.sh || die "service.sh missing carrier config entries"
grep -q 'install_module' META-INF/com/google/android/update-binary || die "update-binary missing install_module call"
grep -q '^#MAGISK' META-INF/com/google/android/updater-script || die "updater-script missing #MAGISK marker"
log "PASS: module metadata and shell syntax checks passed"

echo "==== 3. stage module zip ===="
for f in "${REQUIRED_FILES[@]}"; do
  mkdir -p "$STAGE_DIR/$(dirname "$f")"
  cp -p "$f" "$STAGE_DIR/$f"
done
chmod 0755 "$STAGE_DIR/META-INF/com/google/android/update-binary" \
  "$STAGE_DIR/service.sh" "$STAGE_DIR/uninstall.sh"
ZIP_NAME="pixel_ims_module_v${MODULE_VERSION}.zip"
ZIP_PATH="$ART_DIR/$ZIP_NAME"
( cd "$STAGE_DIR" && zip -qr -X "$ZIP_PATH" . ) || die "zip creation failed"
[ -f "$ZIP_PATH" ] || die "zip not created"

echo "==== 4. verify zip ===="
unzip -t "$ZIP_PATH" >"$LOG_DIR/unzip_test.log" 2>&1 || {
  cat "$LOG_DIR/unzip_test.log"
  die "module zip integrity test failed"
}
unzip -l "$ZIP_PATH" >"$LOG_DIR/module_contents.log"
cat "$LOG_DIR/module_contents.log" | sed 's/^/  /'
for entry in "${REQUIRED_FILES[@]}"; do
  grep -q "[[:space:]]${entry}\$" "$LOG_DIR/module_contents.log" || die "module zip missing entry: $entry"
done
# 解包后逐文件比对，确保 zip 内容与源码一致
VERIFY_DIR="$WORK_DIR/verify"
unzip -q "$ZIP_PATH" -d "$VERIFY_DIR"
for f in "${REQUIRED_FILES[@]}"; do
  cmp -s "$SRC_DIR/$f" "$VERIFY_DIR/$f" || die "zip content mismatch: $f"
done
[ -x "$VERIFY_DIR/service.sh" ] || die "service.sh lost executable bit in zip"
[ -x "$VERIFY_DIR/META-INF/com/google/android/update-binary" ] \
  || die "update-binary lost executable bit in zip"
log "PASS: zip entries, contents and executable bits verified"

echo "==== 5. package artifacts ===="
cp "$LOG_DIR/module_contents.log" "$ART_DIR/module-contents.txt"
{
  echo "project=cxOrz/pixel_ims_module"
  echo "branch=${BRANCH}"
  echo "commit=${COMMIT}"
  echo "module_id=${MODULE_ID}"
  echo "module_name=${MODULE_NAME}"
  echo "module_version=${MODULE_VERSION}"
  echo "module_author=${MODULE_AUTHOR}"
  echo "os=linux"
  echo "package_type=Magisk module zip (no native compilation)"
  echo "scope=Pixel IMS module with carrier config service.sh and Magisk installer"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum "$ZIP_NAME" >SHA256SUMS )
ls -lh "$ART_DIR"
log "PASS: artifacts ready"
