#!/usr/bin/env bash
# phhims-volte-o2（Silvertax/phhims-volte-o2）Magisk/KernelSU 模块源码构建脚本。
#
# 上游 build.sh 的完整打包流程：
#   1. 下载 v0.2-o2 发布包中已打补丁的 PhhIms.apk 作为输入（与上游 CI 相同的
#      URL + SHA256 固定校验）；
#   2. 用 baksmali/smali 2.5.2 + 依赖 jar 执行 tools/patch-phhims-dex.py，
#      剥离 AndroidManifest 的 protected-broadcast（strip-protected-broadcast.py）；
#   3. 生成一次性签名密钥（或复用外部 KEYSTORE），重签 PhhIms.apk；
#   4. 用 Android build-tools aapt2 编译/链接/签名三组 RRO overlay（SDK 37 与 36）；
#   5. 组装 module/ 目录并打成 dist/phhims_volte-<version>.zip。
# 脚本校验源码与输入校验和、签名/zip 完整性、模块脚本语法及产物内容后上传。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='phhims_volte_o2'
BRANCH="${PHHIMS_VOLTE_BRANCH:-main}"
BASE_ZIP_URL="${PHHIMS_BASE_ZIP_URL:-https://github.com/Silvertax/phhims-volte-o2/releases/download/v0.2-o2/phhims_volte-v0.2-o2.zip}"
BASE_ZIP_SHA="${PHHIMS_BASE_ZIP_SHA:-77ba55509055a4af24d3850852b8118c1db908dfaac4be65f4c2b2a6beb39e64}"
BUILD_TOOLS_VERSION="${ANDROID_BUILD_TOOLS_VERSION:-35.0.0}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/phhims-volte-o2"
SMALI_DIR="$WORK_DIR/smali"
APK_INPUT_DIR="$WORK_DIR/apk-input"
KEYSTORE_PATH="$WORK_DIR/key.jks"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. host ===="
uname -a || true
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
nproc || true
df -h / | sed -n '1,2p' || true

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$SMALI_DIR" "$APK_INPUT_DIR"
log "java=$(java -version 2>&1 | sed -n '1p')"
log "python3=$(python3 --version 2>&1)"

for tool in git curl unzip zip sha256sum keytool python3 java; do
  command -v "$tool" >/dev/null || die "missing build tool: $tool"
done

ANDROID_SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[ -n "$ANDROID_SDK" ] || die "ANDROID_HOME / ANDROID_SDK_ROOT is not set"
export ANDROID_HOME="$ANDROID_SDK"
export ANDROID_SDK_ROOT="$ANDROID_SDK"
BUILD_TOOLS="$ANDROID_SDK/build-tools/$BUILD_TOOLS_VERSION"
ANDROID_JAR="$ANDROID_SDK/platforms/android-33/android.jar"
log "ANDROID_HOME=$ANDROID_SDK"
[ -d "$ANDROID_SDK/platforms/android-33" ] || die "missing Android SDK platform android-33"
[ -x "$BUILD_TOOLS/aapt2" ] || die "missing Android build-tools $BUILD_TOOLS_VERSION (aapt2)"
[ -x "$BUILD_TOOLS/zipalign" ] || die "missing Android build-tools $BUILD_TOOLS_VERSION (zipalign)"
[ -x "$BUILD_TOOLS/apksigner" ] || die "missing Android build-tools $BUILD_TOOLS_VERSION (apksigner)"
[ -f "$ANDROID_JAR" ] || die "missing $ANDROID_JAR"

echo "==== 1. clone source ===="
git clone --quiet --depth=1 --branch "$BRANCH" https://github.com/Silvertax/phhims-volte-o2.git "$SRC_DIR" \
  || die "git clone Silvertax/phhims-volte-o2 $BRANCH failed"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
