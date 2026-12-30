#!/usr/bin/env bash
# TeamTalk Android 客户端（kittaaron/TTAndroidClient，Eclipse/ADT 旧工程）构建。
# 上游仓库只有 AndroidManifest.xml + src + res + libs（预编译 libspeex.so/netty.jar）
# 与 mgttlibs 库工程，没有 Gradle/Ant 构建脚本。
# 本脚本动态拉取 master 最新提交，在构建目录内生成最小 AGP 8 Gradle 工程（app + mgttlibs），
# 并为现代 android.jar 做必要源码兼容（android.util.FloatMath -> (float)Math），
# 使用 Android SDK + Gradle 8.9 编译并签名 Release APK，
# 最后用 apksigner/aapt2/unzip 做 APK 冒烟校验。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='teamtalk-android-client'
REPO_URL='https://github.com/kittaaron/TTAndroidClient.git'
BRANCH='master'
GRADLE_VERSION='8.9'
AGP_VERSION='8.7.3'

WORK_DIR="$(pwd)/_teamtalk_android_client_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/TTAndroidClient"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run() {
    local name="$1"; shift
    local logf="$LOG_DIR/${name}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${name}: $*"
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${name} 失败（exit=${rc}），日志末尾 ----" >&2
        tail -n 280 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
echo "system java=$(java -version 2>&1 | head -n 1 || true)"
for p in git curl unzip python3 tar gzip sha256sum java; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

# 选择与 Gradle 8.9 / AGP 8.7 兼容的 JDK（17 或 21）；runner 默认可能是 JDK 25
JAVA_HOME_FOUND=""
while IFS= read -r jbin; do
    hv="$("$jbin" -version 2>&1 | head -n 1 || true)"
    case "$hv" in
        *'"17.'*|*'"21.'*)
            JAVA_HOME_FOUND="$(dirname "$(dirname "$jbin")")"
            break
            ;;
    esac
done < <(find /usr/lib/jvm /opt/hostedtoolcache -maxdepth 5 -type f -path '*/bin/java' 2>/dev/null | sort)
if [ -z "$JAVA_HOME_FOUND" ]; then
    log "未找到 JDK 17/21，安装 openjdk-17-jdk-headless"
    run apt-update sudo apt-get update -qq
    run apt-java sudo apt-get install -y -qq --no-install-recommends openjdk-17-jdk-headless
    for cand in /usr/lib/jvm/java-17-openjdk-amd64 /usr/lib/jvm/java-17-openjdk; do
        if [ -x "$cand/bin/java" ]; then JAVA_HOME_FOUND="$cand"; break; fi
    done
fi
[ -n "$JAVA_HOME_FOUND" ] && [ -x "$JAVA_HOME_FOUND/bin/java" ] || die "无法准备 JDK 17/21"
export JAVA_HOME="$JAVA_HOME_FOUND"
export PATH="$JAVA_HOME/bin:$PATH"
log "JAVA_HOME=$JAVA_HOME ($(java -version 2>&1 | head -n 1))"

# 定位 Android SDK
SDK_DIR="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
if [ -z "$SDK_DIR" ] || [ ! -d "$SDK_DIR" ]; then
    for d in /usr/local/lib/android/sdk "$HOME/Android/Sdk" /opt/android-sdk /opt/android; do
        if [ -d "$d" ]; then SDK_DIR="$d"; break; fi
    done
fi
[ -d "$SDK_DIR" ] || die "未找到 Android SDK（ANDROID_HOME/ANDROID_SDK_ROOT 均不可用）"
log "Android SDK: $SDK_DIR"
ls -1 "$SDK_DIR" 2>/dev/null | sed -n '1,20p' || true

echo "==== 1. 拉取源码 ===="
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(date -u +%Y%m%d)-${SHORT_COMMIT}"
log "PASS: source ready branch=${BRANCH} commit=${SHORT_COMMIT}"

echo "==== 2. 选择/准备 Android SDK 平台与 build-tools ===="
COMPILE_SDK=""
for v in 35 34 33; do
    if [ -d "$SDK_DIR/platforms/android-$v" ]; then COMPILE_SDK="$v"; break; fi
