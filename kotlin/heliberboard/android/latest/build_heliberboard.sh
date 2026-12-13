#!/bin/bash
# HeliBoard 输入法（HeliBorg/HeliBoard，GPL-3.0）Android APK 构建。
#
# 上游：https://github.com/HeliBorg/HeliBoard
# 上游自己的 CI（.github/workflows/build-debug-apk.yml）就是 JDK 17 + ubuntu-latest +
# `./gradlew assembleDebug`，产物 app/build/outputs/apk/debug/*-debug*.apk。
# 本脚本照抄这条命令，只额外把「验活」和「打包」补齐。
#
# 从 build.gradle.kts / app/build.gradle.kts 实测到的约束（2026-12，main 分支）：
#   Gradle 9.7.1-bin（wrapper 里钉了 distributionSha256Sum，别关校验）
#   AGP 9.1.1 / Kotlin 2.4.0
#   compileSdk = 37，minSdk = 21，targetSdk = 37
#   ndkVersion = "28.0.13004108"，JNI 走 ndkBuild（app/src/main/jni/Android.mk）四个 ABI
#   debug 变体：isMinifyEnabled = true，applicationIdSuffix = ".debug"，
#               并显式丢弃 main_ro.dict（上游为了压到 GitHub 25 MB 上限）
#   输出文件名被 androidComponents 改写成 HeliBoard_<versionName>-debug.apk
#
# 因此必须准备：platforms;android-37、build-tools;37.0.0、ndk;28.0.13004108。
# ndk 装不上时（新版本没进稳定通道）先 WARN，交给 AGP 自动下载兜底；判据是编出来的 APK。
#
# 版本选择：latest 分支默认取「最新稳定 tag」（v4.2 这种纯数字），跳过 v4.3-beta2 之类预发布；
# 想编预发布就显式传 HELIBOARD_TAG=v4.3-beta2。
set -euo pipefail

HELIBOARD_TAG="${HELIBOARD_TAG:-}"
HELIBOARD_GIT_URL="${HELIBOARD_GIT_URL:-https://github.com/HeliBorg/HeliBoard.git}"

WORK_DIR="${WORK_DIR:-${REPOSITORY_ROOT:-$PWD}/_heliberboard_build}"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/HeliBoard"

hb_die() {
    echo "FATAL: $*" >&2
    exit 1
}

