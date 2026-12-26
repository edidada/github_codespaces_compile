#!/bin/bash
# OpenROAD（The-OpenROAD-Project/OpenROAD，开源 RTL-to-GDSII 数字后端 EDA）
# Linux x86_64 源码编译。
#
# 上游现状（2026-12）：CMake 构建已于 2026-11-01 移除，Bazel 是唯一构建系统。
# 构建流程：
#   - 默认浅克隆上游 master（可用 OPENROAD_REF 指定 tag/branch），带 OpenSTA 子模块；
#   - 使用上游 etc/DependencyInstaller.sh 安装基础库、XCB 运行时库与 bazelisk；
#   - 按上游 Release Packages 工作流同款命令，用 Bazel + 公共 Buildbarn 只读缓存：
#       bazelisk build --config=opt --//:platform=gui //:openroad \
#         //openroad/gui:desktop_entry //openroad/web:third_party_licenses
#       bazelisk build --config=release //docs:man_pages
#     （二进制版本通过 OPENROAD_VERSION 注入，避免浅克隆缺少 tag 历史）；
#   - 复用上游 packaging/release/stage-payload.sh 与 package-tarball.sh 生成
#     openroad-<version>-linux-x86_64.tar.gz（含 man 手册、GUI 桌面项与许可证）；
#   - 冒烟：解包安装后 ldd 无缺失库、openroad -version 匹配、Tcl 中
#     ord::openroad_version 与 man 查询、无头 Qt GUI（offscreen）gui::enabled；
#   - 最后输出 tar.gz + 校验和 + 构建信息。
set -euo pipefail

OPENROAD_GIT_URL="${OPENROAD_GIT_URL:-https://github.com/The-OpenROAD-Project/OpenROAD.git}"
OPENROAD_REF="${OPENROAD_REF:-master}"
OPENROAD_VERSION="${OPENROAD_VERSION:-}"

NAME='openroad'
WORK_DIR="$PWD/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/OpenROAD"
STAGE_ROOT="$WORK_DIR/pkg"
DIST_DIR="$WORK_DIR/dist"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G  swap=$(free -g | awk '/^Swap:/{print $2}')G"
df -h / | sed -n '1,2p'
free -h | sed -n '1,2p'

echo "==== 1. 解析上游版本并取源码 ===="
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

if [[ -z "$OPENROAD_REF" ]]; then
    OPENROAD_REF='master'
fi
log "OPENROAD_REF = $OPENROAD_REF"
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$OPENROAD_REF" \
    --recurse-submodules --shallow-submodules "$OPENROAD_GIT_URL" "$SRC_DIR" \
    || die "git clone 失败：$OPENROAD_GIT_URL @ $OPENROAD_REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SUBMODULE_STATUS="$(git submodule status --recursive || true)"
printf '%s\n' "$SUBMODULE_STATUS" | sed 's/^/  /'
if printf '%s\n' "$SUBMODULE_STATUS" | grep -q '^-'; then
    die "OpenSTA 子模块未初始化"
fi
STA_COMMIT="$(git -C openroad/sta rev-parse HEAD 2>/dev/null || true)"
[ -n "$STA_COMMIT" ] || die "无法读取 openroad/sta 子模块提交"
for required in MODULE.bazel .bazelversion etc/DependencyInstaller.sh \
                packaging/release/stage-payload.sh packaging/release/package-tarball.sh; do
    [ -f "$required" ] || die "源码缺少 Bazel/打包所需文件：$required（openroad/sta 存在=$([ -d openroad/sta ] && echo yes || echo no)）"
done

if [[ -z "$OPENROAD_VERSION" ]]; then
    if printf '%s\n' "$OPENROAD_REF" | grep -Eq '^[0-9]{2}Q[1-4]$'; then
        OPENROAD_VERSION="$OPENROAD_REF"
    else
        OPENROAD_VERSION="0.0.0-dev.g${COMMIT:0:12}"
    fi
