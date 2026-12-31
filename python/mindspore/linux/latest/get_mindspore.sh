#!/usr/bin/env bash
# MindSpore（mindspore-ai/mindspore）Linux x86_64 CPU 源码构建。
# 上游是华为昇思 MindSpore 深度学习框架（Apache-2.0，C++ 内核 + Python 前端）。
# 动态解析 GitHub 最新稳定 tag（vX.Y.Z），浅克隆并初始化 metadef 子模块；
# 使用 Ubuntu 22.04 自带 GCC 11 + Python 3.10（MindSpore 2.11 支持 3.9-3.12），
# 通过 build.sh -e cpu 禁用 minddata/AKG/debugger 等可选组件，仅编译 CPU 后端并打包 wheel。
# 冒烟：安装生成的 wheel，导入 mindspore 并执行最小 Tensor 计算。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='mindspore'
REPO_URL='https://github.com/mindspore-ai/mindspore.git'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/mindspore"
VENV_DIR="$WORK_DIR/venv"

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
echo "python3=$(python3 --version 2>&1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git curl wget gcc g++ make cmake python3 pip3 tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 安装编译依赖与 Python 虚拟环境 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
    build-essential ca-certificates curl wget git file make cmake ninja-build \
    ccache autoconf gperf libtool libtool-bin pkg-config libnuma-dev \
    python3 python3-pip python3-dev python3-venv python3-wheel
sudo apt-get clean

run venv-create python3 -m venv "$VENV_DIR"
run pip-upgrade "$VENV_DIR/bin/python" -m pip install --upgrade pip
# 构建期仅需 numpy（CMake NumPy 头文件）、pyyaml 与打包工具；
# 其余轻量运行期依赖提前装好，供最终 wheel 导入冒烟。
run pip-install "$VENV_DIR/bin/python" -m pip install --no-cache-dir \
    'setuptools<70' 'wheel<0.45' 'numpy>=1.25,<2.0' 'pyyaml' 'packaging' \
    'protobuf' 'asttokens' 'dill' 'astunparse' 'psutil' \
    'pillow' 'scipy' 'safetensors'
export VIRTUAL_ENV="$VENV_DIR"
export PATH="$VENV_DIR/bin:$PATH"
run pip-freeze "$VENV_DIR/bin/python" -m pip freeze

echo "==== 2. 解析最新稳定版本并取源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
[ -n "$TAG" ] || die "无法从上游 tag 解析 MindSpore 稳定版本"
log "最新稳定 tag=${TAG}"
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch "$TAG" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
# metadef 是 GE/图编译所需的子模块（proto 源文件），必须初始化；
# 其余 tests 子模块不参与 CPU 构建。
run submodule git submodule update --init --depth 1 metadef
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="${TAG#v}"
[ -f "$SRC_DIR/metadef/proto/ge/ge.proto" ] || [ -n "$(find "$SRC_DIR/metadef" -name '*.proto' -print -quit 2>/dev/null)" ] \
    || die "metadef 子模块未就绪"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

# GitLab 动态生成的 pocketfft release_for_eigen.zip 每次下载 SHA256 都会变化，
# 与上游写死的校验值不匹配；改用上游 ENABLE_GITEE 分支使用的 MindSpore 官方镜像，
# 该镜像 SHA256 与上游期望值完全一致。
run patch-pocketfft python3 - "$SRC_DIR" <<'PY'
import os, sys
p = os.path.join(sys.argv[1], 'cmake/external_libs/pocketfft.cmake')
with open(p, encoding='utf-8') as f:
    s = f.read()
old = 'https://gitlab.mpcdf.mpg.de/mtr/pocketfft/-/archive/release_for_eigen/pocketfft-release_for_eigen.zip'
new = 'https://tools.mindspore.cn/libs/pocketfft/pocketfft-release_for_eigen.zip'
if old in s:
    s = s.replace(old, new)
    with open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print('patched pocketfft URL')
else:
    print('pocketfft URL already patched or pattern absent')
PY