done
SDKMANAGER="$(find "$SDK_DIR/cmdline-tools" -maxdepth 3 -type f -name sdkmanager 2>/dev/null | sort -V | tail -n 1 || true)"
if [ -z "$COMPILE_SDK" ]; then
    if [ -d "$SDK_DIR/platforms/android-36" ]; then
        COMPILE_SDK=36
    elif [ -n "$SDKMANAGER" ]; then
        run sdk-install-platform "$SDKMANAGER" --sdk_root="$SDK_DIR" "platforms;android-35" "build-tools;35.0.0"
        COMPILE_SDK=35
    else
        die "Android SDK 中没有 platforms/android-33..36 且找不到 sdkmanager"
    fi
fi
BT_VERSION="$(ls -1 "$SDK_DIR/build-tools" 2>/dev/null | sort -V | tail -n 1 || true)"
if [ -z "$BT_VERSION" ]; then
    [ -n "$SDKMANAGER" ] || die "没有 build-tools 且找不到 sdkmanager"
    run sdk-install-buildtools "$SDKMANAGER" --sdk_root="$SDK_DIR" "build-tools;35.0.0"
    BT_VERSION=35.0.0
fi
BT_DIR="$SDK_DIR/build-tools/$BT_VERSION"
[ -d "$BT_DIR" ] || die "build-tools 目录不存在: $BT_DIR"
log "compileSdk=$COMPILE_SDK buildTools=$BT_VERSION"

printf 'sdk.dir=%s\n' "$SDK_DIR" >"$SRC_DIR/local.properties"

echo "==== 3. 生成最小 Gradle 工程并修补旧源码 ===="
cat >"$SRC_DIR/settings.gradle" <<'EOF'
pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}
rootProject.name = 'teamtalk-android'
include ':mgandroid-teamtalk', ':mgttlibs'
EOF

cat >"$SRC_DIR/build.gradle" <<EOF
plugins {
    id 'com.android.application' version '${AGP_VERSION}' apply false
    id 'com.android.library' version '${AGP_VERSION}' apply false
}
EOF

cat >"$SRC_DIR/gradle.properties" <<'EOF'
org.gradle.jvmargs=-Xmx3g
org.gradle.parallel=false
android.useAndroidX=false
android.enableJetifier=false
android.nonTransitiveRClass=false
android.suppressUnsupportedCompileSdk=36
EOF

cat >"$SRC_DIR/mgttlibs/build.gradle" <<'EOF'
plugins { id 'com.android.library' }
android {
    namespace 'com.mogujie.im.libs'
    compileSdk project.findProperty('appCompileSdk').toString().toInteger()
    buildToolsVersion project.findProperty('appBuildTools').toString()
    defaultConfig { minSdk 21 }
    compileOptions {
        sourceCompatibility JavaVersion.VERSION_1_8
        targetCompatibility JavaVersion.VERSION_1_8
    }
    sourceSets {
        main {
            manifest.srcFile 'AndroidManifest.xml'
            java.srcDirs = ['src']
            res.srcDirs = ['res']
        }
    }
    lint { abortOnError false; checkReleaseBuilds false }
    useLibrary 'org.apache.http.legacy'
}
dependencies {
    api files('libs/android-support-v4.jar', 'libs/okhttp-1.3.0-jar-with-dependencies.jar')
}
EOF

cat >"$SRC_DIR/mgandroid-teamtalk/build.gradle" <<'EOF'
plugins { id 'com.android.application' }
android {
    namespace 'com.mogujie.tt'
    compileSdk project.findProperty('appCompileSdk').toString().toInteger()
    buildToolsVersion project.findProperty('appBuildTools').toString()
    defaultConfig {
        applicationId 'com.mogujie.tt'
        minSdk 21
        targetSdk 28
        versionCode 1
        versionName '1.0'
        ndk { abiFilters 'armeabi-v7a' }
    }
    compileOptions {
        sourceCompatibility JavaVersion.VERSION_1_8
        targetCompatibility JavaVersion.VERSION_1_8
    }
    sourceSets {
        main {
            manifest.srcFile 'AndroidManifest.xml'
            java.srcDirs = ['src']
            res.srcDirs = ['res']
            assets.srcDirs = ['assets']
            jniLibs.srcDirs = ['libs']
        }
    }
    buildTypes {
        release {
            minifyEnabled false
            signingConfig signingConfigs.debug
        }
    }
    lint { abortOnError false; checkReleaseBuilds false }
    useLibrary 'org.apache.http.legacy'
    packagingOptions {
        jniLibs { useLegacyPackaging = true }
    }
}
dependencies {
    implementation project(':mgttlibs')
    implementation files('libs/netty-3.6.6.Final.jar')
}
EOF