log "source ready branch=$BRANCH commit=$COMMIT"
for f in build.sh module/module.prop module/customize.sh module/service.sh \
  tools/patch-phhims-dex.py tools/strip-protected-broadcast.py \
  overlays/android/AndroidManifest.xml overlays/cc/AndroidManifest.xml overlays/phone/AndroidManifest.xml; do
  [ -f "$f" ] || die "missing required source file: $f"
done
MODULE_VERSION="$(sed -n 's/^version=//p' module/module.prop | tr -d '\r')"
MODULE_VERSION_CODE="$(sed -n 's/^versionCode=//p' module/module.prop | tr -d '\r')"
MODULE_ID="$(sed -n 's/^id=//p' module/module.prop | tr -d '\r')"
[ -n "$MODULE_VERSION" ] || die "cannot parse module version"
[ -n "$MODULE_VERSION_CODE" ] || die "cannot parse module versionCode"
log "module id=$MODULE_ID version=$MODULE_VERSION versionCode=$MODULE_VERSION_CODE"

echo "==== 2. fetch pinned base module and PhhIms.apk ===="
BASE_ZIP="$WORK_DIR/phhims_volte-base.zip"
curl -fsSL --retry 3 --retry-delay 5 -o "$BASE_ZIP" "$BASE_ZIP_URL" \
  || die "failed to download base module zip"
if ! echo "$BASE_ZIP_SHA  $BASE_ZIP" | sha256sum -c -; then
  die "base module zip sha256 mismatch"
fi
unzip -q -j "$BASE_ZIP" ovl/system/priv-app/PhhIms/PhhIms.apk -d "$APK_INPUT_DIR" \
  || die "base module zip missing ovl/system/priv-app/PhhIms/PhhIms.apk"
PHHIMS_APK="$APK_INPUT_DIR/PhhIms.apk"
[ -f "$PHHIMS_APK" ] || die "PhhIms.apk not extracted"
PHHIMS_APK_SHA="$(sha256sum "$PHHIMS_APK" | awk '{print $1}')"
log "PhhIms.apk ready sha256=$PHHIMS_APK_SHA"

echo "==== 3. fetch baksmali/smali 2.5.2 jars (pinned sha256) ===="
MIRRORS=(
  https://repo1.maven.org/maven2
  https://maven-central.storage-download.googleapis.com/maven2
  https://repo.maven.apache.org/maven2
)
JARS=(
  '1ed236266d7dc4907aade0b19a34f77efac25342b63c8ace52e579039941b389 org/smali/baksmali/2.5.2/baksmali-2.5.2.jar'
  '136c5c4653d6531bd7b6f10f35f8691cb96432e727d30b4d5579826ee01e9419 org/smali/smali/2.5.2/smali-2.5.2.jar'
  '5a5c8982d8bd7d6e3bb1a0713049e3c78b719ec32b20f6b619885cec30a0dd61 org/smali/dexlib2/2.5.2/dexlib2-2.5.2.jar'
  '4f580a9cff3ebb83cb3fd20bec88e37e4f183796ca652732992611620282daea org/smali/util/2.5.2/util-2.5.2.jar'
  '686404f2d1d4d221911f96bd627ff60dac2226a5dfa6fb8ba517073eb97ec0ef com/google/guava/guava/27.1-android/guava-27.1-android.jar'
  '156be736199c990321d9ff77090b199629cfc9865e2d6c13f7cd291bb1641817 com/beust/jcommander/1.64/jcommander-1.64.jar'
  'ce3fc8ecb10f39e9a3cddcbb2ce350d272d9cd3d0b1e18e6fe73c3b9389c8734 org/antlr/antlr-runtime/3.5.2/antlr-runtime-3.5.2.jar'
  'f66ce72e965e5301cb0f020e54d2ba6ad76feb91b3cbfc30dbbf00c06a6df6d7 org/antlr/stringtemplate/3.2.1/stringtemplate-3.2.1.jar'
  '88fbda4b912596b9f56e8e12e580cc954bacfb51776ecfddd3e18fc1cf56dc4c antlr/antlr/2.7.7/antlr-2.7.7.jar'
)
cd "$SMALI_DIR"
for entry in "${JARS[@]}"; do
  sum="${entry%% *}"
  path="${entry#* }"
  f="${path##*/}"
  ok=0
  for m in "${MIRRORS[@]}"; do
    if curl -fsSL --retry 3 --retry-delay 5 -o "$f" "$m/$path" \
      && echo "$sum  $f" | sha256sum -c --quiet -; then
      ok=1
      break
    fi
    echo "WARN: $f not fetched/verified from $m"
  done
  [ "$ok" -eq 1 ] || die "could not fetch verified jar: $path"
