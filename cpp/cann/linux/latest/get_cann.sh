#!/usr/bin/env bash
# CANN（gitcode.com/cann/runtime）Linux x86_64 运行时源码构建。
# CANN 是华为昇腾异构计算架构，2025 年起在 GitCode 以 cann/* 系列仓库开源；
# 本脚本编译其核心运行时仓库 runtime：动态解析最新稳定 tag（vX.Y.Z），
# 从 CANN 官方镜像（ascend.devcloud.huaweicloud.com）下载与源码版本匹配的
# Ascend-cann-toolkit stable 安装包并安装到工作目录，再以 --build_host_only
# 执行 bash build.sh --pkg 生成 cann-npu-runtime_<cann版本>_linux-x86_64.run。
# 冒烟：校验 makeself 自解压包头与内嵌文件清单（libruntime/libascendcl）。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='cann'
REPO_URL='https://gitcode.com/cann/runtime.git'
MIRROR_BASE='https://ascend.devcloud.huaweicloud.com/artifactory/cann-run-mirror/software'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/runtime"
TOOLKIT_RUN="$WORK_DIR/toolkit.run"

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

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "gcc=$(gcc --version 2>&1 | head -n 1 || true)"
echo "cmake=$(cmake --version 2>&1 | head -n 1 || true)"
echo "python3=$(python3 --version 2>&1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git curl gcc g++ make cmake python3 tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 安装编译依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
    build-essential ca-certificates curl wget git file make cmake \
    ccache autoconf gperf libtool libtool-bin pkg-config patch \
    python3 python3-pip python3-dev unzip bzip2 xz-utils
sudo apt-get clean

echo "==== 2. 解析最新稳定版本并取源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
[ -n "$TAG" ] || die "无法从上游 tag 解析 CANN runtime 稳定版本"
log "最新稳定 tag=${TAG}"
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch "$TAG" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
SOURCE_VERSION="${TAG#v}"
CANN_VERSION="$(sed -n 's/.*set_cann_package(npu-runtime VERSION "\([0-9][0-9.]*\)").*/\1/p' version.cmake | head -n 1)"
[ -n "$CANN_VERSION" ] || CANN_VERSION="$SOURCE_VERSION"
log "PASS: source ready tag=${TAG} runtime_version=${CANN_VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 定位并安装配套 CANN toolkit（stable ${CANN_VERSION}） ===="
TOOLKIT_URL_FILE="$WORK_DIR/toolkit_url.txt"
run toolkit-locate python3 - "$CANN_VERSION" "$TOOLKIT_URL_FILE" "$MIRROR_BASE" <<'PY'
import re, sys, urllib.request

version, out_file, mirror_base = sys.argv[1], sys.argv[2], sys.argv[3]
base = mirror_base.rstrip('/') + '/legacy/'
target = f'Ascend-cann-toolkit_{version}_linux-x86_64.run'


def fetch(url):
    req = urllib.request.Request(url, headers={'User-Agent': 'Mozilla/5.0'})
    with urllib.request.urlopen(req, timeout=45) as resp:
        return resp.read().decode('utf-8', 'replace')


html = fetch(base)
stamps = sorted(set(re.findall(r'href="(\d+)/"', html)), reverse=True)
if not stamps:
    print('no timestamp directories found in', base, file=sys.stderr)
    sys.exit(1)

for idx, stamp in enumerate(stamps):
    if idx >= 80:
        break
    try:
        page = fetch(base + stamp + '/')
    except Exception as exc:  # noqa: BLE001
        print(f'warn: failed to fetch {stamp}: {exc}', file=sys.stderr)
        continue
    if f'href="{target}"' in page:
        url = base + stamp + '/' + target
        with open(out_file, 'w', encoding='utf-8') as f:
            f.write(url)
        print(f'found toolkit {target} at {stamp}: {url}', file=sys.stderr)
        sys.exit(0)

print(f'stable toolkit {target} not found in newest {min(len(stamps), 80)} mirror dirs', file=sys.stderr)
sys.exit(1)
PY
TOOLKIT_URL="$(cat "$TOOLKIT_URL_FILE")"
[ -n "$TOOLKIT_URL" ] || die "未解析到 toolkit 下载地址"
log "toolkit url=${TOOLKIT_URL}"
run toolkit-download curl -fL --retry 4 --retry-delay 5 -o "$TOOLKIT_RUN" "$TOOLKIT_URL"
[ -s "$TOOLKIT_RUN" ] || die "toolkit 安装包为空"
chmod +x "$TOOLKIT_RUN"
log "toolkit 下载完成大小 $(ls -lh "$TOOLKIT_RUN" | awk '{print $5}')"

