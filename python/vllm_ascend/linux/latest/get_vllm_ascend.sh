#!/usr/bin/env bash
# vLLM-Ascend（github.com/vllm-project/vllm-ascend）Linux x86_64 源码构建。
# vLLM-Ascend 是 vLLM 的华为昇腾 NPU 后端插件（Apache-2.0，Python 为主 + AscendC 自定义算子）。
# 动态解析最新稳定 tag（vX.Y.Z，含 .postN，排除 rc），浅克隆源码；
# 在无 CANN/NPU 的 Ubuntu 22.04 环境设置 COMPILE_CUSTOM_KERNELS=0、SOC_VERSION=ascend910b1，
# 跳过 CMake/AscendC 自定义算子，仅用 setuptools + setuptools-scm 构建纯 Python wheel。
# 冒烟：安装 wheel（--no-deps），校验元数据版本、依赖项、entry_points、包内容，
# 按文件路径加载生成的 _build_info.py 并确认 __device_type__ == 'A2'。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='vllm_ascend'
REPO_URL='https://github.com/vllm-project/vllm-ascend.git'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/vllm-ascend"
VENV_DIR="$WORK_DIR/venv"
DIST_DIR="$WORK_DIR/dist"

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
echo "python3=$(python3 --version 2>&1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
for p in git curl python3 pip3 tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 安装 Python 环境与构建依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
    ca-certificates curl wget git file build-essential \
    python3 python3-pip python3-dev python3-venv python3-wheel
sudo apt-get clean

run venv-create python3 -m venv "$VENV_DIR"
run pip-upgrade "$VENV_DIR/bin/python" -m pip install --upgrade pip
# 构建期依赖：setup.py 导入 setuptools / setuptools_scm，producing wheel 需 wheel；
# 不安装 requirements.txt 中的 torch/torch-npu 等重型依赖（--no-build-isolation --no-deps）。
run pip-install "$VENV_DIR/bin/python" -m pip install --no-cache-dir \
    'setuptools>=64' 'setuptools-scm>=8' 'wheel' 'packaging'
export VIRTUAL_ENV="$VENV_DIR"
export PATH="$VENV_DIR/bin:$PATH"
run pip-freeze "$VENV_DIR/bin/python" -m pip freeze

echo "==== 2. 解析最新稳定版本并取源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+(\.post[0-9]+)?$' | sort -V | tail -n 1 || true)"
[ -n "$TAG" ] || die "无法从上游 tag 解析 vLLM-Ascend 稳定版本"
log "最新稳定 tag=${TAG}"
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch "$TAG" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="${TAG#v}"
[ -f setup.py ] && [ -f requirements.txt ] || die "源码目录缺少 setup.py/requirements.txt"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 构建纯 Python wheel（关闭自定义算子） ===="
# 无 npu-smi 时必须显式指定 SOC_VERSION，setup.py 会生成 _build_info.py；
# setuptools-scm 在浅克隆 tag 上读取版本，显式固定 PEP 440 版本字符串。
export SETUPTOOLS_SCM_PRETEND_VERSION="$VERSION"
export SETUPTOOLS_SCM_PRETEND_VERSION_FOR_VLLM_ASCEND="$VERSION"
export COMPILE_CUSTOM_KERNELS=0
export SOC_VERSION=ascend910b1
run build "$VENV_DIR/bin/python" -m pip wheel . --no-build-isolation --no-deps -w "$DIST_DIR"
WHL="$(find "$DIST_DIR" -maxdepth 1 -type f -name 'vllm_ascend-*.whl' | head -n 1)"
[ -n "$WHL" ] && [ -s "$WHL" ] || die "未生成 vllm_ascend wheel: $DIST_DIR"
[ -f "$SRC_DIR/vllm_ascend/_build_info.py" ] || die "setup.py 未生成 vllm_ascend/_build_info.py"
log "PASS: 生成 wheel $(basename "$WHL") ($(ls -lh "$WHL" | awk '{print $5}'))"

echo "==== 4. 冒烟：安装 wheel 并校验元数据/入口点/内容/_build_info ===="
run smoke-install "$VENV_DIR/bin/python" -m pip install --no-deps --force-reinstall "$WHL"
cat >"$WORK_DIR/smoke.py" <<'PY'
import importlib.util
import os
import pathlib
import sys
import zipfile
from importlib import metadata

whl_path = sys.argv[1]
expected_version = sys.argv[2]

dist = metadata.distribution("vllm_ascend")
ver = dist.version
print("VLLM_ASCEND_VERSION=" + ver)
assert ver == expected_version, (ver, expected_version)

pkg = pathlib.Path(dist.locate_file("vllm_ascend"))
print("VLLM_ASCEND_PACKAGE=" + str(pkg))
for rel in ["__init__.py", "envs.py", "_build_info.py", "device/hardware.py", "observability/config/base_metrics.yaml"]:
    assert (pkg / rel).is_file(), rel