done
log "smali jars ready: $(ls -1 "$SMALI_DIR"/*.jar | wc -l) files"

echo "==== 4. generate one-off signing key ===="
KS_PASS="$(head -c 24 /dev/urandom | base64 | tr -d '/+=')"
keytool -genkeypair -keystore "$KEYSTORE_PATH" -storepass "$KS_PASS" -keypass "$KS_PASS" \
  -alias phhims -keyalg RSA -keysize 2048 -validity 10950 -dname "CN=PhhIms o2 overlay" \
  >"$LOG_DIR/keytool.log" 2>&1 || {
    cat "$LOG_DIR/keytool.log"
    die "keytool failed to generate keystore"
  }
[ -f "$KEYSTORE_PATH" ] || die "keystore not generated"
log "keystore ready (one-off key, overlays are system packages)"

echo "==== 5. run upstream build.sh ===="
export BUILD_TOOLS ANDROID_JAR
export KEYSTORE="$KEYSTORE_PATH"
export SMALI_DIR
export PHHIMS_APK
export KS_PASS
set +e
( cd "$SRC_DIR" && ./build.sh ) >"$LOG_DIR/build.log" 2>&1
rc=$?
set -e
tail -n 60 "$LOG_DIR/build.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 300 "$LOG_DIR/build.log"
  die "upstream build.sh failed (rc=$rc)"
fi
BUILT_ZIP="$SRC_DIR/dist/phhims_volte-${MODULE_VERSION}.zip"
[ -f "$BUILT_ZIP" ] || die "missing built module zip: $BUILT_ZIP"
log "build.sh completed: $(stat -c '%s' "$BUILT_ZIP") bytes"

echo "==== 6. smoke checks ===="
unzip -t "$BUILT_ZIP" >"$LOG_DIR/unzip_test.log" 2>&1 || {
  cat "$LOG_DIR/unzip_test.log"
  die "module zip integrity test failed"
}
unzip -l "$BUILT_ZIP" >"$LOG_DIR/module_contents.log"
cat "$LOG_DIR/module_contents.log" | sed 's/^/  /'
for entry in \
  module.prop \
  customize.sh \
  service.sh \
  action.sh \
  ims-state.sh \
  post-fs-data.sh \
  uninstall.sh \
  sepolicy.rule \
  ovl/system/priv-app/PhhIms/PhhIms.apk \
  ovl/product/overlay/PhhImsAndroidOverlay.apk \
  ovl/product/overlay/PhhImsCarrierConfigOverlay.apk \
  ovl/product/overlay/PhhImsPhoneOverlay.apk \
  overlays-sdk36/PhhImsAndroidOverlay.apk \
  overlays-sdk36/PhhImsCarrierConfigOverlay.apk \
  overlays-sdk36/PhhImsPhoneOverlay.apk; do
  grep -q "[[:space:]]${entry}\$" "$LOG_DIR/module_contents.log" || die "module zip missing entry: $entry"
done

for shf in module/customize.sh module/service.sh module/action.sh module/ims-state.sh \
  module/post-fs-data.sh module/uninstall.sh module/rom-ims.sh; do
  [ -f "$SRC_DIR/$shf" ] || die "missing module script: $shf"
  sh -n "$SRC_DIR/$shf" || die "shell syntax error in $shf"
done
log "PASS: module shell scripts syntax ok"

