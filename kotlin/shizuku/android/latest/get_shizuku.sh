#!/bin/bash
# Shizuku（RikkaApps/Shizuku，Apache-2.0）Android APK 构建。
#
# 上游：https://github.com/RikkaApps/Shizuku
# 上游 CI（.github/workflows/app.yml）就是 ubuntu-latest + JDK 21 +
# `./gradlew :manager:assemble`，产物为 manager/build/outputs 下的 release/debug APK。
# 本脚本照抄这条构建路径，并补齐依赖、验活与归档。
#
# 从 v13.6.0 工程里读到的约束：
#   Gradle 8.14-bin / AGP 8.10.0 / Kotlin 2.1.21
#   compileSdk = 36，buildToolsVersion = "36.0.0"
#   ndkVersion = "29.0.13113456"（manager/src/main/jni 里用 CMake + prefab 编译 libshizuku.so）
#   minSdk = 24，targetSdk = 36，Java 21（compileOptions / kotlinOptions jvmTarget 均 21）
#   versionCode = git rev-list --count HEAD，versionName = api_version_major + ".6.0" + ".r<count>.<short sha>"
#     → 必须完整克隆源码（不能 --depth=1），否则 git 提交计数不对
#   api/ 是子模块（RikkaApps/Shizuku-API），.gitmodules 写的是 SSH 地址 git@github.com:...，
#     无 SSH key 时需把 .gitmodules 改成 HTTPS 再 submodule sync/update
#   release 签名通过 signing.gradle 读取 signing.properties；该文件不存在时回退到 Android debug keystore，
#     因此本脚本产出的是「release 变体（R8 混淆） + debug 证书签名」，可安装，但不是上游官方发布证书签名
#   上游 CI 还会往 gradle.properties 追加 android.sdk.channel=3（允许 AGP 拉取新通道 SDK/NDK）、
#     android.native.buildOutput=verbose、org.gradle.caching=true、org.gradle.parallel=true
#
# 版本选择：latest 分支默认取「最新稳定 tag」（vX.Y.Z 纯数字），
# 想编 master 或其它 tag 就显式传 SHIZUKU_REF=master / SHIZUKU_REF=v13.5.4。
set -euo pipefail

SHIZUKU_REF="${SHIZUKU_REF:-}"
SHIZUKU_GIT_URL="${SHIZUKU_GIT_URL:-https://github.com/RikkaApps/Shizuku.git}"

WORK_DIR="${WORK_DIR:-${REPOSITORY_ROOT:-$PWD}/_shizuku_build}"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/Shizuku"

sk_die() {
    echo "FATAL: $*" >&2
    exit 1
}