fi
export OPENROAD_VERSION
VER="$OPENROAD_VERSION"
log "commit=$COMMIT  sta_commit=$STA_COMMIT  version=$VER"

echo "==== 2. 安装 Bazel 构建依赖与 bazelisk ===="
sudo env DEBIAN_FRONTEND=noninteractive bash ./etc/DependencyInstaller.sh \
    >"$LOG_DIR/deps.log" 2>&1 || {
    tail -n 120 "$LOG_DIR/deps.log"
    die "DependencyInstaller.sh 安装依赖失败"
}
tail -n 30 "$LOG_DIR/deps.log" | sed 's/^/  /' || true
command -v bazelisk >/dev/null 2>&1 || die "bazelisk 未安装到 PATH"
bazelisk version >"$LOG_DIR/bazelisk-version.log" 2>&1 || {
    cat "$LOG_DIR/bazelisk-version.log"
    die "bazelisk version 失败"
}
cat "$LOG_DIR/bazelisk-version.log" | sed 's/^/  /'
echo "PASS: Bazel 依赖与 bazelisk 就绪（.bazelversion=$(cat .bazelversion)）"

echo "==== 3. Bazel 构建 man 手册与 OpenROAD（GUI 完整版，-c opt + ThinLTO）===="
build_start="$(date -u +%s)"
set +e
# 上游 Release Packages 工作流顺序：先用 --config=release（含 --stamp）构建
# man 页，切换配置前把产物拷出；最后用 --config=opt 构建 GUI 二进制，
# 保证 bazel-bin 指向二进制所在配置的输出目录。
bazelisk build \
    --config=release \
    --disk_cache= \
    --remote_download_outputs=toplevel \
    //docs:man_pages \
    >"$LOG_DIR/bazel-docs.log" 2>&1
rc_docs=$?
if [ "$rc_docs" -eq 0 ]; then
    bazelisk build \
        --config=opt \
        --disk_cache= \
        --remote_download_outputs=toplevel \
        --//:platform=gui \
        //:openroad \
        //openroad/gui:desktop_entry \
        //openroad/web:third_party_licenses \
        >"$LOG_DIR/bazel-build.log" 2>&1
    rc_build=$?
else
    rc_build=1
fi
set -e
build_end="$(date -u +%s)"
build_seconds=$((build_end - build_start))
echo "INFO: bazel docs exit=${rc_docs} binary exit=${rc_build} elapsed=${build_seconds}s"
df -h / | sed -n '1,2p'
free -h | sed -n '1,2p'

if [ "$rc_docs" -ne 0 ]; then
    tail -n 180 "$LOG_DIR/bazel-docs.log"
    die "Bazel 构建 man 手册失败（exit=${rc_docs}）"
fi
if [ "$rc_build" -ne 0 ]; then
    tail -n 180 "$LOG_DIR/bazel-build.log"
    die "Bazel 构建 OpenROAD 失败（exit=${rc_build}）"
fi
tail -n 12 "$LOG_DIR/bazel-docs.log" | sed 's/^/  /' || true
tail -n 20 "$LOG_DIR/bazel-build.log" | sed 's/^/  /' || true

MAN_SRC="$WORK_DIR/man"
rm -rf "$MAN_SRC"
mkdir -p "$MAN_SRC"
for d in cat html; do
    [ -d "bazel-bin/docs/$d" ] || die "Bazel 输出缺少 bazel-bin/docs/$d"
    cp -rL "bazel-bin/docs/$d" "$MAN_SRC/$d"
    chmod -R u+w "$MAN_SRC/$d"
done
BIN_PATH='bazel-bin/openroad/openroad'
[ -x "$BIN_PATH" ] || die "构建输出缺少可执行文件 $BIN_PATH"
for output in \
    bazel-bin/openroad/gui/openroad.desktop \
    bazel-bin/openroad/web/bundle/THIRD_PARTY_LICENSES.txt; do
    [ -e "$output" ] || die "构建输出缺少 $output"
done
ls -lh "$BIN_PATH" | sed 's/^/  /'
echo "PASS: Bazel 构建完成，耗时 ${build_seconds}s"