VERIFY_DIR="$WORK_DIR/verify"
mkdir -p "$VERIFY_DIR"
unzip -q -j "$BUILT_ZIP" ovl/system/priv-app/PhhIms/PhhIms.apk -d "$VERIFY_DIR"
set +e
"$BUILD_TOOLS/apksigner" verify --verbose --print-certs "$VERIFY_DIR/PhhIms.apk" \
  >"$LOG_DIR/apksigner_phhims.log" 2>&1
rc=$?
set -e
head -n 40 "$LOG_DIR/apksigner_phhims.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  cat "$LOG_DIR/apksigner_phhims.log"
  die "apksigner verify failed for patched PhhIms.apk (rc=$rc)"
fi
unzip -l "$VERIFY_DIR/PhhIms.apk" >"$LOG_DIR/phhims_apk_contents.log"
for entry in AndroidManifest.xml classes.dex resources.arsc; do
  grep -q "[[:space:]]${entry}\$" "$LOG_DIR/phhims_apk_contents.log" || die "patched PhhIms.apk missing $entry"
done
for apk in ovl/product/overlay/PhhImsAndroidOverlay.apk ovl/product/overlay/PhhImsCarrierConfigOverlay.apk \
  ovl/product/overlay/PhhImsPhoneOverlay.apk overlays-sdk36/PhhImsAndroidOverlay.apk \
  overlays-sdk36/PhhImsCarrierConfigOverlay.apk overlays-sdk36/PhhImsPhoneOverlay.apk; do
  rm -rf "$VERIFY_DIR/ovl" && mkdir -p "$VERIFY_DIR/ovl"
  unzip -q -j "$BUILT_ZIP" "$apk" -d "$VERIFY_DIR/ovl"
  "$BUILD_TOOLS/apksigner" verify "$VERIFY_DIR/ovl/$(basename "$apk")" \
    || die "overlay APK signature verify failed: $apk"
done
log "PASS: module zip, patched PhhIms.apk and overlay APKs verified"

echo "==== 7. package artifacts ===="
OUT_ZIP="$ART_DIR/phhims_volte-${MODULE_VERSION}.zip"
cp "$BUILT_ZIP" "$OUT_ZIP"
cp "$LOG_DIR/module_contents.log" "$ART_DIR/module-contents.txt"
cp "$LOG_DIR/apksigner_phhims.log" "$ART_DIR/apksigner-phhims.txt"
cp "$LOG_DIR/build.log" "$ART_DIR/build.log"
{
  echo "project=Silvertax/phhims-volte-o2"
  echo "branch=${BRANCH}"
  echo "commit=${COMMIT}"
  echo "module_id=${MODULE_ID}"
  echo "module_version=${MODULE_VERSION}"
  echo "module_version_code=${MODULE_VERSION_CODE}"
  echo "base_zip_url=${BASE_ZIP_URL}"
  echo "base_zip_sha256=${BASE_ZIP_SHA}"
  echo "phhims_apk_sha256=${PHHIMS_APK_SHA}"
  echo "os=linux"
  echo "build_host_arch=$(uname -m)"
  echo "scope=Magisk/KernelSU module rebuilt from source with patched PhhIms.apk and SDK 36/37 RRO overlays"
  echo "android_platform=android-33"
  echo "android_build_tools=${BUILD_TOOLS_VERSION}"
  echo "smali=baksmali/smali 2.5.2"
  echo "signing=one-off RSA 2048 keystore via keytool + apksigner"
  echo "java=$(java -version 2>&1 | sed -n '1p')"
  echo "python3=$(python3 --version 2>&1)"
} >"$ART_DIR/build-info.txt"
{
  echo "${BASE_ZIP_SHA}  base/phhims_volte-v0.2-o2.zip"
  echo "${PHHIMS_APK_SHA}  base/PhhIms.apk"
} >"$ART_DIR/input-SHA256SUMS"
( cd "$ART_DIR" && sha256sum "phhims_volte-${MODULE_VERSION}.zip" >SHA256SUMS )
ls -lh "$ART_DIR"
log "PASS: artifacts ready"