# $1 比 $2 新 -> 0。只认点分数字（入参已剥掉 v 前缀）。Bash 3.2 兼容，不用 mapfile。
hb_newer() {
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
else
    sw_vers 2>/dev/null || true
fi
echo "bash: $BASH_VERSION"
command -v java >/dev/null 2>&1 || hb_die "找不到 java：上游 CI 用的 JDK 17，workflow 里要有 actions/setup-java"
java -version 2>&1 | sed -n '1p'
SDK_ROOT="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[ -n "$SDK_ROOT" ] || hb_die "ANDROID_HOME / ANDROID_SDK_ROOT 未设置（workflow 里用 android-actions/setup-android）"
[ -d "$SDK_ROOT" ] || hb_die "ANDROID_HOME 指向的目录不存在：$SDK_ROOT"
echo "ANDROID_HOME=$SDK_ROOT"

echo "==== 1. 基础依赖 ===="
if command -v apt-get >/dev/null 2>&1; then
    sudo apt-get update -qq
    sudo apt-get install -y -qq git curl unzip ca-certificates
fi
for p in git curl unzip; do
    command -v "$p" >/dev/null 2>&1 || hb_die "缺少 $p"
done
git --version | sed -n '1p'

echo "==== 2. 解析版本 ===="
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"
if [ -z "$HELIBOARD_TAG" ]; then
    git ls-remote --tags "$HELIBOARD_GIT_URL" \
        | sed -n 's#.*refs/tags/\([^{}]*\)$#\1#p' \
        >"$WORK_DIR/tags-all.txt" || true
    # 只留 vX.Y[.Z] 这种纯数字稳定版；v4.3-beta2 / alpha 全部排除
    sed -n 's/^v\([0-9][0-9]*\(\.[0-9][0-9]*\)*\)$/\1/p' "$WORK_DIR/tags-all.txt" >"$WORK_DIR/tags-stable.txt" || true
    [ -s "$WORK_DIR/tags-stable.txt" ] || hb_die "上游 tag 里挑不出 vX.Y 形式的稳定版"
    echo "INFO: 稳定候选：$(tr '\n' ' ' <"$WORK_DIR/tags-stable.txt")"
    best=""
    while IFS= read -r t; do
        [ -n "$t" ] || continue
        if [ -z "$best" ] || hb_newer "$t" "$best"; then best="$t"; fi
    done <"$WORK_DIR/tags-stable.txt"
    HELIBOARD_TAG="v$best"
    echo "INFO: latest 解析结果 = $HELIBOARD_TAG"
else
    echo "INFO: 固定版本 = $HELIBOARD_TAG"
fi

git clone --quiet --depth=1 --branch "$HELIBOARD_TAG" "$HELIBOARD_GIT_URL" "$SRC_DIR" \
    || hb_die "git clone 失败：$HELIBOARD_GIT_URL @ $HELIBOARD_TAG"
cd "$SRC_DIR"
head_tag="$(git describe --tags --exact-match HEAD 2>/dev/null || true)"
echo "PASS: 源码就位 tag=${head_tag:-$HELIBOARD_TAG} commit=$(git rev-parse --short HEAD)"

echo "==== 3. 读工程约束（不硬编码版本号）===="
APP_GRADLE="app/build.gradle.kts"
[ -f "$APP_GRADLE" ] || hb_die "没有 $APP_GRADLE，工程结构和预期不符"
COMPILE_SDK="$(sed -n 's/^[[:space:]]*compileSdk[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$APP_GRADLE" | sed -n '1p')"
MIN_SDK="$(sed -n 's/^[[:space:]]*minSdk[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$APP_GRADLE" | sed -n '1p')"
TARGET_SDK="$(sed -n 's/^[[:space:]]*targetSdk[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$APP_GRADLE" | sed -n '1p')"
NDK_VER="$(sed -n 's/^[[:space:]]*ndkVersion[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$APP_GRADLE" | sed -n '1p')"
VERSION_NAME="$(sed -n 's/^[[:space:]]*versionName[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$APP_GRADLE" | sed -n '1p')"
VERSION_CODE="$(sed -n 's/^[[:space:]]*versionCode[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$APP_GRADLE" | sed -n '1p')"
APP_ID="$(sed -n 's/^[[:space:]]*applicationId[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$APP_GRADLE" | sed -n '1p')"
GRADLE_VER="$(sed -n 's/.*gradle-\([0-9][0-9.]*\)-\(all\|bin\)\.zip.*/\1/p' gradle/wrapper/gradle-wrapper.properties | sed -n '1p')"
[ -n "$COMPILE_SDK" ] || hb_die "解析不到 compileSdk"
echo "INFO: compileSdk=$COMPILE_SDK minSdk=${MIN_SDK:-?} targetSdk=${TARGET_SDK:-?} ndk=${NDK_VER:-?}"
echo "INFO: appId=${APP_ID:-?} versionName=${VERSION_NAME:-?} versionCode=${VERSION_CODE:-?} gradle=${GRADLE_VER:-?}"
grep -E 'distributionUrl|distributionSha256Sum' gradle/wrapper/gradle-wrapper.properties || true
[ -d app/src/main/jni ] && echo "INFO: JNI 目录存在（ndkBuild，ABI: $(sed -n 's/.*abiFilters.addAll(listOf(\(.*\))).*/\1/p' "$APP_GRADLE" | sed -n '1p'))"

echo "==== 4. Android SDK 组件 ===="
sdkmanager_bin=""
for c in "$SDK_ROOT/cmdline-tools/latest/bin/sdkmanager" "$SDK_ROOT/tools/bin/sdkmanager"; do
    if [ -x "$c" ]; then sdkmanager_bin="$c"; break; fi