echo "==== 4. 复用上游发布脚本打包 tar.gz ===="
rm -rf "$STAGE_ROOT" "$DIST_DIR"
RELEASE_VERSION="$VER" STAGE_ROOT="$STAGE_ROOT" DIST_DIR="$DIST_DIR" \
    MAN_CAT_SRC="$MAN_SRC/cat" MAN_HTML_SRC="$MAN_SRC/html" \
    bash packaging/release/stage-payload.sh >"$LOG_DIR/stage-payload.log" 2>&1 || {
    tail -n 120 "$LOG_DIR/stage-payload.log"
    die "stage-payload.sh 失败"
}
STAGE_ROOT="$STAGE_ROOT" DIST_DIR="$DIST_DIR" \
    bash packaging/release/package-tarball.sh >"$LOG_DIR/package-tarball.log" 2>&1 || {
    tail -n 120 "$LOG_DIR/package-tarball.log"
    die "package-tarball.sh 失败"
}
tail -n 20 "$LOG_DIR/package-tarball.log" | sed 's/^/  /' || true
TARBALL="$DIST_DIR/openroad-${VER}-linux-x86_64.tar.gz"
[ -f "$TARBALL" ] || die "未生成预期压缩包：$TARBALL"
PKG_SIZE="$(du -h "$TARBALL" | awk '{print $1}')"
echo "PASS: 生成 $TARBALL（$PKG_SIZE）"

echo "==== 5. 冒烟测试（解包到 / 后按发布包布局运行）===="
tar -tzf "$TARBALL" >"$LOG_DIR/tarball-contents.log"
for expected in \
    usr/bin/openroad \
    usr/share/applications/openroad.desktop \
    usr/share/openroad/gui/icon.png \
    usr/share/openroad/man/cat \
    usr/share/openroad/man/html \
    usr/share/doc/openroad/copyright \
    usr/share/licenses/openroad/THIRD-PARTY-NOTICES; do
    grep -qE "^${expected}(/|$)" "$LOG_DIR/tarball-contents.log" \
        || die "压缩包缺少 $expected"
done
echo "PASS: 压缩包文件布局完整"

sudo tar --no-overwrite-dir -xzf "$TARBALL" -C /
INSTALLED_BIN='/usr/bin/openroad'
[ -x "$INSTALLED_BIN" ] || die "解包后未找到 $INSTALLED_BIN"

ldd "$INSTALLED_BIN" >"$LOG_DIR/ldd.log" 2>&1 || true
cat "$LOG_DIR/ldd.log" | sed 's/^/  /'
if grep -q 'not found' "$LOG_DIR/ldd.log"; then
    die "OpenROAD 二进制存在缺失的动态库"
fi
echo "PASS: ldd 无缺失库"

"$INSTALLED_BIN" -version >"$LOG_DIR/version.log" 2>&1 || {
    cat "$LOG_DIR/version.log"
    die "openroad -version 执行失败"
}
cat "$LOG_DIR/version.log" | sed 's/^/  /'
ACTUAL_VERSION="$(awk 'NR == 1 { gsub(/[[:space:]]+/, ""); print }' "$LOG_DIR/version.log")"
[ "$ACTUAL_VERSION" = "$VER" ] \
    || die "openroad -version 返回 '$ACTUAL_VERSION'，预期 '$VER'"
echo "PASS: openroad -version 匹配 $VER"