echo "==== 3. 编译 MindSpore CPU 版本（Release, wheel） ===="
# 上游 build.sh 的 -z off 在函数内取位置参数有 bug，minddata 始终开启
# （mindspore Python 包导入即依赖 _c_dataengine，必须保留）。这里在 CMake
# 选项中强制关闭 gRPC（dataset cache 服务）：CPU 推理构建不需要它，也避免
# 随 wheel 分发 gRPC/upb 动态库导致运行时缺库。
run patch-options "$VENV_DIR/bin/python" - "$SRC_DIR" <<'PY'
import os, sys
p = os.path.join(sys.argv[1], 'cmake', 'options.cmake')
with open(p, encoding='utf-8') as f:
    s = f.read()
anchor = 'if(ENABLE_MINDDATA AND NOT CMAKE_SYSTEM_NAME MATCHES "Windows")\n    set(MS_BUILD_GRPC ON)\nendif()\n'
assert anchor in s, 'options.cmake: MS_BUILD_GRPC 锚点未找到'
if '\nset(MS_BUILD_GRPC OFF)' not in s:
    s = s.replace(anchor, anchor + '\n# 关闭 gRPC dataset cache，避免 wheel 运行时依赖 gRPC/upb 动态库\nset(MS_BUILD_GRPC OFF)\n')
    with open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print('patched options.cmake: MS_BUILD_GRPC OFF')
else:
    print('options.cmake already patched')

pkg = os.path.join(sys.argv[1], 'cmake', 'package.cmake')
with open(pkg, encoding='utf-8') as f:
    t = f.read()
old = '''    if(CMAKE_SYSTEM_NAME MATCHES "Linux")
        install(
            TARGETS dataset-cache dataset-cache-server
            OPTIONAL
            DESTINATION ${INSTALL_BIN_DIR}
            COMPONENT mindspore
        )
    endif()'''
new = '''    if(CMAKE_SYSTEM_NAME MATCHES "Linux" AND TARGET dataset-cache AND TARGET dataset-cache-server)
        install(
            TARGETS dataset-cache dataset-cache-server
            DESTINATION ${INSTALL_BIN_DIR}
            COMPONENT mindspore
        )
    endif()'''
if old in t:
    t = t.replace(old, new)
    with open(pkg, 'w', encoding='utf-8') as f:
        f.write(t)
    print('patched package.cmake: guard dataset-cache install with TARGET check')
elif new in t:
    print('package.cmake already patched')
else:
    raise AssertionError('package.cmake: dataset-cache install 锚点未找到')
PY
# 关闭可选组件以控制体积/耗时：-K off 禁用 AKG，-B off 禁用 debugger，
# -P off/-D off 禁用 dump。
run build bash build.sh -e cpu -j"$(nproc)" -K off -B off -P off -D off
WHL="$(find "$SRC_DIR/output" -maxdepth 1 -type f -name 'mindspore-*.whl' | head -n 1)"
[ -n "$WHL" ] && [ -s "$WHL" ] || die "未生成 mindspore wheel: $SRC_DIR/output"
log "PASS: 生成 wheel $(basename "$WHL") ($(ls -lh "$WHL" | awk '{print $5}'))"

# 兜底：校验 wheel 是否完整包含构建产物中的共享库（mindspore/*.so* 与
# mindspore/lib/*），缺失时从 build.sh 回填到源码包的目录补进 wheel 并重写 RECORD。
run repair-wheel "$VENV_DIR/bin/python" - "$WHL" "$SRC_DIR/mindspore/python/mindspore" <<'PY'
import base64, hashlib, os, sys, zipfile

whl, src = sys.argv[1], sys.argv[2]
expected = []
libdir = os.path.join(src, 'lib')
if os.path.isdir(libdir):
    for name in sorted(os.listdir(libdir)):
        p = os.path.join(libdir, name)
        if os.path.isfile(p):
            expected.append(('mindspore/lib/' + name, p))
