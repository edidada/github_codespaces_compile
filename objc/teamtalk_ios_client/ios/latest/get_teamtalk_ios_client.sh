#!/usr/bin/env bash
# TeamTalk iOS 客户端（mgjdongxie/TTiOSClient，Objective-C/UIKit）构建。
# 上游是 Xcode 工程 TeamTalk.xcodeproj + 已提交的 CocoaPods Pods 工程（旧版 0.33 集成）。
# 本脚本动态拉取 develop 最新提交，修补工程：
#   - 部署目标 6.0 -> 12.0（现代 Xcode SDK 最低要求）
#   - Pods 工程里写死的 iPhoneOS7.1 SDK 框架路径改为 SDKROOT 相对路径
#   - 同步 Manifest.lock 以通过 "Check Pods Manifest.lock" 构建阶段
# 随后用 xcodebuild 以 iphonesimulator arm64 Release 分别编译 Pods 静态库与 TeamTalk.app，
# 禁用代码签名，并对产物做 Mach-O/Info.plist/符号 冒烟校验。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='teamtalk-ios-client'
REPO_URL='https://github.com/mgjdongxie/TTiOSClient.git'
BRANCH='develop'
WORK_DIR="$(pwd)/_teamtalk_ios_client_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/TTiOSClient"
OBJROOT="$WORK_DIR/obj"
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
for p in git xcodebuild xcrun python3 lipo otool plutil nm strings tar gzip shasum; do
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

echo "==== 2. 修补 Xcode / CocoaPods 工程（现代 SDK） ===="
python3 - "$SRC_DIR" <<'PY'
import os, re, sys
root = sys.argv[1]
app_pbx = os.path.join(root, 'TeamTalk/TeamTalk.xcodeproj/project.pbxproj')
pods_pbx = os.path.join(root, 'TeamTalk/Pods/Pods.xcodeproj/project.pbxproj')

for path in (app_pbx, pods_pbx):
    with open(path, 'r', encoding='utf-8') as f:
        s = f.read()
    s = s.replace('IPHONEOS_DEPLOYMENT_TARGET = 6.0;', 'IPHONEOS_DEPLOYMENT_TARGET = 12.0;')
    if path == pods_pbx:
        # 旧 Pods 工程把系统框架写死到 DEVELOPER_DIR/Platforms/.../iPhoneOS7.1.sdk/System/Library/Frameworks；
        # 现代 Xcode 需改成 SDKROOT 相对路径 System/Library/Frameworks/...（模拟器/真机 SDK 通用）。
        s = s.replace('Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS7.1.sdk/', '')
        s = s.replace('sourceTree = DEVELOPER_DIR;', 'sourceTree = SDKROOT;')
    with open(path, 'w', encoding='utf-8') as f:
        f.write(s)
    print('patched:', os.path.relpath(path, root))

# 同步 Manifest.lock 以避免 Check Pods Manifest.lock 失败
with open(os.path.join(root, 'TeamTalk/Podfile.lock'), 'r', encoding='utf-8') as f:
    lock = f.read()
with open(os.path.join(root, 'TeamTalk/Pods/Manifest.lock'), 'w', encoding='utf-8') as f:
    f.write(lock)
print('synced Pods/Manifest.lock')
PY

# 现代 clang 对 [(id)indicator setProgress:] 报多个候选方法歧义，
# 用显式协议声明精确方法签名（MBProgressHUD 原本就是动态向 indicator 发送 setProgress:）。
python3 - "$SRC_DIR" <<'PY'
import os, sys
root = sys.argv[1]
p = os.path.join(root, 'TeamTalk/Pods/MBProgressHUD/MBProgressHUD.m')
with open(p, 'r', encoding='utf-8') as f:
    s = f.read()
old = '[(id)indicator setProgress:progress];'
new = '[(id<MBProgressHUDProgressSetter>)indicator setProgress:progress];'
proto = '@protocol MBProgressHUDProgressSetter\n- (void)setProgress:(float)progress;\n@end\n\n'
if old in s:
    s = s.replace(old, new)
    if 'MBProgressHUDProgressSetter' not in s.split('@implementation')[0]:
        marker = '@implementation MBProgressHUD'
        if marker in s:
            s = s.replace(marker, proto + marker, 1)
    with open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print('patched MBProgressHUD.m progress setter dispatch')
