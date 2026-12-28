#!/usr/bin/env bash
# PhhIms（phhusson/ims）Android APK 源码构建脚本（Linux x86_64 构建机）。
#
# PhhIms 是 phhusson 的 IMS/VoLTE 客户端实现，为 Android 设备提供 IMS 注册与
# VoLTE 通话能力（常与 Magisk 模块 / phhims-volte-o2 配合使用）。
# 流程：检出 phhusson/ims main 分支 + 固定提交的 xiph/rnnoise 子模块；
# 按上游 README 从 android-33 SDK android.jar 中移除 MmTelFeature 类（改由
# 仓库内 app/libs/android.jar 提供隐藏 API）；使用 JDK 17 + AGP 8.2.0 +
# NDK 25.1.8937393 + CMake 3.22.1 执行 ./gradlew assembleDebug；最后用仓库
# 自带 signapk 与 platform 密钥签名并校验 APK 内容/签名，打包产物。
set -euo pipefail

TOP_DIR="$(pwd)"
NAME='phh_ims'
BRANCH="${PHH_IMS_BRANCH:-main}"
WORK_DIR="${REPOSITORY_ROOT:-$TOP_DIR}/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/ims"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. host ===="
uname -a || true
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
nproc || true
df -h / | sed -n '1,2p' || true

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"
log "java=$(java -version 2>&1 | sed -n '1p')"
log "javac=$(javac -version 2>&1 | sed -n '1p')"
command -v zip >/dev/null || die "zip not found"
command -v unzip >/dev/null || die "unzip not found"

ANDROID_SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[ -n "$ANDROID_SDK" ] || die "ANDROID_HOME / ANDROID_SDK_ROOT is not set"
export ANDROID_HOME="$ANDROID_SDK"
export ANDROID_SDK_ROOT="$ANDROID_SDK"
log "ANDROID_HOME=$ANDROID_SDK"
[ -d "$ANDROID_SDK/platforms/android-33" ] || die "missing Android SDK platform android-33"
[ -d "$ANDROID_SDK/build-tools/34.0.0" ] || die "missing Android build-tools 34.0.0"
[ -d "$ANDROID_SDK/ndk/25.1.8937393" ] || die "missing Android NDK 25.1.8937393"
[ -d "$ANDROID_SDK/cmake/3.22.1" ] || die "missing Android SDK CMake 3.22.1"

echo "==== 1. clone source ===="
git clone --quiet --depth=1 --branch "$BRANCH" https://github.com/phhusson/ims.git "$SRC_DIR" \
  || die "git clone phhusson/ims $BRANCH failed"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="${COMMIT:0:8}"
log "source ready branch=$BRANCH commit=$COMMIT"
[ -f gradlew ] || die "missing gradlew"
[ -f build.gradle ] || die "missing build.gradle"
[ -f app/build.gradle ] || die "missing app/build.gradle"
[ -f app/jni/CMakeLists.txt ] || die "missing app/jni/CMakeLists.txt"
[ -f signapk/signapk.jar ] || die "missing signapk/signapk.jar"
[ -f keys/platform.x509.pem ] || die "missing keys/platform.x509.pem"
[ -f keys/platform.pk8 ] || die "missing keys/platform.pk8"

echo "==== 1b. patch upstream SipHandler.kt syntax error ===="
# 上游 main 中 `val mySdp = ("""...""".trim().toByteArray()` 缺少与左括号配对的右括号，
# Kotlin 编译在此处报 Expecting ')'；仅补齐该右括号，其余源码不动。
python3 - <<'PY'
from pathlib import Path
p = Path('app/src/main/java/me/phh/sip/SipHandler.kt')
lines = p.read_text(encoding='utf-8').splitlines(keepends=True)
for i, line in enumerate(lines):
    if 'val mySdp = ("""' in line:
        for j in range(i + 1, len(lines)):
            if lines[j].strip() == '""".trim().toByteArray()':
                eol = '\r\n' if lines[j].endswith('\r\n') else '\n'
                lines[j] = lines[j].rstrip('\r\n') + ')' + eol
                break
        else:
            raise SystemExit('SipHandler.kt: closing line not found')
        break
else:
    raise SystemExit('SipHandler.kt: mySdp declaration not found')
p.write_text(''.join(lines), encoding='utf-8')
PY
grep -n 'toByteArray())' app/src/main/java/me/phh/sip/SipHandler.kt || die "SipHandler patch not applied"
log "PASS: SipHandler.kt closing parenthesis patched"

echo "==== 2. fetch rnnoise submodule at pinned commit ===="
SUB_PATH='app/jni/rnnoise'
SUB_SHA="$(git ls-tree HEAD "$SUB_PATH" | awk '{print $3}')"
[ -n "$SUB_SHA" ] || die "cannot resolve $SUB_PATH gitlink commit"
log "submodule $SUB_PATH pinned commit=$SUB_SHA"
rm -rf "$SUB_PATH"
git clone --quiet https://github.com/xiph/rnnoise.git "$SUB_PATH" \
  || die "git clone xiph/rnnoise failed"
git -C "$SUB_PATH" checkout --quiet "$SUB_SHA" \
  || die "cannot checkout rnnoise commit $SUB_SHA"
SUB_COMMIT="$(git -C "$SUB_PATH" rev-parse HEAD)"
[ "$SUB_COMMIT" = "$SUB_SHA" ] || die "rnnoise checkout mismatch: $SUB_COMMIT vs $SUB_SHA"
[ -f "$SUB_PATH/src/denoise.c" ] || die "rnnoise sources missing"
log "rnnoise ready commit=$SUB_COMMIT"