cat >"$WORK_DIR/cli-smoke.tcl" <<'EOF'
set ver [string trim [ord::openroad_version]]
if { $ver ne $::env(EXPECTED_VERSION) } {
  puts stderr "ERROR: ord::openroad_version returned '$ver', expected '$::env(EXPECTED_VERSION)'"
  exit 1
}
puts "openroad_version=$ver"
man -no_pager openroad
puts "cli_smoke=ok"
EOF
EXPECTED_VERSION="$VER" "$INSTALLED_BIN" -no_init -no_splash -exit "$WORK_DIR/cli-smoke.tcl" \
    >"$LOG_DIR/cli-smoke.log" 2>&1 || {
    tail -n 80 "$LOG_DIR/cli-smoke.log"
    die "CLI Tcl 冒烟失败"
}
grep -q '^cli_smoke=ok' "$LOG_DIR/cli-smoke.log" || {
    tail -n 80 "$LOG_DIR/cli-smoke.log"
    die "CLI Tcl 冒烟未输出 cli_smoke=ok"
}
tail -n 5 "$LOG_DIR/cli-smoke.log" | sed 's/^/  /' || true
echo "PASS: CLI Tcl 版本与 man 手册查询正常"

GUI_MARKER="$WORK_DIR/gui-smoke.marker"
rm -f "$GUI_MARKER"
cat >"$WORK_DIR/gui-smoke.tcl" <<'EOF'
if { ![gui::enabled] } {
  puts stderr "ERROR: gui::enabled returned false"
  exit 1
}
set marker [open $::env(GUI_SMOKE_MARKER) "w"]
puts $marker "ok"
close $marker
exit 0
EOF
set +e
QT_QPA_PLATFORM=offscreen GUI_SMOKE_MARKER="$GUI_MARKER" \
    timeout 120 "$INSTALLED_BIN" -gui -no_init -no_settings -exit "$WORK_DIR/gui-smoke.tcl" \
    >"$LOG_DIR/gui-smoke.log" 2>&1
gui_rc=$?
set -e
if [ "$gui_rc" -ne 0 ]; then
    tail -n 100 "$LOG_DIR/gui-smoke.log"
    die "无头 GUI 冒烟失败（exit=${gui_rc}）"
fi
[ -f "$GUI_MARKER" ] || {
    tail -n 100 "$LOG_DIR/gui-smoke.log"
    die "无头 GUI 冒烟未生成 marker"
}
grep -q '^ok$' "$GUI_MARKER" || die "GUI 冒烟 marker 内容异常"
tail -n 10 "$LOG_DIR/gui-smoke.log" | sed 's/^/  /' || true
echo "PASS: 无头 GUI（offscreen）gui::enabled 为真"

echo "==== 6. 归档产物与元数据 ===="
cp "$TARBALL" "$ART_DIR/"
cp "$LOG_DIR/ldd.log" "$ART_DIR/ldd.txt"
cp "$LOG_DIR/version.log" "$ART_DIR/version-output.txt"
cp "$LOG_DIR/cli-smoke.log" "$ART_DIR/cli-smoke.log"
cp "$LOG_DIR/gui-smoke.log" "$ART_DIR/gui-smoke.log"
printf '%s\n' "$VER" >"$ART_DIR/version.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/commit.txt"
printf 'ref=%s\ncommit=%s\nversion=%s\nsta_commit=%s\n' \
    "$OPENROAD_REF" "$COMMIT" "$VER" "$STA_COMMIT" >"$ART_DIR/revision.txt"
cat >"$ART_DIR/BUILD_INFO.txt" <<EOF
project=The-OpenROAD-Project/OpenROAD (OpenROAD)
repo=${OPENROAD_GIT_URL}
ref=${OPENROAD_REF}
commit=${COMMIT}
sta_commit=${STA_COMMIT}
version=${VER}
build_system=Bazel $(cat .bazelversion) via bazelisk
build_config=--config=opt --//:platform=gui (binary), --config=release (docs)
package=openroad-${VER}-linux-x86_64.tar.gz
smoke=ldd 无缺失库 + openroad -version + CLI Tcl(ord::openroad_version/man) + offscreen GUI(gui::enabled)
build_seconds=${build_seconds}
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
(
    cd "$ART_DIR"
    sha256sum "openroad-${VER}-linux-x86_64.tar.gz" > SHA256SUMS.txt
)
cat "$ART_DIR/SHA256SUMS.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
du -sh "$ART_DIR" | sed 's/^/  /'
echo "PASS: OpenROAD ${VER} 构建完成（commit=${COMMIT}）"