else:
    print('MBProgressHUD.m already patched or pattern absent')
PY

# 现代 clang 对 _update[@"oldModel"/@"newModel"] 的 numberOfItemsInSection: 等消息发送
# 报多个候选方法歧义，统一强转为 PSTCollectionViewData *。
python3 - "$SRC_DIR" <<'PY'
import os, sys
root = sys.argv[1]
p = os.path.join(root, 'TeamTalk/Pods/PSTCollectionView/PSTCollectionView/PSTCollectionView.m')
with open(p, 'r', encoding='utf-8') as f:
    s = f.read()
orig = s
s = s.replace('_update[@"oldModel"]', '((PSTCollectionViewData *)_update[@"oldModel"])')
s = s.replace('_update[@"newModel"]', '((PSTCollectionViewData *)_update[@"newModel"])')
if s != orig:
    with open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print('patched PSTCollectionView.m model casts')
else:
    print('PSTCollectionView.m already patched or pattern absent')
PY

# 上游重构目录时从 DDCONSTANT.h 丢失了 SERVER_IP / SERVER_PORT 两个宏，
# LoginModule.m 引用它们会触发未声明标识符，并在 clang 中连锁产生大量伪块捕获错误；
# 按 95932c2 的原始定义补回（前缀头会统一导入该头文件）。
python3 - "$SRC_DIR" <<'PY'
import os, sys
root = sys.argv[1]
p = os.path.join(root, 'TeamTalk/IOSDuoduo/DDCONSTANT.h')
with open(p, 'r', encoding='utf-8') as f:
    s = f.read()
if '#define SERVER_IP' not in s:
    anchor = '#define IOSDuoduo_CONSTANT_h\n'
    defines = (
        '#define SERVER_IP                           @"122.225.68.125"\n'
        '#define SERVER_PORT                         9008\n'
    )
    if anchor in s:
        s = s.replace(anchor, anchor + '\n' + defines, 1)
        with open(p, 'w', encoding='utf-8') as f:
            f.write(s)
        print('restored SERVER_IP/SERVER_PORT in DDCONSTANT.h')
    else:
        raise SystemExit('cannot find IOSDuoduo_CONSTANT_h anchor in DDCONSTANT.h')
else:
    print('DDCONSTANT.h already defines SERVER_IP/SERVER_PORT')
PY

# ContactAvatarTools.ButtonSelectBlock 定义为 void(^)(int)，上游 block 字面量写成 NSInteger；
# 64 位下两者不兼容（硬错误），按 typedef 改为 int。
python3 - "$SRC_DIR" <<'PY'
import os, sys
root = sys.argv[1]
p = os.path.join(root, 'TeamTalk/IOSDuoduo/VC/ContactsViewController.m')
with open(p, 'r', encoding='utf-8') as f:
    s = f.read()
orig = s
s = s.replace('self.tools.block=^(NSInteger index){', 'self.tools.block=^(int index){')
if s != orig:
    with open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print('patched ContactsViewController.m ButtonSelectBlock signature')
else:
    print('ContactsViewController.m already patched or pattern absent')
PY

# ARC 下 objc_unretainedPointer/objc_unretainedObject 已被标记为不可用（硬错误），
# 将 AQ 视图框架中的旧式非托管转换统一替换为等价的 __bridge 桥接转换。
python3 - "$SRC_DIR" <<'PY'
import os, sys
root = sys.argv[1]
aq_dir = os.path.join(root, 'TeamTalk/IOSDuoduo/ThridFramework/AQ')
changed = []
for name in sorted(os.listdir(aq_dir)):
    if not name.endswith(('.m', '.h')):
        continue
    p = os.path.join(aq_dir, name)
    with open(p, 'r', encoding='utf-8') as f:
        s = f.read()
    orig = s
    s = s.replace('objc_unretainedPointer(', '(__bridge void *)(')
    s = s.replace('objc_unretainedObject(', '(__bridge id)(')
    if s != orig:
        with open(p, 'w', encoding='utf-8') as f:
            f.write(s)
        changed.append(name)
if changed:
    print('patched AQ bridge casts:', ', '.join(changed))
