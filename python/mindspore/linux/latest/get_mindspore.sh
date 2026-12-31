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
# 其余 tests 子模块不参与 CPU 构建。Gitee 偶发返回 HTTP 400，做多次重试，
# 并在 submodule update 失败时按 gitlink SHA 直接浅抓取。
META_SHA="$(git ls-tree HEAD metadef | awk '{print $3}')"
fetch_metadef() {
    local attempt
    for attempt in 1 2 3 4 5; do
        echo "submodule update attempt ${attempt}"
        rm -rf "$SRC_DIR/metadef" "$SRC_DIR/.git/modules/metadef"
        if GIT_TERMINAL_PROMPT=0 git -C "$SRC_DIR" -c http.version=HTTP/1.1 \
            submodule update --init --depth 1 metadef; then
            return 0
        fi
        sleep $((attempt * 10))
    done
    echo "submodule update failed, fallback to direct shallow fetch ${META_SHA}"
    for attempt in 1 2 3 4 5; do
        rm -rf "$SRC_DIR/metadef"
        mkdir -p "$SRC_DIR/metadef"
        git -C "$SRC_DIR/metadef" init -q
        if GIT_TERMINAL_PROMPT=0 timeout 180 git -C "$SRC_DIR/metadef" \
            -c http.version=HTTP/1.1 fetch --depth 1 \
            https://gitee.com/ascend/metadef.git "$META_SHA" \
            && git -C "$SRC_DIR/metadef" checkout -q FETCH_HEAD; then
            return 0
        fi
        sleep $((attempt * 10))
    done
    return 1
}
run submodule fetch_metadef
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

# 上游 v2.11.0 的 gRPC 共享库安装后不带 RPATH，导致 wheel 内
# libmindspore_grpc.so.48 加载同目录的 libupb_wire_lib.so.48 失败
# （ImportError）。上游 master 已补 -DCMAKE_INSTALL_RPATH=$ORIGIN，
# 这里在构建前按同样方式打补丁。
run patch-grpc-rpath python3 - "$SRC_DIR" <<'PY'
import os, sys
p = os.path.join(sys.argv[1], 'cmake/external_libs/grpc.cmake')
with open(p, encoding='utf-8') as f:
    s = f.read()
if '_CMAKE_ARGS_GRPC_RPATH' not in s:
    old = 'if(ENABLE_GITEE)\n    set(REQ_URL'
    new = ('if(CMAKE_SYSTEM_NAME STREQUAL "Linux")\n'
           '    set(_CMAKE_ARGS_GRPC_RPATH "-DCMAKE_INSTALL_RPATH=\\$ORIGIN")\n'
           'endif()\n\n'
           'if(ENABLE_GITEE)\n    set(REQ_URL')
    if old not in s:
        raise SystemExit('grpc.cmake ENABLE_GITEE anchor not found')
    s = s.replace(old, new, 1)
    old2 = '        -Dutf8_range_DIR:PATH=${_FINDPACKAGE_UTF8_RANGE_CONFIG_DIR}\n        )'
    new2 = ('        -Dutf8_range_DIR:PATH=${_FINDPACKAGE_UTF8_RANGE_CONFIG_DIR}\n'
            '        ${_CMAKE_ARGS_GRPC_RPATH}\n        )')
    if old2 not in s:
        raise SystemExit('grpc.cmake utf8_range anchor not found')
    s = s.replace(old2, new2, 1)
    with open(p, 'w', encoding='utf-8') as f:
        f.write(s)
    print('patched grpc install rpath $ORIGIN')
else:
    print('grpc install rpath already patched')
PY

echo "==== 3. 编译 MindSpore CPU 版本（Release, wheel） ===="
# 上游 build.sh 的 -z off 在函数内取位置参数有 bug，minddata 始终开启
# （mindspore Python 包导入即依赖 _c_dataengine，必须保留）；minddata 在 Linux
# 上会打开 MS_BUILD_GRPC，本次保持上游默认行为（关闭 gRPC 会破坏其它目标的
# link 依赖）。构建后统一校验并补齐 wheel 中的动态库（含 gRPC/upb）。
# 使用上游默认编译选项（仅 -e cpu）：v2.11 下 -B off 会在 e2e_dump.cc 触发
# Debugger 签名不匹配，-D off 会在 opt.cc 触发 DumpIR_ unused-function(-Werror)，
# -K off/-P off 也与上游默认不一致；保持 defaults 最稳，完整 CPU 构建约 4.5h。
run build bash build.sh -e cpu -j"$(nproc)"
WHL="$(find "$SRC_DIR/output" -maxdepth 1 -type f -name 'mindspore-*.whl' | head -n 1)"
[ -n "$WHL" ] && [ -s "$WHL" ] || die "未生成 mindspore wheel: $SRC_DIR/output"
log "PASS: 生成 wheel $(basename "$WHL") ($(ls -lh "$WHL" | awk '{print $5}'))"