TOOLKIT_PARENT="$WORK_DIR/ascend"
mkdir -p "$TOOLKIT_PARENT"
run toolkit-install "$TOOLKIT_RUN" --quiet --install --install-path="$TOOLKIT_PARENT"
rm -f "$TOOLKIT_RUN"
SET_ENV_FILE="$(find "$TOOLKIT_PARENT" -maxdepth 4 -name set_env.sh -print | head -n 1)"
[ -n "$SET_ENV_FILE" ] || { find "$TOOLKIT_PARENT" -maxdepth 3 -print | sed -n '1,80p' || true; die "toolkit 安装后未找到 set_env.sh"; }
ASCEND_INSTALL_PATH="$(dirname "$SET_ENV_FILE")"
[ -d "$ASCEND_INSTALL_PATH" ] || die "ASCEND_INSTALL_PATH 无效: $ASCEND_INSTALL_PATH"
set +u
source "$SET_ENV_FILE"
set -u
export ASCEND_INSTALL_PATH
log "PASS: toolkit 安装完成 ASCEND_INSTALL_PATH=${ASCEND_INSTALL_PATH}"

echo "==== 4. 编译 CANN runtime（host-only run 包） ===="
# 构建会自动从华为云 OBS/GitCode 下载第三方开源依赖（protobuf/json/abseil/csec 等），
# 不使用 device 侧编译器，仅构建 host 侧 runtime/ACL/维测组件。
run build bash build.sh --pkg --build_host_only -j"$(nproc)" \
    --ascend_install_path="$ASCEND_INSTALL_PATH"
RUN_PKG="$(find "$SRC_DIR/build_out" -maxdepth 1 -type f -name 'cann-npu-runtime_*.run' | head -n 1)"
[ -n "$RUN_PKG" ] && [ -s "$RUN_PKG" ] || die "未生成 cann-npu-runtime run 包: $SRC_DIR/build_out"
log "PASS: 生成 $(basename "$RUN_PKG") ($(ls -lh "$RUN_PKG" | awk '{print $5}'))"

echo "==== 5. 冒烟：run 包格式与内嵌文件清单 ===="
run smoke-file file "$RUN_PKG"
run smoke-hash sha256sum "$RUN_PKG"
[ "$(head -c 2 "$RUN_PKG")" = '#!' ] || die "run 包不是 makeself 自解压 shell 脚本"
run smoke-list bash "$RUN_PKG" --list
grep -Eq 'libruntime|libascendcl|runtime' "$LOG_DIR/smoke-list.log" || die "run 包清单中缺少 runtime 组件"
log "PASS: run 包自解压头与文件清单校验通过（$(wc -l < "$LOG_DIR/smoke-list.log") 项）"

echo "==== 6. 打包产物 ===="
RUN_PKG_NAME="$(basename "$RUN_PKG")"
cp "$RUN_PKG" "$ART_DIR/$RUN_PKG_NAME"
git archive --format=tar --prefix="${NAME}-runtime-${SOURCE_VERSION}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-runtime-${SOURCE_VERSION}-source.tar.gz"

{
    echo "==== file ===="
    cat "$LOG_DIR/smoke-file.log"
    echo "==== sha256sum ===="
    cat "$LOG_DIR/smoke-hash.log"
    echo "==== run package --list (head) ===="
    sed -n '1,160p' "$LOG_DIR/smoke-list.log"
    echo "==== build log tail ===="
    tail -n 100 "$LOG_DIR/build.log"
} >"$ART_DIR/BUILD_SMOKE.log"

printf '%s\n' "$SOURCE_VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=cann/runtime"
    echo "repo=${REPO_URL}"
    echo "ref=${TAG}"
    echo "source_version=${SOURCE_VERSION}"
    echo "cann_version=${CANN_VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "gcc=$(gcc --version | head -n 1)"
    echo "toolkit=${TOOLKIT_URL}"
    echo "artifact=${RUN_PKG_NAME}"
    echo "checks=src-build,toolkit-install,makeself-header,run-package-list-runtime"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 7. 产物校验 ===="
[ -s "$ART_DIR/$RUN_PKG_NAME" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-runtime-${SOURCE_VERSION}-source.tar.gz" ] || die "源码包为空"
tar -tzf "$ART_DIR/${NAME}-runtime-${SOURCE_VERSION}-source.tar.gz" | sed -n '1,20p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: CANN runtime 构建打包完成（source=${TAG} runtime=${CANN_VERSION} commit=${SHORT_COMMIT}）"