else:
    print('AQ bridge casts already patched or pattern absent')
PY

# 现代 clang 禁止直接把 IMP 当可变参数函数调用，需先强转为准确的原型再调用；
# AQGridView 通过 method_getImplementation 手工调用 -[UIView hitTest:withEvent:]。
python3 - "$SRC_DIR" <<'PY'
import os, sys
root = sys.argv[1]
p = os.path.join(root, 'TeamTalk/IOSDuoduo/ThridFramework/AQ/AQGridView.m')
with open(p, 'r', encoding='utf-8') as f:
    s = f.read()
old = ('\tMethod method = class_getInstanceMethod( [UIView class], @selector(hitTest:withEvent:) );\n'
       '\tIMP imp = method_getImplementation( method );\n'
       '\treturn ( (UIView *)imp(self, @selector(hitTest:withEvent:), point, event) ); // -[UIView hitTest:withEvent:]\n')
new = ('\tMethod method = class_getInstanceMethod( [UIView class], @selector(hitTest:withEvent:) );\n'
       '\tIMP imp = method_getImplementation( method );\n'
       '\ttypedef UIView *(*AQHitTestIMP)(id, SEL, CGPoint, UIEvent *);\n'
       '\treturn ( ((AQHitTestIMP)imp)(self, @selector(hitTest:withEvent:), point, event) ); // -[UIView hitTest:withEvent:]\n')
if old in s:
    s = s.replace(old, new, 1)
    with open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print('patched AQGridView.m IMP call cast')
else:
    print('AQGridView.m already patched or pattern absent')
PY

# 检查已提交的 Pods 源码与资源脚本是否齐全
for f in TeamTalk/TeamTalk.xcodeproj/project.pbxproj TeamTalk/Pods/Pods.xcodeproj/project.pbxproj \
         TeamTalk/Pods/Pods-resources.sh TeamTalk/Pods/Pods.xcconfig TeamTalk/TeamTalk-Info.plist; do
    [ -s "$SRC_DIR/$f" ] || die "缺少上游文件 $f"
done
FW_LIST_DEF='$(inherited) -Wno-error -Wno-error=return-type -Wno-error=implicit-function-declaration -Wno-error=int-conversion -Wno-error=incompatible-pointer-types -Wno-error=objc-method-access -Wno-error=implicit-int -Wno-error=incompatible-function-pointer-types'

echo "==== 3. 编译 Pods 静态库（iphonesimulator arm64 Release） ===="
run pods-build xcodebuild \
    -project "$SRC_DIR/TeamTalk/Pods/Pods.xcodeproj" \
    -target Pods \
    -configuration Release \
    -sdk iphonesimulator \
    SYMROOT="$SYMROOT" \
    OBJROOT="$OBJROOT" \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=NO \
    IPHONEOS_DEPLOYMENT_TARGET=12.0 \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    GCC_TREAT_WARNINGS_AS_ERRORS=NO \
    CLANG_ENABLE_MODULES=NO \
    OTHER_CFLAGS="$FW_LIST_DEF" \
    build

# 旧版 CocoaPods 的 Pods 聚合目标只归档 Pods-dummy.m，而 App 只链接 libPods.a；
# 将 7 个 Pod 静态库合并进 libPods.a，避免 App 链接时缺少 AFNetworking/FMDB 等符号。
PODS_SYMROOT="$SYMROOT/Release-iphonesimulator"
[ -d "$PODS_SYMROOT" ] || die "未生成 Pods 静态库目录: $PODS_SYMROOT"
POD_LIBS=("$PODS_SYMROOT"/libPods-*.a)
[ "${#POD_LIBS[@]}" -ge 7 ] || die "Pods 静态库数量不足: ${#POD_LIBS[@]}"
run pods-aggregate libtool -static -o "$PODS_SYMROOT/libPods.a" "${POD_LIBS[@]}"

