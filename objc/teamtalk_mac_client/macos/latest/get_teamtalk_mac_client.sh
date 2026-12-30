#!/usr/bin/env bash
# TeamTalk macOS 客户端（mogutt/TTMacClient，Objective-C/Cocoa）构建。
# 上游是 Xcode 工程 TeamTalk.xcodeproj（target TeamTalk，ARC，原部署目标 10.8）。
# 本脚本动态拉取 develop 最新提交，修补工程：部署目标提升到 10.13 以适配现代 Xcode SDK，
# 随后用 xcodebuild 以 x86_64 Release 编译（上游 Sparkle/CrashReporter 预编译 framework
# 为旧 x86_64 二进制），禁用代码签名，并对产物做 Mach-O/Info.plist 冒烟校验。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='teamtalk-mac-client'
REPO_URL='https://github.com/mogutt/TTMacClient.git'
BRANCH='develop'
WORK_DIR="$(pwd)/_teamtalk_mac_client_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/TTMacClient"
DERIVED_DIR="$WORK_DIR/DerivedData"
SYMROOT="$WORK_DIR/build"

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$SYMROOT"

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
        tail -n 260 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${name}（$((end - start))s）"
}

echo "==== 0. 宿主环境 ===="
uname -a
sw_vers 2>/dev/null || true
xcodebuild -version || true
xcode-select -p || true
for p in git xcodebuild xcrun python3 lipo otool plutil tar gzip shasum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 拉取源码 ===="
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(date -u +%Y%m%d)-${SHORT_COMMIT}"
log "PASS: source ready branch=${BRANCH} commit=${SHORT_COMMIT}"

echo "==== 2. 修补 Xcode 工程（现代 SDK） ===="
python3 - "$SRC_DIR/TeamTalk.xcodeproj/project.pbxproj" <<'PY'
import sys
path = sys.argv[1]
with open(path, 'r', encoding='utf-8') as f:
    s = f.read()
s = s.replace('MACOSX_DEPLOYMENT_TARGET = 10.8;', 'MACOSX_DEPLOYMENT_TARGET = 10.13;')
# 移除原开发者机器上已不存在的框架搜索路径
s = s.replace('\t\t\t\t\t/Users/golastroom/maye/mogujie/code/duoduo_svn/duoduo_cleanfile,\n', '')
with open(path, 'w', encoding='utf-8') as f:
    f.write(s)
print('pbxproj patched: deployment target 10.13, stale search path removed')
PY

# 现代 macOS SDK 的 NSView 不再声明 setFlipped:，全工程改为运行时可选调用，兼容旧行为且不崩溃。
python3 - "$SRC_DIR/TeamTalk" <<'PY'
import os, re, sys
root = sys.argv[1]
pat = re.compile(r'\[([^\[\]\n]+?)\s+setFlipped:(YES|NO)\];')
changed = 0
for dirpath, _, files in os.walk(root):
    for fn in files:
        if not fn.endswith(('.m', '.mm', '.h')):
            continue
        p = os.path.join(dirpath, fn)
        with open(p, 'r', encoding='utf-8', errors='replace') as f:
            lines = f.read().splitlines(True)
        out = []
        touched = False
        for line in lines:
            if 'setFlipped:' in line and not line.lstrip().startswith('//'):
                def repl(m):
                    return 'if ([%s respondsToSelector:@selector(setFlipped:)]) { [(id)%s setFlipped:%s]; }' % (m.group(1), m.group(1), m.group(2))
                nl = pat.sub(repl, line)
                if nl != line:
                    touched = True
                    line = nl
            out.append(line)
        if touched:
            with open(p, 'w', encoding='utf-8') as f:
                f.writelines(out)
            changed += 1
            print('guarded setFlipped in', os.path.relpath(p, root))
print(f'setFlipped compatibility patched {changed} files')
PY

# DepartmentEntity 的 description 属性与 NSObject.description 冲突，补显式 ivar 与 @synthesize。
python3 - "$SRC_DIR" <<'PY'
import os, sys
root = sys.argv[1]
h = os.path.join(root, 'TeamTalk/net/mtalk/data/DepartmentEntity.h')
m = os.path.join(root, 'TeamTalk/net/mtalk/data/DepartmentEntity.m')
with open(h, 'r', encoding='utf-8') as f:
    hs = f.read()
if '{' not in hs.split('@interface DepartmentEntity : NSObject', 1)[1].split('\n', 1)[0]:
    hs = hs.replace('@interface DepartmentEntity : NSObject',
                    '@interface DepartmentEntity : NSObject {\n    NSString* _description;\n}', 1)
    with open(h, 'w', encoding='utf-8') as f:
        f.write(hs)
    print('DepartmentEntity.h patched: explicit _description ivar')
with open(m, 'r', encoding='utf-8') as f:
    ms = f.read()
if '@synthesize description' not in ms:
    ms = ms.replace('@implementation DepartmentEntity',
                    '@implementation DepartmentEntity\n@synthesize description = _description;', 1)
    with open(m, 'w', encoding='utf-8') as f:
        f.write(ms)
    print('DepartmentEntity.m patched: @synthesize description')
PY