done
if [ -n "$sdkmanager_bin" ]; then
    echo "sdkmanager: $sdkmanager_bin"
    yes 2>/dev/null | "$sdkmanager_bin" --licenses >/dev/null 2>&1 || echo "WARN: licenses 批量接受未走通（可能已接受过）"
    for pkg in "platform-tools" "platforms;android-$COMPILE_SDK" "build-tools;$COMPILE_SDK.0.0"; do
        if "$sdkmanager_bin" --install "$pkg" >"$LOG_DIR/sdkmanager.log" 2>&1; then
            echo "PASS: 已装 $pkg"
        else
            echo "WARN: 装不上 $pkg，交给 AGP 自动下载兜底"
            tail -n 5 "$LOG_DIR/sdkmanager.log" || true
        fi
    done
    if [ -n "$NDK_VER" ]; then
        if "$sdkmanager_bin" --install "ndk;$NDK_VER" >"$LOG_DIR/sdkmanager-ndk.log" 2>&1; then
            echo "PASS: 已装 ndk;$NDK_VER"
        else
            echo "WARN: 装不上 ndk;$NDK_VER（约 1 GB），交给 AGP 自动下载兜底"
            tail -n 5 "$LOG_DIR/sdkmanager-ndk.log" || true
        fi
    fi
else
    echo "WARN: 没找到 sdkmanager，完全依赖 AGP 自动下载"
fi
ls -1 "$SDK_ROOT/ndk" 2>/dev/null || true

echo "==== 5. 编译：./gradlew assembleDebug（上游 CI 同一条命令）===="
[ -f gradlew ] || hb_die "仓库里没有 gradlew"
chmod +x gradlew
build_log="$LOG_DIR/gradle-assembleDebug.log"
if ! ./gradlew --no-daemon --console=plain --stacktrace assembleDebug >"$build_log" 2>&1; then
    echo "---- $build_log 末尾 120 行 ----"
    tail -n 120 "$build_log"
    hb_die "HeliBoard $HELIBOARD_TAG assembleDebug 失败"
fi
grep -E 'BUILD SUCCESSFUL in' "$build_log" | tail -n 1 | sed 's/^ */INFO: /'
echo "WARN 行数（仅统计，不判失败）：$(grep -c '^w: ' "$build_log" || true)"

echo "==== 6. 产物验活 ===="
apk_list="$WORK_DIR/apks.txt"
find app/build/outputs/apk -type f -name '*.apk' | sort >"$apk_list"
apk_count="$(wc -l <"$apk_list" | tr -d ' ')"
[ "$apk_count" -ge 1 ] || {
    find app/build/outputs -maxdepth 4 -type d | sort | head -n 30
    hb_die "assembleDebug 没产出 APK"
}
echo "INFO: 产出 $apk_count 个 APK"

aapt2=""
for e in $(ls -1 "$SDK_ROOT/build-tools" 2>/dev/null | sort | tail -n 3); do
    if [ -x "$SDK_ROOT/build-tools/$e/aapt2" ]; then aapt2="$SDK_ROOT/build-tools/$e/aapt2"; break; fi
done