# $1 比 $2 新 -> 0。只认点分数字（入参已剥掉 v 前缀）。Bash 3.2 兼容。
sk_newer() {
    local -a xa=()
    local -a ya=()
    IFS=. read -r -a xa <<<"$1"
    IFS=. read -r -a ya <<<"$2"
    local n=${#xa[@]}
    if [ ${#ya[@]} -gt "$n" ]; then n=${#ya[@]}; fi
    local i=0 a b
    while [ "$i" -lt "$n" ]; do
        a="${xa[$i]:-0}"
        b="${ya[$i]:-0}"
        a="${a%%[!0-9]*}"
        b="${b%%[!0-9]*}"
        a="${a:-0}"
        b="${b:-0}"
        if [ "$((10#$a))" -gt "$((10#$b))" ]; then return 0; fi
        if [ "$((10#$a))" -lt "$((10#$b))" ]; then return 1; fi
        i=$((i + 1))
    done
    return 1
}

echo "==== 0. 宿主环境 ===="
uname -a
if [ -r /etc/os-release ]; then
    sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"'
fi
echo "bash: $BASH_VERSION"
command -v java >/dev/null 2>&1 || sk_die "找不到 java：上游 CI 用 JDK 21，workflow 里要有 actions/setup-java"
java -version 2>&1 | sed -n '1p'
SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[ -n "$SDK_ROOT" ] || sk_die "ANDROID_HOME / ANDROID_SDK_ROOT 未设置（workflow 里用 android-actions/setup-android）"
[ -d "$SDK_ROOT" ] || sk_die "ANDROID_HOME 指向的目录不存在：$SDK_ROOT"
echo "ANDROID_HOME=$SDK_ROOT"

echo "==== 1. 基础依赖 ===="
for p in git curl unzip; do
    command -v "$p" >/dev/null 2>&1 || sk_die "缺少 $p"
done
git --version | sed -n '1p'
unzip -v | sed -n '1p'

echo "==== 2. 解析版本 ===="
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"
if [ -z "$SHIZUKU_REF" ]; then
    git ls-remote --tags "$SHIZUKU_GIT_URL" \
        | sed -n 's#.*refs/tags/\(v[0-9][0-9]*\(\.[0-9][0-9]*\)*\)$#\1#p' \
        >"$WORK_DIR/tags-stable.txt" || true
    [ -s "$WORK_DIR/tags-stable.txt" ] || sk_die "上游 tag 里挑不出 vX.Y.Z 形式的稳定版"
    echo "INFO: 稳定候选：$(tr '\n' ' ' <"$WORK_DIR/tags-stable.txt")"
    best=""
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        if [ -z "$best" ] || sk_newer "${t#v}" "${best#v}"; then best="$t"; fi
    done <"$WORK_DIR/tags-stable.txt"
    SHIZUKU_REF="$best"
    echo "INFO: latest 解析结果 = $SHIZUKU_REF"
else
    echo "INFO: 固定版本/分支 = $SHIZUKU_REF"
fi

echo "==== 3. 取源码（完整历史 + 子模块）===="
if ! git clone --quiet --branch "$SHIZUKU_REF" "$SHIZUKU_GIT_URL" "$SRC_DIR" \
        >"$LOG_DIR/git-clone.log" 2>&1; then
    tail -n 30 "$LOG_DIR/git-clone.log" || true
    sk_die "git clone 失败：$SHIZUKU_GIT_URL @ $SHIZUKU_REF"
fi
cd "$SRC_DIR"
# .gitmodules 里是 git@github.com:，无 SSH key，直接改写成 HTTPS 再同步子模块
sed -i 's#git@github.com:#https://github.com/#g' .gitmodules
git submodule sync --recursive >/dev/null 2>&1 || true
if ! git submodule update --init --recursive >"$LOG_DIR/submodule.log" 2>&1; then
    tail -n 40 "$LOG_DIR/submodule.log" || true
    sk_die "子模块（api -> RikkaApps/Shizuku-API）拉取失败"
fi
git submodule status | tee "$LOG_DIR/submodule-status.txt"
case "$(git submodule status)" in
    -*) sk_die "api 子模块没有初始化" ;;
esac
head_tag="$(git describe --tags --exact-match HEAD 2>/dev/null || true)"
GIT_COMMIT="$(git rev-parse HEAD)"
GIT_SHORT="$(git rev-parse --short HEAD)"
GIT_COUNT="$(git rev-list --count HEAD)"
echo "PASS: 源码就位 ref=$SHIZUKU_REF tag=${head_tag:-<none>} commit=$GIT_COMMIT count=$GIT_COUNT"

echo "==== 4. 读工程约束（不硬编码版本号）===="
ROOT_GRADLE="build.gradle"
[ -f "$ROOT_GRADLE" ] || sk_die "没有 $ROOT_GRADLE，工程结构和预期不符"
[ -f "api/manifest.gradle" ] || sk_die "没有 api/manifest.gradle，子模块不完整"
COMPILE_SDK="$(sed -n 's/^[[:space:]]*compileSdk[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$ROOT_GRADLE" | sed -n '1p')"
BUILD_TOOLS_VER="$(sed -n 's/^[[:space:]]*buildToolsVersion[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$ROOT_GRADLE" | sed -n '1p')"
NDK_VER="$(sed -n 's/^[[:space:]]*ndkVersion[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$ROOT_GRADLE" | sed -n '1p')"
MIN_SDK="$(sed -n 's/^[[:space:]]*minSdk[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$ROOT_GRADLE" | sed -n '1p')"
TARGET_SDK="$(sed -n 's/^[[:space:]]*targetSdk[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$ROOT_GRADLE" | sed -n '1p')"
API_MAJOR="$(sed -n 's/.*api_version_major[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' api/manifest.gradle | sed -n '1p')"
BASE_TAIL="$(sed -n 's/.*baseVersionName[[:space:]]*=[[:space:]]*"\${api_version_major}\.\([0-9][0-9.]*\)".*/\1/p' "$ROOT_GRADLE" | sed -n '1p')"
APP_ID="$(sed -n 's/^[[:space:]]*applicationId[[:space:]]*"\([^"]*\)".*/\1/p' manager/build.gradle | sed -n '1p')"
AGP_VER="$(sed -n 's/.*id("com.android.application") version "\([^"]*\)".*/\1/p' settings.gradle | sed -n '1p')"
KOTLIN_VER="$(sed -n 's/.*id("org.jetbrains.kotlin.android") version "\([^"]*\)".*/\1/p' settings.gradle | sed -n '1p')"
GRADLE_VER="$(sed -n 's/.*gradle-\([0-9][0-9.]*\)-\(all\|bin\)\.zip.*/\1/p' gradle/wrapper/gradle-wrapper.properties | sed -n '1p')"
[ -n "$COMPILE_SDK" ] || sk_die "解析不到 compileSdk"
[ -n "$BUILD_TOOLS_VER" ] || sk_die "解析不到 buildToolsVersion"
[ -n "$NDK_VER" ] || sk_die "解析不到 ndkVersion"
[ -n "$API_MAJOR" ] || sk_die "解析不到 api_version_major"
[ -n "$BASE_TAIL" ] || sk_die "解析不到 baseVersionName"
APP_ID="${APP_ID:-moe.shizuku.privileged.api}"
VERSION_NAME="${API_MAJOR}.${BASE_TAIL}.r${GIT_COUNT}.${GIT_SHORT}"
VERSION_CODE="$GIT_COUNT"
echo "INFO: compileSdk=$COMPILE_SDK buildTools=$BUILD_TOOLS_VER ndk=$NDK_VER minSdk=${MIN_SDK:-?} targetSdk=${TARGET_SDK:-?}"
echo "INFO: gradle=${GRADLE_VER:-?} agp=${AGP_VER:-?} kotlin=${KOTLIN_VER:-?} appId=$APP_ID"
echo "INFO: versionName=$VERSION_NAME versionCode=$VERSION_CODE"

echo "==== 5. Android SDK 组件 ===="
sdkmanager_bin=""
for c in "$SDK_ROOT/cmdline-tools/latest/bin/sdkmanager" "$SDK_ROOT/tools/bin/sdkmanager"; do
    if [ -x "$c" ]; then sdkmanager_bin="$c"; break; fi
done
if [ -z "$sdkmanager_bin" ]; then
    sdkmanager_bin="$(command -v sdkmanager 2>/dev/null || true)"
fi
if [ -n "$sdkmanager_bin" ]; then
    echo "sdkmanager: $sdkmanager_bin"
    yes 2>/dev/null | "$sdkmanager_bin" --licenses >/dev/null 2>&1 || echo "WARN: licenses 批量接受未走通（可能已接受过）"
    install_pkg() {
        local name="$1" pkg="$2" log="$LOG_DIR/sdk-$1.log"
        if "$sdkmanager_bin" --install "$pkg" >"$log" 2>&1; then
            echo "PASS: 已装 $pkg"
            return 0
        fi
        echo "WARN: 装不上 $pkg（日志末尾如下，交给 AGP 自动下载兜底）"
        tail -n 5 "$log" || true
        return 1
    }
    install_pkg platform "platforms;android-$COMPILE_SDK" || true
    install_pkg build-tools "build-tools;$BUILD_TOOLS_VER" || true
    install_pkg cmake "cmake;3.22.1" || true
    if ! install_pkg ndk "ndk;$NDK_VER"; then
        echo "INFO: 尝试 channel=3 装 ndk;$NDK_VER"
        if "$sdkmanager_bin" --channel=3 --install "ndk;$NDK_VER" >"$LOG_DIR/sdk-ndk-channel3.log" 2>&1; then
            echo "PASS: 已装 ndk;$NDK_VER（channel=3）"
        else
            echo "WARN: channel=3 也未装上 ndk;$NDK_VER，交给 AGP 自动下载兜底"
            tail -n 5 "$LOG_DIR/sdk-ndk-channel3.log" || true
        fi
    fi
else
    echo "WARN: 没找到 sdkmanager，完全依赖 AGP 自动下载"
fi
ls -1 "$SDK_ROOT/platforms" 2>/dev/null | tail -n 5 || true
ls -1 "$SDK_ROOT/build-tools" 2>/dev/null | tail -n 5 || true
ls -1 "$SDK_ROOT/ndk" 2>/dev/null | tail -n 5 || true
ls -1 "$SDK_ROOT/cmake" 2>/dev/null | tail -n 5 || true

echo "==== 6. 编译：./gradlew :manager:assemble（上游 CI 同一条命令）===="
# 上游 CI 往 gradle.properties 追加的 4 行，原样保留
{
    echo 'android.sdk.channel=3'
    echo 'android.native.buildOutput=verbose'
    echo 'org.gradle.caching=true'
    echo 'org.gradle.parallel=true'
} >> gradle.properties
[ -f gradlew ] || sk_die "仓库里没有 gradlew"
chmod +x gradlew
build_log="$LOG_DIR/gradle-assemble.log"
if ! ./gradlew --no-daemon --console=plain --stacktrace :manager:assemble >"$build_log" 2>&1; then
    echo "---- $build_log 末尾 160 行 ----"
    tail -n 160 "$build_log" || true
    sk_die "Shizuku $SHIZUKU_REF :manager:assemble 失败"
fi
grep -E 'BUILD SUCCESSFUL in' "$build_log" | tail -n 1 | sed 's/^ */INFO: /'
echo "WARN 行数（仅统计，不判失败）：$(grep -c '^w: ' "$build_log" || true)"

echo "==== 7. 产物验活 ===="
release_apk="manager/build/outputs/apk/release/shizuku-v${VERSION_NAME}-release.apk"
debug_apk="manager/build/outputs/apk/debug/shizuku-v${VERSION_NAME}-debug.apk"
if [ ! -f "$release_apk" ]; then
    echo "---- 实际 APK ----"
    find manager/build/outputs -type f -name '*.apk' 2>/dev/null | sort || true
    sk_die "没有产出 release APK：$release_apk"
fi
[ -f "$debug_apk" ] || echo "WARN: 没有找到 debug APK（不判失败）：$debug_apk"
echo "INFO: release APK $(wc -c <"$release_apk" | tr -d ' ') bytes"
[ -f "$debug_apk" ] && echo "INFO: debug APK $(wc -c <"$debug_apk" | tr -d ' ') bytes"

aapt2=""
apksigner=""
if [ -x "$SDK_ROOT/build-tools/$BUILD_TOOLS_VER/aapt2" ]; then
    aapt2="$SDK_ROOT/build-tools/$BUILD_TOOLS_VER/aapt2"
fi
if [ -x "$SDK_ROOT/build-tools/$BUILD_TOOLS_VER/apksigner" ]; then
    apksigner="$SDK_ROOT/build-tools/$BUILD_TOOLS_VER/apksigner"
fi
if [ -z "$aapt2" ]; then
    for e in $(ls -1 "$SDK_ROOT/build-tools" 2>/dev/null | sort | tail -n 3); do
        if [ -x "$SDK_ROOT/build-tools/$e/aapt2" ]; then
            aapt2="$SDK_ROOT/build-tools/$e/aapt2"
            apksigner="${apksigner:-$SDK_ROOT/build-tools/$e/apksigner}"
            break
        fi
    done
fi
[ -n "$aapt2" ] || sk_die "找不到 aapt2（build-tools 未安装？）"

check_apk() {
    local apk="$1" variant="$2" base sz listing log
    base="$(basename "$apk")"
    sz="$(wc -c <"$apk" | tr -d ' ')"
    [ "$sz" -gt 500000 ] || sk_die "[$variant] $base 只有 $sz 字节，不像正经 APK"
    unzip -tq "$apk" >"$LOG_DIR/unzip-$variant.log" 2>&1 || sk_die "[$variant] $base zip 损坏"
    listing="$(unzip -Z1 "$apk")"
    for f in AndroidManifest.xml resources.arsc assets/rish assets/rish_shizuku.dex; do
        printf '%s\n' "$listing" | grep -qx "$f" || sk_die "[$variant] 缺 $f（shell 模块 rish dex 或资源没打进去？）"
    done
    printf '%s\n' "$listing" | grep -Eq '^classes[0-9]*\.dex$' || sk_die "[$variant] 缺 classes*.dex"
    for abi in arm64-v8a armeabi-v7a x86 x86_64; do
        printf '%s\n' "$listing" | grep -qx "lib/$abi/libshizuku.so" \
            || sk_die "[$variant] 缺 lib/$abi/libshizuku.so（CMake/NDK 没编出全部 ABI？）"
    done
    echo "PASS: [$variant] $base ($sz bytes) 结构完整（4 ABI libshizuku.so + rish_shizuku.dex）"

    log="$LOG_DIR/badging-$variant.log"
    "$aapt2" dump badging "$apk" >"$log" 2>&1 || sk_die "[$variant] aapt2 dump badging 失败"
    local pkg vname vcode mins tgts
    pkg="$(sed -n "s/^package: name='\([^']*\)'.*/\1/p" "$log" | sed -n '1p')"
    vname="$(sed -n "s/.*versionName='\([^']*\)'.*/\1/p" "$log" | sed -n '1p')"
    vcode="$(sed -n "s/.*versionCode='\([^']*\)'.*/\1/p" "$log" | sed -n '1p')"
    mins="$(sed -n "s/^\(minSdkVersion\|sdkVersion\):'\([^']*\)'.*/\2/p" "$log" | sed -n '1p')"
    tgts="$(sed -n "s/.*targetSdkVersion:'\([^']*\)'.*/\1/p" "$log" | sed -n '1p')"
    if [ -z "$mins" ] || [ -z "$tgts" ]; then
        echo "---- badging 中 sdk 相关行 ----"
        grep -i 'sdk' "$log" | head -n 20 || true
        sk_die "[$variant] 解析不到 minSdk/targetSdk（mins='${mins}' tgts='${tgts}'）"
    fi
    [ "$pkg" = "$APP_ID" ] || sk_die "[$variant] 包名 '$pkg' 不是 $APP_ID"
    [ "$vname" = "$VERSION_NAME" ] || sk_die "[$variant] versionName '$vname' 不是期望的 $VERSION_NAME"
    [ "$vcode" = "$VERSION_CODE" ] || sk_die "[$variant] versionCode '$vcode' 不是期望的 $VERSION_CODE"
    [ "$mins" = "$MIN_SDK" ] || sk_die "[$variant] minSdk '$mins' 不是 $MIN_SDK"
    [ "$tgts" = "$TARGET_SDK" ] || sk_die "[$variant] targetSdk '$tgts' 不是 $TARGET_SDK"
    echo "PASS: [$variant] pkg=$pkg versionName=$vname versionCode=$vcode sdk=${mins}->${tgts}"

    if [ -n "$apksigner" ] && [ -x "$apksigner" ]; then
        log="$LOG_DIR/apksigner-$variant.log"
        "$apksigner" verify --verbose --print-certs "$apk" >"$log" 2>&1 || {
            tail -n 20 "$log" || true
            sk_die "[$variant] apksigner verify 失败（APK 未签名/签名无效）"
        }
        grep -q '^Verifies$' "$log" || sk_die "[$variant] apksigner 输出里没有 Verifies"
        local dn
        dn="$(sed -n 's/^Signer #1 certificate DN: //p' "$log" | sed -n '1p')"
        echo "PASS: [$variant] 签名校验通过 DN=${dn:-?}"
    else
        echo "WARN: [$variant] 找不到 apksigner，跳过签名校验"
    fi
}

