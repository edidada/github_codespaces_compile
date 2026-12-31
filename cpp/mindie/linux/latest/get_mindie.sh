#!/usr/bin/env bash
# MindIE-LLM（gitcode.com/Ascend/MindIE-LLM）Linux x86_64 源码构建。
# MindIE-LLM 是华为昇腾大模型推理引擎（Mulan PSL v2），C++ 核心 + Python 服务。
# 动态解析最新稳定 tag（X.Y.Z），浅克隆源码；在 Ubuntu 22.04 的 Python 3.10 venv 中
# 安装 CPU Torch 2.9.0 与 pybind11 等构建/运行依赖，由 setup.py 自动调用 build.sh
# 编译第三方开源库（zlib/abseil/protobuf/grpc/boost 等）与 C++ 源码，产出 mindie_llm wheel。
# libboundscheck 预取 GitHub 镜像并解压到 third_party/libboundscheck 以避开 Gitee 不稳定。
# 冒烟：安装 wheel，校验包内 libfoundation/libmindie_llm_utils/config_manager/grpc 等，
# 导入 mindie_llm、utils.env、connector.common.global_variables。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='mindie'
REPO_URL='https://gitcode.com/Ascend/MindIE-LLM.git'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/MindIE-LLM"
VENV_DIR="$WORK_DIR/venv"
DIST_DIR="$WORK_DIR/dist"
LIBBOUNDSCHECK_URL='https://codeload.github.com/openeuler-mirror/libboundscheck/tar.gz/refs/tags/v1.1.16'
LIBBOUNDSCHECK_SHA256='f5fb2679a46b71e39bab106814952a63310803e4424aa9a5a9b72a1f12d047d6'
TORCH_WHEEL_URL='https://download.pytorch.org/whl/cpu/torch-2.9.0%2Bcpu-cp310-cp310-manylinux_2_28_x86_64.whl'

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR" "$DIST_DIR"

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
for p in git curl gcc g++ make cmake python3 pip3 tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 安装编译依赖与 Python 虚拟环境 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
    build-essential ca-certificates curl wget git file make cmake ninja-build \
    ccache autoconf automake gperf libtool libtool-bin pkg-config libssl-dev \
    dos2unix patch unzip xz-utils bzip2 \
    python3 python3-pip python3-dev python3-venv python3-wheel
sudo apt-get clean

run venv-create python3 -m venv "$VENV_DIR"
run pip-upgrade "$VENV_DIR/bin/python" -m pip install --upgrade pip
# 构建期需要 setuptools/wheel、pybind11（CMake pybind11 --cmakedir）；
# 其余为 MindIE-LLM 运行期依赖，供最终 wheel 导入冒烟。
run pip-torch "$VENV_DIR/bin/python" -m pip install --no-cache-dir "$TORCH_WHEEL_URL"
run pip-install "$VENV_DIR/bin/python" -m pip install --no-cache-dir \
    'setuptools>=68.2.2' 'wheel' 'pybind11==3.0.1' 'posix_ipc==1.2.0' \
    'networkx>=3.3' 'pytz>=2024.2' 'numpy'
export VIRTUAL_ENV="$VENV_DIR"
export PATH="$VENV_DIR/bin:$PATH"
run pip-freeze "$VENV_DIR/bin/python" -m pip freeze
"$VENV_DIR/bin/python" - "$VENV_DIR" <<'PY'
import os, sys, torch
venv = os.path.realpath(sys.argv[1])
assert os.path.realpath(sys.prefix).startswith(venv), sys.prefix
print("python=" + sys.executable)
print("torch=" + torch.__version__)
print("torch_cxx11_abi=" + str(int(bool(torch.compiled_with_cxx11_abi()))))
PY

echo "==== 2. 解析最新稳定版本并取源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
[ -n "$TAG" ] || die "无法从上游 tag 解析 MindIE-LLM 稳定版本"
log "最新稳定 tag=${TAG}"
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch "$TAG" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$TAG"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 预取 libboundscheck 到 third_party/libboundscheck ===="
run libboundscheck-download curl -fL --retry 4 --retry-delay 5 \
    -o "$WORK_DIR/libboundscheck.tar.gz" "$LIBBOUNDSCHECK_URL"
ACTUAL_SHA="$(sha256sum "$WORK_DIR/libboundscheck.tar.gz" | awk '{print $1}')"
[ "$ACTUAL_SHA" = "$LIBBOUNDSCHECK_SHA256" ] \
    || die "libboundscheck 校验失败: ${ACTUAL_SHA}"
mkdir -p "$SRC_DIR/third_party/libboundscheck"
run libboundscheck-extract tar -xzf "$WORK_DIR/libboundscheck.tar.gz" \
    --strip-components=1 -C "$SRC_DIR/third_party/libboundscheck"
[ -f "$SRC_DIR/third_party/libboundscheck/Makefile" ] \
    || die "libboundscheck 解压后缺少 Makefile"
[ -f "$SRC_DIR/third_party/libboundscheck/src/securec.h" ] \
    || [ -f "$SRC_DIR/third_party/libboundscheck/include/securec.h" ] \
    || die "libboundscheck 解压后缺少头文件"
rm -f "$WORK_DIR/libboundscheck.tar.gz"
log "PASS: libboundscheck 已预置到 third_party/libboundscheck"