printf '%-10s %-46s %12s %s\n' "variant" "apk" "bytes" "badging"
: >"$WORK_DIR/summary.tsv"
while IFS= read -r apk; do
    [ -n "$apk" ] || continue
    variant="$(basename "$(dirname "$apk")")"
    base="$(basename "$apk")"
    sz="$(wc -c <"$apk" | tr -d ' ')"
    [ "$sz" -gt 1048576 ] || hb_die "[$variant] $base 只有 $sz 字节，不像正经 APK"
    unzip -tq "$apk" >"$LOG_DIR/unzip-$variant.log" 2>&1 || hb_die "[$variant] $base zip 损坏"
    listing="$(unzip -l "$apk")"
    case "$listing" in *classes*.dex*) ;; *) hb_die "[$variant] 缺 classes*.dex" ;; esac
    case "$listing" in *AndroidManifest.xml*) ;; *) hb_die "[$variant] 缺 AndroidManifest.xml" ;; esac
    case "$listing" in *resources.arsc*) ;; *) hb_die "[$variant] 缺 resources.arsc" ;; esac
    # 原生输入法引擎：四个 ABI 的 libjni_latinime.so 都得在
    for abi in arm64-v8a armeabi-v7a x86 x86_64; do
        case "$listing" in
            *"lib/$abi/libjni_latinime.so"*) echo "PASS: [$variant] 含 lib/$abi/libjni_latinime.so" ;;
            *) hb_die "[$variant] 缺 lib/$abi/libjni_latinime.so（ndkBuild 没编出来？）" ;;
        esac
    done

    badge="-"
    if [ -n "$aapt2" ] && "$aapt2" dump badging "$apk" >"$LOG_DIR/badging-$variant.log" 2>&1; then
        pkg="$(sed -n "s/.*package: name='\([^']*\)'.*/\1/p" "$LOG_DIR/badging-$variant.log" | sed -n '1p')"
        vname="$(sed -n "s/.*versionName='\([^']*\)'.*/\1/p" "$LOG_DIR/badging-$variant.log" | sed -n '1p')"
        vcode="$(sed -n "s/.*versionCode='\([^']*\)'.*/\1/p" "$LOG_DIR/badging-$variant.log" | sed -n '1p')"
        mins="$(sed -n "s/.*sdkVersion:'\([^']*\)'.*/\1/p" "$LOG_DIR/badging-$variant.log" | sed -n '1p')"
        tgts="$(sed -n "s/.*targetSdkVersion:'\([^']*\)'.*/\1/p" "$LOG_DIR/badging-$variant.log" | sed -n '1p')"
        # debug 变体包名一定带 .debug 后缀
        case "$pkg" in
            "${APP_ID}.debug") ;;
            *) hb_die "[$variant] badging 包名 '$pkg' 不是 ${APP_ID}.debug" ;;
        esac
        case "$vname" in
            "$VERSION_NAME"*) ;;
            *) hb_die "[$variant] versionName '$vname' 对不上工程里的 $VERSION_NAME" ;;
        esac
        badge="pkg=$pkg versionName=$vname versionCode=${vcode:-?} sdk=${mins:-?}->${tgts:-?}"
        echo "PASS: [$variant] $base $badge"
    else
        echo "WARN: [$variant] aapt2 badging 不可用，只做了结构校验"
    fi
    printf '%s\t%s\t%s\t%s\n' "$variant" "$base" "$sz" "$badge" | tee -a "$WORK_DIR/summary.tsv"
done <"$apk_list"

echo "==== 7. 归档 ===="
cp "$apk_list" "$ART_DIR/apk-list.txt"
cp "$WORK_DIR/summary.tsv" "$ART_DIR/summary.tsv"
cp "$build_log" "$ART_DIR/gradle-assembleDebug.log" || true
while IFS= read -r apk; do
    [ -n "$apk" ] || continue
    variant="$(basename "$(dirname "$apk")")"
    cp "$apk" "$ART_DIR/heliberboard-${HELIBOARD_TAG}-${variant}.apk"
done <"$apk_list"
cat >"$ART_DIR/VERSION.txt" <<EOF
project=HeliBorg/HeliBoard
tag=${HELIBOARD_TAG}
commit=$(git rev-parse HEAD)
versionName=${VERSION_NAME}
versionCode=${VERSION_CODE}
appId=${APP_ID}.debug
compileSdk=${COMPILE_SDK}
minSdk=${MIN_SDK}
targetSdk=${TARGET_SDK}
ndk=${NDK_VER}
gradle=${GRADLE_VER}
jdk=$(java -version 2>&1 | sed -n '1p')
variant=debug（minify 开启，已剔除 main_ro.dict）
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
if command -v sha256sum >/dev/null 2>&1; then
    ( cd "$ART_DIR" && sha256sum -- *.apk >sha256sums.txt )
fi
ls -l "$ART_DIR"
cat "$ART_DIR/summary.tsv"
echo "PASS: HeliBoard ${HELIBOARD_TAG}（versionName=${VERSION_NAME}, compileSdk=${COMPILE_SDK}, minSdk=${MIN_SDK}）构建完成，$apk_count 个 APK 全部验活"