: >"$WORK_DIR/summary.tsv"
check_apk "$release_apk" release
if [ -f "$debug_apk" ]; then
    check_apk "$debug_apk" debug
fi
printf '%s\t%s\t%s\n' release "$(basename "$release_apk")" "$(wc -c <"$release_apk" | tr -d ' ')" | tee -a "$WORK_DIR/summary.tsv"
if [ -f "$debug_apk" ]; then
    printf '%s\t%s\t%s\n' debug "$(basename "$debug_apk")" "$(wc -c <"$debug_apk" | tr -d ' ')" | tee -a "$WORK_DIR/summary.tsv"
fi

echo "==== 8. 归档 ===="
cp "$release_apk" "$ART_DIR/"
if [ -f "$debug_apk" ]; then cp "$debug_apk" "$ART_DIR/"; fi
if [ -f "out/mapping/mapping-${VERSION_NAME}.txt" ]; then
    cp "out/mapping/mapping-${VERSION_NAME}.txt" "$ART_DIR/"
elif [ -f "manager/build/outputs/mapping/release/mapping.txt" ]; then
    cp "manager/build/outputs/mapping/release/mapping.txt" "$ART_DIR/mapping-${VERSION_NAME}.txt"
fi
cp "$WORK_DIR/summary.tsv" "$ART_DIR/summary.tsv"
cp "$build_log" "$ART_DIR/gradle-assemble.log" || true
cat >"$ART_DIR/VERSION.txt" <<EOF
project=RikkaApps/Shizuku
ref=${SHIZUKU_REF}
tag=${head_tag:-}
commit=${GIT_COMMIT}
versionName=${VERSION_NAME}
versionCode=${VERSION_CODE}
appId=${APP_ID}
compileSdk=${COMPILE_SDK}
buildTools=${BUILD_TOOLS_VER}
minSdk=${MIN_SDK}
targetSdk=${TARGET_SDK}
ndk=${NDK_VER}
gradle=${GRADLE_VER}
agp=${AGP_VER}
kotlin=${KOTLIN_VER}
jdk=$(java -version 2>&1 | sed -n '1p')
signing=release 变体（R8 混淆）+ Android debug keystore（上游 signing.properties 未提供时的 fallback）
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
if command -v sha256sum >/dev/null 2>&1; then
    ( cd "$ART_DIR" && sha256sum -- *.apk >sha256sums.txt )
fi
ls -l "$ART_DIR"
cat "$ART_DIR/summary.tsv"
echo "PASS: Shizuku ${SHIZUKU_REF}（versionName=${VERSION_NAME}, versionCode=${VERSION_CODE}）构建完成，APK 全部验活"