# 旧代码使用 api 23 已移除的 android.util.FloatMath；替换为等价 float 运算
python3 - "$SRC_DIR" <<'PY'
import os, re, sys
root = sys.argv[1]
count = 0
for mod in ('mgandroid-teamtalk', 'mgttlibs'):
    for dirpath, _, files in os.walk(os.path.join(root, mod, 'src')):
        for fn in files:
            if not fn.endswith('.java'):
                continue
            p = os.path.join(dirpath, fn)
            with open(p, 'r', encoding='utf-8', errors='replace') as f:
                s = f.read()
            if 'FloatMath' not in s:
                continue
            s2 = re.sub(r'^\s*import\s+android\.util\.FloatMath;\s*\n', '', s, flags=re.M)
            s2 = re.sub(r'\b(?:android\.util\.)?FloatMath\.', '(float)Math.', s2)
            if s2 != s:
                with open(p, 'w', encoding='utf-8') as f:
                    f.write(s2)
                count += 1
print(f'patched FloatMath in {count} Java files')

# 旧仓库有资源文件使用大写 .PNG 扩展名，Linux 上 aapt2 只识别小写扩展名；
# 另外 tt_show_head_toast_bg.9.PNG 实际并非合法 nine-patch（无 npTc 块），改为普通 .png。
renamed = []
for mod in ('mgandroid-teamtalk', 'mgttlibs'):
    for res_name in os.listdir(os.path.join(root, mod, 'res')) if os.path.isdir(os.path.join(root, mod, 'res')) else []:
        res_dir = os.path.join(root, mod, 'res', res_name)
        if not os.path.isdir(res_dir):
            continue
        for fn in os.listdir(res_dir):
            new = None
            if fn.endswith('.9.PNG'):
                new = fn[:-6] + '.png'
            elif fn.endswith('.PNG'):
                new = fn[:-4] + '.png'
            if new and new != fn:
                src = os.path.join(res_dir, fn)
                dst = os.path.join(res_dir, new)
                if os.path.exists(dst):
                    os.remove(dst)
                os.rename(src, dst)
                renamed.append((mod + '/res/' + res_name + '/' + fn, new))
print(f'renamed {len(renamed)} uppercase resource files: {renamed}')
PY

echo "==== 4. 下载 Gradle ${GRADLE_VERSION} ===="
GRADLE_HOME="$WORK_DIR/gradle-${GRADLE_VERSION}"
if [ ! -x "$GRADLE_HOME/bin/gradle" ]; then
    run gradle-download curl -fsSL --retry 3 -o "$WORK_DIR/gradle.zip" \
        "https://services.gradle.org/distributions/gradle-${GRADLE_VERSION}-bin.zip"
    run gradle-unzip unzip -q "$WORK_DIR/gradle.zip" -d "$WORK_DIR"
fi
[ -x "$GRADLE_HOME/bin/gradle" ] || die "Gradle 解压失败"
"$GRADLE_HOME/bin/gradle" --version | sed -n '1,12p'

echo "==== 5. Gradle assembleRelease ===="
export ANDROID_HOME="$SDK_DIR"
export ANDROID_SDK_ROOT="$SDK_DIR"
export GRADLE_USER_HOME="$WORK_DIR/gradle-home"
run gradle-build "$GRADLE_HOME/bin/gradle" --no-daemon --stacktrace \
    -p "$SRC_DIR" \
    -PappCompileSdk="$COMPILE_SDK" \
    -PappBuildTools="$BT_VERSION" \
    assembleRelease