echo "==== 4. 构建 mindie_llm wheel（含第三方依赖与 C++ 源码） ===="
export MINDIE_LLM_VERSION_OVERRIDE="$VERSION"
export MAX_COMPILE_CORE_NUM="$(nproc)"
run build "$VENV_DIR/bin/python" -m pip wheel . --no-build-isolation --no-deps -w "$DIST_DIR"
WHL="$(find "$DIST_DIR" -maxdepth 1 -type f -name 'mindie_llm-*.whl' | head -n 1)"
[ -n "$WHL" ] && [ -s "$WHL" ] || die "未生成 mindie_llm wheel: $DIST_DIR"
log "PASS: 生成 wheel $(basename "$WHL") ($(ls -lh "$WHL" | awk '{print $5}'))"

echo "==== 5. 冒烟：安装 wheel、校验包内动态库并导入 ===="
run smoke-install "$VENV_DIR/bin/python" -m pip install --no-deps --force-reinstall "$WHL"
cat >"$WORK_DIR/smoke.py" <<'PY'
import glob
import os
from importlib.metadata import version

import mindie_llm
import mindie_llm.connector.common.global_variables as gv
import mindie_llm.utils.env as env

root = os.path.dirname(os.path.abspath(mindie_llm.__file__))
ver = version("mindie_llm")
print("MINDIE_LLM_ROOT=" + root)
print("MINDIE_LLM_VERSION=" + ver)
assert ver == os.environ["MINDIE_LLM_VERSION_OVERRIDE"], (ver, os.environ.get("MINDIE_LLM_VERSION_OVERRIDE"))
assert env.get_log_file_level() == "INFO"
assert gv.ProcessStartArgName.LOCAL_RANK == "local_rank"

checks = [
    "lib/libfoundation.so",
    "lib/libconfig_manager.so",
    "lib/libmindie_engine.so",
    "lib/libmindie_executor.so",
    "lib/libmindie_block_manager.so",
    "lib/libboundscheck.so",
    "lib/grpc/*.so*",
    "connector/common/model_execute_data_pb2.py",
    "runtime/conf",
]
for pattern in checks:
    matches = sorted(glob.glob(os.path.join(root, pattern)))
    print(f"CHECK {pattern}: {len(matches)} -> {[os.path.basename(m) for m in matches[:4]]}")
    assert matches, pattern
print("MINDIE_LLM_SMOKE_OK")
PY
export MINDIE_LLM_BENCHMARK_FILEPATH="$WORK_DIR/benchmark.jsonl"
run smoke-run "$VENV_DIR/bin/python" "$WORK_DIR/smoke.py"
grep -q '^MINDIE_LLM_VERSION=' "$LOG_DIR/smoke-run.log" || die "MindIE-LLM 版本输出异常"
grep -q 'MINDIE_LLM_SMOKE_OK' "$LOG_DIR/smoke-run.log" || die "MindIE-LLM 导入冒烟失败"
log "PASS: $(tr '\n' ' ' < "$LOG_DIR/smoke-run.log" | cut -c1-400)"

echo "==== 6. 打包产物 ===="
WHEEL_NAME="$(basename "$WHL")"
PKG_NAME="${NAME}-llm-${VERSION}-linux-x86_64"
PKG_ROOT="$WORK_DIR/pkg/$PKG_NAME"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp "$WHL" "$PKG_ROOT/"
cp "$SRC_DIR/LICENSE" "$PKG_ROOT/LICENSE" 2>/dev/null || true
cp "$WORK_DIR/smoke.py" "$PKG_ROOT/smoke.py"
run wheel-list "$VENV_DIR/bin/python" -m zipfile -l "$WHL"
grep -E 'mindie_llm/(lib/libfoundation\.so|lib/libconfig_manager\.so|lib/libmindie_engine\.so|lib/libmindie_executor\.so|lib/libmindie_block_manager\.so|lib/grpc/)' "$LOG_DIR/wheel-list.log" \
    >/dev/null || die "wheel 清单缺少核心动态库"
printf '%s\n' "$VERSION" >"$PKG_ROOT/VERSION.txt"
printf '%s\n' "$COMMIT" >"$PKG_ROOT/COMMIT.txt"

git archive --format=tar --prefix="${NAME}-llm-${VERSION}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-llm-${VERSION}-source.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"

{
    echo "==== pip freeze ===="
    cat "$LOG_DIR/pip-freeze.log"
    echo
    echo "==== smoke-run ===="
    cat "$LOG_DIR/smoke-run.log"
    echo
    echo "==== wheel top-level libs (head) ===="
    grep -E 'mindie_llm/lib/' "$LOG_DIR/wheel-list.log" | sed -n '1,120p' || true
    echo
    echo "==== build log tail ===="
    tail -n 120 "$LOG_DIR/build.log"
} >"$ART_DIR/BUILD_SMOKE.log"

printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=Ascend/MindIE-LLM"
    echo "repo=${REPO_URL}"
    echo "ref=${TAG}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "gcc=$(gcc --version | head -n 1)"
    echo "python=$("$VENV_DIR/bin/python" --version 2>&1)"
    echo "torch=$("$VENV_DIR/bin/python" -c 'import torch; print(torch.__version__)')"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "wheel=${WHEEL_NAME}"
    echo "checks=src-build,third-party-build,libboundscheck-prefetch,wheel,package-libs,import-mindie-llm"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 7. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-llm-${VERSION}-source.tar.gz" ] || die "源码包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,40p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: MindIE-LLM 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