# 兜底：校验 wheel 是否完整包含构建产物中的共享库（mindspore/*.so* 与
# mindspore/lib/*），缺失时从 CPack 暂存目录 / 第三方库缓存补进 wheel 并重写 RECORD。
run repair-wheel "$VENV_DIR/bin/python" - "$WHL" "$SRC_DIR/build/package/mindspore" "$SRC_DIR/build" <<'PY'
import base64, hashlib, os, sys, zipfile

whl, staged, build = sys.argv[1], sys.argv[2], sys.argv[3]
expected = {}


def add(arc, path):
    if os.path.isfile(path):
        expected.setdefault(arc, path)


# 1) 暂存目录（CPack staging root = mindspore 包目录）中的全部共享库
if os.path.isdir(staged):
    for root, _dirs, files in os.walk(staged):
        for name in files:
            if name.endswith('.so') or '.so.' in name:
                p = os.path.join(root, name)
                rel = os.path.relpath(p, staged).replace(os.sep, '/')
                add('mindspore/' + rel, p)
print(f"STAGED so_files={len(expected)}")

# 2) gRPC/upb 共享库：package.cmake 期望安装名 -> 构建缓存中的实际文件名
grpc_map = {
    'libmindspore_grpc++.so.1.73': 'libmindspore_grpc++.so.1.73.0',
    'libmindspore_grpc.so.48': 'libmindspore_grpc.so.48.0.0',
    'libmindspore_gpr.so.48': 'libmindspore_gpr.so.48.0.0',
    'libmindspore_upb_base_lib.so.48': 'libmindspore_upb_base_lib.so.48.0.0',
    'libmindspore_address_sorting.so.48': 'libmindspore_address_sorting.so.48.0.0',
    'libupb_json_lib.so.48': 'libupb_json_lib.so.48.0.0',
    'libupb_textformat_lib.so.48': 'libupb_textformat_lib.so.48.0.0',
    'libupb_mini_descriptor_lib.so.48': 'libupb_mini_descriptor_lib.so.48.0.0',
    'libupb_wire_lib.so.48': 'libupb_wire_lib.so.48.0.0',
    'libupb_message_lib.so.48': 'libupb_message_lib.so.48.0.0',
    'libupb_mem_lib.so.48': 'libupb_mem_lib.so.48.0.0',
    'libupb_lex_lib.so.48': 'libupb_lex_lib.so.48.0.0',
    'libupb_hash_lib.so.48': 'libupb_hash_lib.so.48.0.0',
    'libupb_mini_table_lib.so.48': 'libupb_mini_table_lib.so.48.0.0',
    'libupb_reflection_lib.so.48': 'libupb_reflection_lib.so.48.0.0',
    'libutf8_range_lib.so.48': 'libutf8_range_lib.so.48.0.0',
}
index = {}
for base in (staged, os.path.join(build, 'mindspore', '.mslib'), build):
    if os.path.isdir(base):
        for root, _dirs, files in os.walk(base):
            for name in files:
                index.setdefault(name, os.path.join(root, name))
for arc_name, src_name in grpc_map.items():
    arc = 'mindspore/lib/' + arc_name
    if arc in expected:
        continue
    for cand in (src_name, arc_name):
        p = index.get(cand)
        if p:
            add(arc, p)
            break
    else:
        print('WARN missing grpc lib in build tree:', arc_name)
missing_grpc = sorted(a for a in ('mindspore/lib/' + n for n in grpc_map) if a not in expected)
print(f"GRPC libs found={len(grpc_map) - len(missing_grpc)}/{len(grpc_map)} missing={missing_grpc}")

with zipfile.ZipFile(whl, 'r') as z:
    existing = set(z.namelist())
missing = [(arc, p) for arc, p in sorted(expected.items()) if arc not in existing]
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
                zout.writestr(arc, data)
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
tail -n 80 "$LOG_DIR/repair-wheel.log"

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