echo "==== 3. patch Android SDK android.jar per upstream README ===="
ANDROID_JAR="$ANDROID_SDK/platforms/android-33/android.jar"
[ -f "$ANDROID_JAR" ] || die "missing $ANDROID_JAR"
set +e
zip -q -d "$ANDROID_JAR" \
  'android/telephony/ims/feature/MmTelFeature.class' \
  'android/telephony/ims/feature/MmTelFeature$MmTelCapabilities.class' \
  >"$LOG_DIR/patch_android_jar.log" 2>&1
rc=$?
set -e
cat "$LOG_DIR/patch_android_jar.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  die "failed to patch android.jar (rc=$rc)"
fi
if unzip -l "$ANDROID_JAR" | grep -q 'android/telephony/ims/feature/MmTelFeature'; then
  die "android.jar still contains MmTelFeature classes"
fi
log "PASS: patched android.jar (MmTelFeature classes removed)"

echo "==== 4. gradle assembleDebug ===="
chmod +x gradlew
export GRADLE_USER_HOME="${GRADLE_USER_HOME:-$WORK_DIR/gradle-home}"
set +e
./gradlew assembleDebug --no-daemon --console=plain --stacktrace \
  >"$LOG_DIR/gradle_build.log" 2>&1
rc=$?
set -e
tail -n 40 "$LOG_DIR/gradle_build.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ]; then
  tail -n 300 "$LOG_DIR/gradle_build.log"
  die "gradle assembleDebug failed (rc=$rc)"
fi
UNSIGNED_APK="$SRC_DIR/app/build/outputs/apk/debug/app-debug.apk"
[ -f "$UNSIGNED_APK" ] || die "missing built APK: $UNSIGNED_APK"
log "PASS: gradle build succeeded ($(stat -c '%s' "$UNSIGNED_APK") bytes)"

echo "==== 5. sign APK with platform keys via bundled signapk ===="
SIGNED_APK="$ART_DIR/PhhIms-debug-platform-signed.apk"
set +e
( cd "$SRC_DIR" && LD_LIBRARY_PATH="$SRC_DIR/signapk${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    java -jar signapk/signapk.jar keys/platform.x509.pem keys/platform.pk8 \
    app/build/outputs/apk/debug/app-debug.apk "$SIGNED_APK" ) \
  >"$LOG_DIR/signapk.log" 2>&1
rc=$?
set -e
tail -n 40 "$LOG_DIR/signapk.log" | sed 's/^/  /'
if [ "$rc" -ne 0 ] || [ ! -f "$SIGNED_APK" ]; then
  tail -n 120 "$LOG_DIR/signapk.log"
  die "signapk signing failed (rc=$rc)"
fi
log "PASS: signed APK ready ($(stat -c '%s' "$SIGNED_APK") bytes)"

echo "==== 6. smoke checks ===="
file "$UNSIGNED_APK" | tee "$LOG_DIR/file_unsigned_apk.log"
file "$SIGNED_APK" | tee "$LOG_DIR/file_signed_apk.log"
unzip -l "$SIGNED_APK" >"$LOG_DIR/apk_contents.log"
cp "$LOG_DIR/apk_contents.log" "$ART_DIR/apk-contents.txt"
for entry in AndroidManifest.xml classes.dex resources.arsc; do
  grep -q "[[:space:]]$entry\$" "$LOG_DIR/apk_contents.log" || die "APK missing entry: $entry"
done
grep -q 'librnnoise_jni.so' "$LOG_DIR/apk_contents.log" || die "APK missing librnnoise_jni.so"
grep -E 'librnnoise_jni\.so|classes.*\.dex|AndroidManifest\.xml' "$LOG_DIR/apk_contents.log" | sed 's/^/  /' || true

APKSIGNER="$ANDROID_SDK/build-tools/34.0.0/apksigner"
if [ -x "$APKSIGNER" ]; then
  set +e
  "$APKSIGNER" verify --verbose --print-certs "$SIGNED_APK" >"$LOG_DIR/apksigner_verify.log" 2>&1
  rc=$?
  set -e
  head -n 40 "$LOG_DIR/apksigner_verify.log" | sed 's/^/  /'
  cp "$LOG_DIR/apksigner_verify.log" "$ART_DIR/apksigner-verify.txt"
  if [ "$rc" -ne 0 ]; then
    cat "$LOG_DIR/apksigner_verify.log"
    die "apksigner verify failed (rc=$rc)"
  fi
fi
log "PASS: APK content and signature smoke passed"

echo "==== 7. package artifacts ===="
cp "$LOG_DIR/file_signed_apk.log" "$ART_DIR/file-signed-apk.txt"
cp "$LOG_DIR/gradle_build.log" "$ART_DIR/gradle-build.log"
{
  echo "project=phhusson/ims"
  echo "branch=${BRANCH}"
  echo "commit=${COMMIT}"
  echo "short_commit=${SHORT_COMMIT}"
  echo "submodule=app/jni/rnnoise"
  echo "submodule_repo=https://github.com/xiph/rnnoise"
  echo "submodule_commit=${SUB_COMMIT}"
  echo "os=linux"
  echo "build_host_arch=$(uname -m)"
  echo "apk_arch=universal (multiple ABIs embedded)"
  echo "gradle_target=assembleDebug"
  echo "signing=platform keys via bundled signapk"
  echo "android_compile_sdk=33"
  echo "android_build_tools=34.0.0"
  echo "android_ndk=25.1.8937393"
  echo "android_cmake=3.22.1"
  echo "agp=8.2.0"
  echo "gradle=8.2"
  echo "java=$(java -version 2>&1 | sed -n '1p')"
} >"$ART_DIR/build-info.txt"
( cd "$ART_DIR" && sha256sum 'PhhIms-debug-platform-signed.apk' >SHA256SUMS )
ls -lh "$ART_DIR"
log "PASS: artifacts ready"
