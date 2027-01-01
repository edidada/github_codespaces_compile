#!/usr/bin/env bash
# raea（shinyobjectz/raea，Render Anything Engine）Linux x86_64 源码构建。
# 上游为 Bun/TypeScript 渲染引擎，没有常规 build 脚本；按上游 release.yml
# 的 Linux 引擎流程，用 deploy/engine/pack.mjs 把 raea（SDK/skills/ui/library）、
# 运行时依赖、Bun 与渲染库（rays/frames）打进自包含发行包，并执行渲染冒烟：
#   1. 安装 FFmpeg/图形与编译依赖（与上游 release.yml 对齐）
#   2. 克隆 main，读取 package.json 版本
#   3. bun deploy/engine/pack.mjs deploy/out/ffmpeg 构建并内部冒烟渲染
#   4. 冒烟 `bin/raea help`，打包 deploy/out/raea.tar.gz 为发行 artifact
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='raea'
REPO_URL='https://github.com/shinyobjectz/raea.git'
BRANCH='main'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../../.." && pwd)"
WORK_DIR="$REPO_ROOT/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/raea"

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
        tail -n 260 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "PASS: ${name}（$((end - start))s）"
}

run_soft() {
    local name="$1"; shift
    local logf="$LOG_DIR/${name}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${name}: $*"
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    end="$(date -u +%s)"
    if [ "$rc" -ne 0 ]; then
        log "WARN: ${name} 失败（exit=${rc}，$((end - start))s），使用已有索引继续"
        tail -n 40 "$logf" || true
    else
        log "PASS: ${name}（$((end - start))s）"
    fi
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
bun --version
python3 --version
git --version
for p in git python3 bun tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 安装系统依赖（与上游 release.yml 对齐） ===="
APT_OPTS=(-o Acquire::ForceIPv4=true -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 \
    -o Acquire::Retries=3 -o DPkg::Lock::Timeout=300)
run_soft apt-update sudo timeout --kill-after=30 300 apt-get update -q "${APT_OPTS[@]}"
run apt-install sudo timeout --kill-after=60 900 apt-get install -y -q --no-install-recommends \
    "${APT_OPTS[@]}" \
    ffmpeg mesa-vulkan-drivers libasound2t64 libpipewire-0.3-0 bubblewrap socat \
    python3-venv python3-pip libavfilter-dev libavformat-dev libva-dev \
    build-essential pkg-config cmake curl ca-certificates

echo "==== 2. 取源码与版本 ===="
run clone git -c core.autocrlf=false clone --quiet --depth=1 --single-branch --branch "$BRANCH" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(python3 -c "import json; print(json.load(open('package.json'))['version'])")"
[ -n "$VERSION" ] || die "无法从 package.json 解析版本"
log "version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 构建自包含发行包（含渲染冒烟） ===="
# 上游 pack.mjs 的 three 精简白名单只保留 core/tsl/webgpu，漏掉 three 0.188 的
# build/three.nodes.js（three.webgpu.js / three.tsl.js 会导入它），导致渲染冒烟
# 报 "Could not resolve: ./three.nodes.js"。补入 nodes 以保留该运行时文件。
PACK_PATCH_FILE="$SRC_DIR/deploy/engine/pack.mjs"
python3 - "$PACK_PATCH_FILE" <<'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
s = p.read_text(encoding="utf-8")
old = r"three: /^(build\/three\.(core|tsl|webgpu)\.js|examples\/jsm\/(?!libs\/(draco|basis)\/).*)$/,"
new = r"three: /^(build\/three\.(core|tsl|webgpu|nodes)\.js|examples\/jsm\/(?!libs\/(draco|basis)\/).*)$/,"
if new not in s:
    assert old in s, "expected three whitelist not found in pack.mjs"
    p.write_text(s.replace(old, new, 1), encoding="utf-8")
print("patched pack.mjs three whitelist to keep build/three.nodes.js")
PY
git diff -- deploy/engine/pack.mjs > "$LOG_DIR/pack-patch.diff"
grep -Fq 'build\/three\.(core|tsl|webgpu|nodes)\.js' "$PACK_PATCH_FILE" || die "pack.mjs three 白名单补丁未生效"
mkdir -p deploy/out/ffmpeg
run pack bun deploy/engine/pack.mjs deploy/out/ffmpeg
ARCHIVE="$SRC_DIR/deploy/out/raea.tar.gz"
[ -f "$ARCHIVE" ] || die "未产出 deploy/out/raea.tar.gz"
[ -x "$SRC_DIR/deploy/out/raea/bin/raea" ] || die "缺少 deploy/out/raea/bin/raea"
tar -tzf "$ARCHIVE" > "$LOG_DIR/tarball-list.log"
grep -q '^raea/bin/raea$' "$LOG_DIR/tarball-list.log" || die "发行包缺少 raea/bin/raea"
grep -q '^raea/share/raea/sdk/cli.mjs$' "$LOG_DIR/tarball-list.log" || die "发行包缺少 raea/share/raea/sdk/cli.mjs"
grep -q '^raea/share/raea/bin/bun$' "$LOG_DIR/tarball-list.log" || die "发行包缺少捆绑 bun"

echo "==== 4. 冒烟校验（已构建发行包） ===="
run smoke-help "$SRC_DIR/deploy/out/raea/bin/raea" help
grep -qi 'raea' "$LOG_DIR/smoke-help.log" || { cat "$LOG_DIR/smoke-help.log" >&2; die "raea help 输出异常"; }
run smoke-version "$SRC_DIR/deploy/out/raea/bin/raea" --version
grep -Fq "$VERSION" "$LOG_DIR/smoke-version.log" || { cat "$LOG_DIR/smoke-version.log" >&2; die "raea --version 输出未包含版本 ${VERSION}"; }

echo "==== 5. 收集产物 ===="
cp "$ARCHIVE" "$ART_DIR/raea-${VERSION}-linux-x86_64.tar.gz"
{
    echo "==== raea help ===="
    cat "$LOG_DIR/smoke-help.log"
    echo "==== raea --version ===="
    cat "$LOG_DIR/smoke-version.log"
    echo "==== upstream pack.mjs patch (keep three.nodes.js) ===="
    cat "$LOG_DIR/pack-patch.diff"
    echo "==== pack render smoke (tail) ===="
    tail -n 80 "$LOG_DIR/pack.log"
    echo "==== tarball contents (head) ===="
    sed -n '1,80p' "$LOG_DIR/tarball-list.log"
    echo "PASS: raea self-contained bundle + render smoke + help/version verified"
} > "$ART_DIR/${NAME}-smoke.log"

cat > "$ART_DIR/VERSION.txt" <<EOF
project=shinyobjectz/raea
repo=${REPO_URL}
ref=${BRANCH}
version=${VERSION}
commit=${COMMIT}
short_commit=${SHORT_COMMIT}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
bun=$(bun --version)
artifact=$(basename "$ART_DIR/raea-${VERSION}-linux-x86_64.tar.gz")
EOF
printf '%s\n' "$COMMIT" > "$ART_DIR/COMMIT.txt"

echo "==== 6. 归档校验 ===="
[ -s "$ART_DIR/raea-${VERSION}-linux-x86_64.tar.gz" ] || die "raea 发行包为空"
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: raea 源码编译完成（version=${VERSION} commit=${SHORT_COMMIT}）"