if os.path.isdir(src):
    for name in sorted(os.listdir(src)):
        if name.endswith('.so') or '.so.' in name:
            p = os.path.join(src, name)
            if os.path.isfile(p):
                expected.append(('mindspore/' + name, p))

with zipfile.ZipFile(whl, 'r') as z:
    existing = set(z.namelist())
missing = [(arc, p) for arc, p in expected if arc not in existing]
print(f"WHEEL expected={len(expected)} missing={len(missing)}")
for arc, _ in missing[:30]:
    print('  missing:', arc)
if missing:
    tmp = whl + '.tmp'
    record_arc = None
    with zipfile.ZipFile(whl, 'r') as zin:
        for n in existing:
            if n.endswith('.dist-info/RECORD'):
                record_arc = n
                break
        with zipfile.ZipFile(tmp, 'w', zipfile.ZIP_DEFLATED) as zout:
            entries = []
            for item in zin.infolist():
                if item.filename == record_arc:
                    continue
                data = zin.read(item.filename)
                zout.writestr(item, data)
                entries.append((item.filename, data))
            for arc, p in missing:
                with open(p, 'rb') as f:
                    data = f.read()
                zout.write(p, arc)
                entries.append((arc, data))
            if record_arc:
                lines = []
                for arc, data in entries:
                    digest = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b'=').decode()
                    lines.append(f"{arc},sha256={digest},{len(data)}\n")
                lines.append(f"{record_arc},,\n")
                zout.writestr(record_arc, ''.join(lines))
    os.replace(tmp, whl)
    print(f"WHEEL repaired: added {len(missing)} files")
PY

echo "==== 4. 冒烟：安装 wheel 并导入 / 张量计算 ===="
run smoke-install "$VENV_DIR/bin/python" -m pip install --no-deps --force-reinstall "$WHL"
cat >"$WORK_DIR/smoke.py" <<'PY'
import numpy as np
import mindspore
from mindspore import Tensor

print("MINDSPORE_VERSION=" + str(mindspore.__version__))
x = Tensor(np.array([1.0, 2.0, 3.0], dtype=np.float32))
y = Tensor(np.array([4.0, 5.0, 6.0], dtype=np.float32))
z = (x + y).asnumpy().tolist()
print("MINDSPORE_TENSOR_ADD=" + ",".join(f"{v:.1f}" for v in z))
assert z == [5.0, 7.0, 9.0], z
print("MINDSPORE_SMOKE_OK")
PY
run smoke-run "$VENV_DIR/bin/python" "$WORK_DIR/smoke.py"
grep -q '^MINDSPORE_VERSION=' "$LOG_DIR/smoke-run.log" || die "MindSpore 版本输出异常"
grep -q 'MINDSPORE_SMOKE_OK' "$LOG_DIR/smoke-run.log" || die "MindSpore 张量计算冒烟失败"
log "PASS: $(tr '\n' ' ' < "$LOG_DIR/smoke-run.log")"

echo "==== 5. 打包产物 ===="
PKG_NAME="${NAME}-${VERSION}-linux-x86_64"
PKG_ROOT="$WORK_DIR/pkg/$PKG_NAME"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp "$WHL" "$PKG_ROOT/"
cp "$SRC_DIR/README.md" "$PKG_ROOT/README.md"
cp "$SRC_DIR/LICENSE" "$PKG_ROOT/LICENSE"
cp "$WORK_DIR/smoke.py" "$PKG_ROOT/smoke.py"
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
    echo "==== build log tail ===="
    tail -n 80 "$LOG_DIR/build.log"
} >"$ART_DIR/BUILD_SMOKE.log"

printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=mindspore-ai/mindspore"
    echo "repo=${REPO_URL}"
    echo "ref=${TAG}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "gcc=$(gcc --version | head -n 1)"
    echo "python=$("$VENV_DIR/bin/python" --version 2>&1)"
    echo "backend=cpu"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "checks=src-build,metadef-submodule,wheel,import-mindspore,tensor-add"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 6. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "源码包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,60p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: MindSpore CPU 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