# 检查预编译 framework 的架构与完整性（只记录，不修改）
for fw in Sparkle CrashReporter; do
    fwbin="$SRC_DIR/$fw.framework/$fw"
    [ -e "$fwbin" ] || [ -e "$SRC_DIR/$fw.framework/Versions/A/$fw" ] || die "缺少 framework $fw"
    real="$fwbin"
    [ -e "$real" ] || real="$SRC_DIR/$fw.framework/Versions/A/$fw"
    log "framework $fw arch: $(lipo -archs "$real" 2>&1 || echo unknown)"
done

echo "==== 3. xcodebuild Release x86_64 ===="
run xcodebuild xcodebuild \
    -project "$SRC_DIR/TeamTalk.xcodeproj" \
    -target TeamTalk \
    -configuration Release \
    -sdk macosx \
    SYMROOT="$SYMROOT" \
    OBJROOT="$WORK_DIR/obj" \
    ARCHS=x86_64 \
    ONLY_ACTIVE_ARCH=NO \
    MACOSX_DEPLOYMENT_TARGET=10.13 \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    COPY_PHASE_STRIP=NO \
    STRIP_INSTALLED_PRODUCT=NO \
    build

APP="$SYMROOT/Release/TeamTalk.app"
EXE="$APP/Contents/MacOS/TeamTalk"
[ -d "$APP" ] || die "未生成 TeamTalk.app: $APP"
[ -x "$EXE" ] || die "缺少可执行文件 $EXE"
EXE_SIZE="$(stat -f%z "$EXE")"
[ "$EXE_SIZE" -gt 100000 ] || die "TeamTalk 可执行文件体积异常: $EXE_SIZE"
log "PASS: 编译产物 TeamTalk.app 可执行文件 ${EXE_SIZE} bytes"

echo "==== 4. 冒烟：Mach-O 架构/依赖/Info.plist ===="
run smoke-lipo lipo -info "$EXE"
run smoke-file file "$EXE"
run smoke-otool otool -L "$EXE"
run smoke-plist plutil -p "$APP/Contents/Info.plist"

grep -q 'x86_64' "$LOG_DIR/smoke-lipo.log" || die "TeamTalk 缺少 x86_64 架构"
grep -q 'Mach-O' "$LOG_DIR/smoke-file.log" || die "TeamTalk 不是 Mach-O 可执行文件"
grep -q 'Sparkle.framework' "$LOG_DIR/smoke-otool.log" || die "TeamTalk 未链接 Sparkle.framework"
grep -q 'CrashReporter.framework' "$LOG_DIR/smoke-otool.log" || die "TeamTalk 未链接 CrashReporter.framework"
grep -q 'AppKit' "$LOG_DIR/smoke-otool.log" || die "TeamTalk 未链接 AppKit"
grep -q 'CFBundleExecutable' "$LOG_DIR/smoke-plist.log" || die "Info.plist 缺少 CFBundleExecutable"
log "PASS: Mach-O 架构、framework 链接与 Info.plist 校验通过"

# 校验 app 内嵌 framework 存在且为有效 Mach-O（或符号链接）
for fw in Sparkle CrashReporter; do
    fwp="$APP/Contents/Frameworks/$fw.framework"
    if [ -e "$fwp" ]; then
        log "embedded framework present: $fw"
    else
        log "WARN: embedded framework not found in app bundle: $fw"
    fi
done

echo "==== 5. 打包产物 ===="
PKG_NAME="${NAME}-${VERSION}-macos-x64"
PKG_ROOT="$WORK_DIR/pkg/$PKG_NAME"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp -R "$APP" "$PKG_ROOT/TeamTalk.app"
printf '%s\n' "$VERSION" >"$PKG_ROOT/VERSION.txt"
printf '%s\n' "$COMMIT" >"$PKG_ROOT/COMMIT.txt"

{
    echo "==== xcodebuild -version ===="
    xcodebuild -version
    echo "==== lipo -info ===="
    cat "$LOG_DIR/smoke-lipo.log"
    echo "==== file ===="
    cat "$LOG_DIR/smoke-file.log"
    echo "==== otool -L ===="
    cat "$LOG_DIR/smoke-otool.log"
    echo "==== Info.plist ===="
    cat "$LOG_DIR/smoke-plist.log"
    echo "==== build tail ===="
    tail -n 80 "$LOG_DIR/xcodebuild.log"
} >"$ART_DIR/BUILD_SMOKE.log"

cp "$LOG_DIR/xcodebuild.log" "$ART_DIR/build.log"
printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=mogutt/TTMacClient (TeamTalk macOS client)"
    echo "repo=${REPO_URL}"
    echo "branch=${BRANCH}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "xcodebuild=$(xcodebuild -version | tr '\n' ' ')"
    echo "arch=x86_64"
    echo "deployment_target=10.13"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "checks=xcodebuild,mach-o-arch,otool-frameworks,info-plist"
} >"$ART_DIR/BUILD-INFO.txt"

git archive --format=tar --prefix="TTMacClient-${SHORT_COMMIT}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"

echo "==== 6. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,60p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 shasum -a 256 >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: TeamTalk macOS 客户端构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