spec = importlib.util.spec_from_file_location("vllm_ascend_build_info", pkg / "_build_info.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
device_type = mod.__device_type__
print("VLLM_ASCEND_DEVICE_TYPE=" + device_type)
assert device_type == "A2", device_type

eps = {}
for ep in dist.entry_points:
    eps.setdefault(ep.group, []).append((ep.name, ep.value))
print("VLLM_ASCEND_ENTRY_POINTS=" + repr(eps))
assert ("ascend", "vllm_ascend:register") in eps.get("vllm.platform_plugins", []), eps
general = dict(eps.get("vllm.general_plugins", []))
for key in ["ascend_kv_connector", "ascend_model_loader", "ascend_service_profiling", "ascend_model"]:
    assert key in general, (key, general)
assert ("vllm-ascend", "vllm_ascend.observability:get_metric_provider") in eps.get("ms_service_metric.providers", []), eps

reqs = dist.requires or []
print("VLLM_ASCEND_REQUIRES_COUNT=" + str(len(reqs)))
assert any(r.startswith("torch==") for r in reqs), reqs
assert not any("#" in r or not r.strip() for r in reqs), reqs

with zipfile.ZipFile(whl_path) as zf:
    names = zf.namelist()
print("VLLM_ASCEND_WHEEL_FILES=" + str(len(names)))
assert "vllm_ascend/__init__.py" in names
assert "vllm_ascend/_build_info.py" in names
assert "vllm_ascend/envs.py" in names
assert any(n.startswith("vllm_ascend/observability/config/") and n.endswith(".yaml") for n in names)
assert "vllm_ascend/_build_info.py" in names
print("VLLM_ASCEND_SMOKE_OK")
PY
run smoke-run "$VENV_DIR/bin/python" "$WORK_DIR/smoke.py" "$WHL" "$VERSION"
grep -q '^VLLM_ASCEND_VERSION=' "$LOG_DIR/smoke-run.log" || die "vLLM-Ascend 版本输出异常"
grep -q '^VLLM_ASCEND_DEVICE_TYPE=A2$' "$LOG_DIR/smoke-run.log" || die "vLLM-Ascend 设备类型不是 A2"
grep -q 'VLLM_ASCEND_SMOKE_OK' "$LOG_DIR/smoke-run.log" || die "vLLM-Ascend 冒烟失败"
log "PASS: $(tr '\n' ' ' < "$LOG_DIR/smoke-run.log" | cut -c1-500)"

echo "==== 5. 打包产物 ===="
WHEEL_NAME="$(basename "$WHL")"
PKG_NAME="${NAME}-${VERSION}-linux-x86_64"
PKG_ROOT="$WORK_DIR/pkg/$PKG_NAME"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp "$WHL" "$PKG_ROOT/"
cp "$SRC_DIR/README.md" "$PKG_ROOT/README.md"
cp "$SRC_DIR/LICENSE" "$PKG_ROOT/LICENSE"
cp "$WORK_DIR/smoke.py" "$PKG_ROOT/smoke.py"
run wheel-list "$VENV_DIR/bin/python" -m zipfile -l "$WHL"
grep -q 'vllm_ascend/_build_info.py' "$LOG_DIR/wheel-list.log" || die "wheel 清单缺少 _build_info.py"
printf '%s\n' "$VERSION" >"$PKG_ROOT/VERSION.txt"
printf '%s\n' "$COMMIT" >"$PKG_ROOT/COMMIT.txt"

git archive --format=tar --prefix="${NAME}-${VERSION}/" HEAD \
    | gzip -n >"$ART_DIR/${NAME}-${VERSION}-source.tar.gz"
tar -C "$WORK_DIR/pkg" -czf "$ART_DIR/${PKG_NAME}.tar.gz" "$PKG_NAME"

{
    echo "==== pip freeze ===="
    cat "$LOG_DIR/pip-freeze.log"
    echo
    echo "==== smoke-run ===="
    cat "$LOG_DIR/smoke-run.log"
    echo
    echo "==== wheel list (head) ===="
    sed -n '1,100p' "$LOG_DIR/wheel-list.log"
    echo
    echo "==== build log tail ===="
    tail -n 100 "$LOG_DIR/build.log"
} >"$ART_DIR/BUILD_SMOKE.log"

printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=vllm-project/vllm-ascend"
    echo "repo=${REPO_URL}"
    echo "ref=${TAG}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "python=$("$VENV_DIR/bin/python" --version 2>&1)"
    echo "soc_version=ascend910b1"
    echo "compile_custom_kernels=0"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "wheel=${WHEEL_NAME}"
    echo "checks=src-build,pure-python-wheel,metadata,entry-points,build-info-device-type,package-files"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 6. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "源码包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,40p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: vLLM-Ascend 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