echo "==== 4. 编译 TeamTalk.app（iphonesimulator arm64 Release） ===="
run app-build xcodebuild \
    -project "$SRC_DIR/TeamTalk/TeamTalk.xcodeproj" \
    -target TeamTalk \
    -configuration Release \
    -sdk iphonesimulator \
    SYMROOT="$SYMROOT" \
    OBJROOT="$OBJROOT" \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=NO \
    IPHONEOS_DEPLOYMENT_TARGET=12.0 \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    GCC_TREAT_WARNINGS_AS_ERRORS=NO \
    CLANG_ENABLE_MODULES=NO \
    OTHER_CFLAGS="$FW_LIST_DEF" \
    OTHER_LDFLAGS="-ObjC -lsqlite3 -framework CoreGraphics -framework ImageIO -framework MobileCoreServices -framework QuartzCore -framework Security -framework SystemConfiguration -framework UIKit -framework AssetsLibrary -framework MessageUI -framework CFNetwork" \
    build

APP="$SYMROOT/Release-iphonesimulator/TeamTalk.app"
EXE="$APP/TeamTalk"
[ -d "$APP" ] || die "未生成 TeamTalk.app: $APP"
[ -x "$EXE" ] || die "缺少可执行文件 $EXE"
EXE_SIZE="$(stat -f%z "$EXE")"
[ "$EXE_SIZE" -gt 100000 ] || die "TeamTalk 可执行文件体积异常: $EXE_SIZE"
log "PASS: 编译产物 TeamTalk.app 可执行文件 ${EXE_SIZE} bytes"

echo "==== 5. 冒烟：Mach-O 架构/依赖/Info.plist/符号 ===="
run smoke-lipo lipo -info "$EXE"
run smoke-file file "$EXE"
run smoke-otool otool -L "$EXE"
run smoke-plist plutil -p "$APP/Info.plist"
run smoke-nm nm -gU "$EXE"
run smoke-strings strings "$EXE"

grep -q 'arm64' "$LOG_DIR/smoke-lipo.log" || die "TeamTalk 缺少 arm64 架构"
grep -q 'Mach-O' "$LOG_DIR/smoke-file.log" || die "TeamTalk 不是 Mach-O 可执行文件"
grep -q 'UIKit' "$LOG_DIR/smoke-otool.log" || die "TeamTalk 未链接 UIKit"
grep -q 'Foundation' "$LOG_DIR/smoke-otool.log" || die "TeamTalk 未链接 Foundation"
grep -q 'CFBundleExecutable' "$LOG_DIR/smoke-plist.log" || die "Info.plist 缺少 CFBundleExecutable"
grep -q 'CFBundleIdentifier' "$LOG_DIR/smoke-plist.log" || die "Info.plist 缺少 CFBundleIdentifier"
# Release 构建会剥离外部符号表，nm 可能看不到 Objective-C 类符号；
# 改为检查 Mach-O 中 Objective-C 类元数据里的类名字符串。
grep -q 'DDAppDelegate' "$LOG_DIR/smoke-strings.log" || die "TeamTalk 未包含 DDAppDelegate 类元数据"
log "PASS: Mach-O 架构、UIKit/Foundation 链接、Info.plist 与类元数据校验通过"

echo "==== 6. 打包产物 ===="
PKG_NAME="${NAME}-${VERSION}-ios-arm64"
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
    echo "==== strings (DDAppDelegate) ===="
    grep -m 5 'DDAppDelegate' "$LOG_DIR/smoke-strings.log" || true
    echo "==== app-build tail ===="
    tail -n 80 "$LOG_DIR/app-build.log"
} >"$ART_DIR/BUILD_SMOKE.log"

cp "$LOG_DIR/pods-build.log" "$ART_DIR/pods-build.log"
cp "$LOG_DIR/app-build.log" "$ART_DIR/app-build.log"
printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=mgjdongxie/TTiOSClient (TeamTalk iOS client)"
    echo "repo=${REPO_URL}"
    echo "branch=${BRANCH}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "xcodebuild=$(xcodebuild -version | tr '\n' ' ')"
    echo "arch=arm64"
    echo "platform=iphonesimulator"
    echo "deployment_target=12.0"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "checks=xcodebuild,pods-static-lib,mach-o-arch,otool-uikit,info-plist,objc-class-metadata"
} >"$ART_DIR/BUILD-INFO.txt"

git archive --format=tar --prefix="TTiOSClient-${SHORT_COMMIT}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"

echo "==== 7. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,60p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 shasum -a 256 >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: TeamTalk iOS 客户端构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