APK="$(find "$SRC_DIR/mgandroid-teamtalk/build/outputs/apk/release" -maxdepth 1 -type f -name '*.apk' | sort | head -n 1 || true)"
[ -n "$APK" ] && [ -s "$APK" ] || die "未找到生成的 APK"
APK_SIZE="$(stat -c%s "$APK")"
[ "$APK_SIZE" -gt 100000 ] || die "APK 体积异常: $APK_SIZE"
log "PASS: 编译产物 APK ${APK} (${APK_SIZE} bytes)"

echo "==== 6. 冒烟：签名/清单/内容校验 ===="
APKSIGNER="$BT_DIR/apksigner"
AAPT2="$BT_DIR/aapt2"
[ -x "$APKSIGNER" ] || die "缺少 apksigner: $APKSIGNER"
[ -x "$AAPT2" ] || die "缺少 aapt2: $AAPT2"

run smoke-apksigner "$APKSIGNER" verify --verbose --print-certs "$APK"
run smoke-badging "$AAPT2" dump badging "$APK"
run smoke-unzip unzip -l "$APK"

grep -q 'Verifies' "$LOG_DIR/smoke-apksigner.log" || die "APK 签名校验失败"
grep -q "package: name='com.mogujie.tt'" "$LOG_DIR/smoke-badging.log" || die "APK 包名不是 com.mogujie.tt"
grep -qE 'classes[0-9]*\.dex' "$LOG_DIR/smoke-unzip.log" || die "APK 缺少 classes.dex"
grep -q 'lib/armeabi-v7a/libspeex.so' "$LOG_DIR/smoke-unzip.log" || die "APK 缺少 lib/armeabi-v7a/libspeex.so"
grep -q 'resources.arsc' "$LOG_DIR/smoke-unzip.log" || die "APK 缺少 resources.arsc"
if unzip -p "$APK" 'classes*.dex' | grep -aq 'Lcom/mogujie/tt/'; then
    log "PASS: classes.dex 包含 com.mogujie.tt 客户端类"
else
    die "classes.dex 未包含 com.mogujie.tt 客户端类"
fi
if unzip -p "$APK" 'classes*.dex' | grep -aq 'Lorg/jboss/netty/'; then
    log "PASS: classes.dex 包含 netty 依赖类（org.jboss.netty）"
else
    die "classes.dex 未包含 netty 依赖类"
fi
log "PASS: APK 签名、包名、classes.dex、netty 与 libspeex.so 校验通过"

echo "==== 7. 打包产物 ===="
PKG_NAME="${NAME}-${VERSION}"
PKG_ROOT="$WORK_DIR/pkg/$PKG_NAME"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp "$APK" "$PKG_ROOT/${NAME}-${VERSION}.apk"
printf '%s\n' "$VERSION" >"$PKG_ROOT/VERSION.txt"
printf '%s\n' "$COMMIT" >"$PKG_ROOT/COMMIT.txt"

{
    echo "==== apksigner verify ===="
    cat "$LOG_DIR/smoke-apksigner.log"
    echo "==== aapt2 dump badging ===="
    cat "$LOG_DIR/smoke-badging.log"
    echo "==== unzip -l ===="
    cat "$LOG_DIR/smoke-unzip.log"
    echo "==== gradle-build tail ===="
    tail -n 120 "$LOG_DIR/gradle-build.log"
} >"$ART_DIR/BUILD_SMOKE.log"

cp "$LOG_DIR/gradle-build.log" "$ART_DIR/build.log"
printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=kittaaron/TTAndroidClient (TeamTalk Android client)"
    echo "repo=${REPO_URL}"
    echo "branch=${BRANCH}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "java=$(java -version 2>&1 | head -n 1)"
    echo "gradle=${GRADLE_VERSION} agp=${AGP_VERSION}"
    echo "compile_sdk=${COMPILE_SDK} build_tools=${BT_VERSION}"
    echo "min_sdk=21 target_sdk=28 abi=armeabi-v7a"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "checks=gradle-assembleRelease,apksigner,manifest-package,dex-classes,netty,jni-libspeex"
} >"$ART_DIR/BUILD-INFO.txt"

git archive --format=tar --prefix="TTAndroidClient-${SHORT_COMMIT}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"

echo "==== 8. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,60p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: TeamTalk Android 客户端构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
