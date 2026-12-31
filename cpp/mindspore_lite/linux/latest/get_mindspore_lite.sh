#!/usr/bin/env bash
# MindSpore Lite（atomgit.com/mindspore/mindspore-lite）Linux x86_64 云侧推理源码构建。
# MindSpore Lite 是华为 MindSpore 端云推理框架（Apache-2.0），C++ 运行时 + Python API。
# 动态解析最新稳定 tag（vX.Y.Z），浅克隆源码；子模块 mindspore 按 pinned gitlink 从
# GitHub 镜像下载 tarball 解压，并设置 MSLITE_ENABLE_SKIP_SUBMODULE_UPDATE=on。
# 在 Ubuntu 22.04 的 Python 3.10 venv 中安装构建依赖，执行
# MSLITE_ENABLE_CLOUD_INFERENCE=on bash build.sh -I x86_64 -jN，
# 由上游脚本编译第三方库、MindSpore Lite 运行时、converter 并打包 wheel 与 tar。
# 冒烟：安装 wheel，导入 mindspore_lite，下载官方 mobilenetv2.mindir/input.bin 并 CPU 推理。
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive

NAME='mindspore_lite'
REPO_URL='https://github.com/mindspore-ai/mindspore-lite.git'
MINDSPORE_REPO_TARBALL='https://codeload.github.com/mindspore-ai/mindspore/tar.gz'
MINDSPORE_COMMIT='49ef60f47c36abb16c823050e4d39f2cedfbd4f0'
MODEL_URL='https://download.mindspore.cn/model_zoo/official/lite/quick_start/mobilenetv2.mindir'
INPUT_URL='https://download.mindspore.cn/model_zoo/official/lite/quick_start/input.bin'
WORK_DIR="$(pwd)/_${NAME}_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/mindspore-lite"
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
echo "cmake=$(cmake --version 2>&1 | head -n 1 || true)"
echo "python3=$(python3 --version 2>&1 || true)"
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git curl gcc g++ make cmake python3 pip3 tar gzip sha256sum; do
    command -v "$p" >/dev/null 2>&1 || die "缺少工具 $p"
done

echo "==== 1. 安装系统与 Python 构建依赖 ===="
run apt-update sudo apt-get update -qq
run apt-install sudo apt-get install -y --no-install-recommends \
    build-essential ca-certificates curl wget git file make cmake ninja-build \
    pkg-config autoconf automake libtool unzip zip patch bzip2 xz-utils \
    libssl-dev python3-yaml \
    python3 python3-pip python3-dev python3-venv python3-wheel
sudo apt-get clean

run venv-create python3 -m venv "$VENV_DIR"
run pip-upgrade "$VENV_DIR/bin/python" -m pip install --upgrade pip
run pip-install "$VENV_DIR/bin/python" -m pip install --no-cache-dir \
    'setuptools>=68' 'wheel' 'numpy' 'PyYAML'
export VIRTUAL_ENV="$VENV_DIR"
export PATH="$VENV_DIR/bin:$PATH"
run pip-freeze "$VENV_DIR/bin/python" -m pip freeze
"$VENV_DIR/bin/python" - "$VENV_DIR" <<'PY'
import os, sys
venv = os.path.realpath(sys.argv[1])
assert os.path.realpath(sys.prefix).startswith(venv), sys.prefix
print("python=" + sys.executable)
print("python_version=" + sys.version.split()[0])
PY

echo "==== 2. 解析最新稳定版本并取源码 ===="
TAG="$(git ls-remote --tags --refs "$REPO_URL" \
    | awk '{print $2}' | sed 's#refs/tags/##' \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -n 1 || true)"
[ -n "$TAG" ] || die "无法从上游 tag 解析 MindSpore Lite 稳定版本"
log "最新稳定 tag=${TAG}"
run clone git -c core.autocrlf=false clone --depth=1 --single-branch \
    --branch "$TAG" "$REPO_URL" "$SRC_DIR"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="$(git rev-parse --short HEAD)"
VERSION="$(tr -d ' \r\n' <version.txt)"
[ "$TAG" = "v${VERSION}" ] || die "tag ${TAG} 与 version.txt ${VERSION} 不一致"
log "PASS: source ready version=${VERSION} commit=${SHORT_COMMIT}"

echo "==== 3. 准备 pinned mindspore 子模块源码 ===="
MINDSPORE_TARBALL="$WORK_DIR/mindspore-${MINDSPORE_COMMIT}.tar.gz"
run mindspore-download curl -fL --retry 4 --retry-delay 5 \
    --max-time 600 -o "$MINDSPORE_TARBALL" \
    "${MINDSPORE_REPO_TARBALL}/${MINDSPORE_COMMIT}"
[ -s "$MINDSPORE_TARBALL" ] || die "mindspore 源码包为空"
mkdir -p "$SRC_DIR/mindspore"
run mindspore-extract tar -xzf "$MINDSPORE_TARBALL" \
    --strip-components=1 -C "$SRC_DIR/mindspore"
rm -f "$MINDSPORE_TARBALL"
for rel in mindspore/core/include/ops/base_operator.h \
           mindspore/ops/infer/all.h \
           cmake/external_libs/robin.cmake \
           mindspore/python/mindspore/train; do
    [ -e "$SRC_DIR/mindspore/$rel" ] || die "mindspore 子模块缺少 $rel"
done
log "PASS: mindspore 子模块已就绪（commit=${MINDSPORE_COMMIT}）"

echo "==== 4. 构建 MindSpore Lite 云侧推理（x86_64） ===="
# securec.cmake 固定从 Gitee 下载 libboundscheck v1.1.16（偶发 400/验证页），
# 改为同内容 GitHub 官方镜像归档（zip 元数据不同，需同步更新 SHA256）。
run securec-mirror "$VENV_DIR/bin/python" - "$SRC_DIR" <<'PY'
import sys
from pathlib import Path

root = Path(sys.argv[1])
path = root / "cmake" / "external_libs" / "securec.cmake"
text = path.read_text(encoding="utf-8")
old_url = "https://gitee.com/openeuler/libboundscheck/repository/archive/v1.1.16.zip"
old_sha = "5119bda1ee96440c1a45e23f0cb8b079cc6697e052c4a78f27d0869f84ba312b"
new_url = "https://github.com/openeuler-mirror/libboundscheck/archive/refs/tags/v1.1.16.zip"
new_sha = "c7d56c4c23518f9156c03d7c736d27b4487f7b03655bc7e46f82f217a3a18c9d"
assert old_url in text and old_sha in text, "securec.cmake 内容与预期不符"
path.write_text(text.replace(old_url, new_url).replace(old_sha, new_sha), encoding="utf-8")
print("patched securec.cmake to GitHub mirror")
PY

# converter 仅需 ONNX/TensorFlow/Caffe 的少量 proto/fbs 文件，上游却从 Gitee
# 下载三个完整源码归档（TensorFlow 归档很大且 Gitee 常被 reset）。
# 预先从 GitHub 官方 tag 取这些文件并移除 CMake 中的整包下载与文件复制步骤，
# 保留后续上游 patch 与 protobuf/flatbuffers 生成逻辑。
run prepare-converter-protos "$VENV_DIR/bin/python" - "$SRC_DIR" <<'PY'
import base64
import json
import os
import re
import sys
import time
import urllib.request
from pathlib import Path

root = Path(sys.argv[1])
proto = root / "third_party" / "proto"
files = []
for name in [
    "attr_value", "function", "graph", "node_def", "op_def", "resource_handle",
    "tensor", "tensor_shape", "types", "versions", "full_type", "graph_debug_info",
]:
    files.append((
        "tensorflow/tensorflow", "v2.20.0",
        f"tensorflow/core/framework/{name}.proto",
        f"tensorflow/{name}.proto",
    ))
files += [
    ("tensorflow/tensorflow", "v2.20.0",
     "tensorflow/compiler/mlir/lite/schema/schema.fbs",
     "tensorflow/lite/schema.fbs"),
    ("onnx/onnx", "v1.19.1", "onnx/onnx.proto", "onnx/onnx.proto"),
    ("BVLC/caffe", "1.0", "src/caffe/proto/caffe.proto", "caffe/caffe.proto"),
]

def fetch(repo, ref, relpath, out):
    raw = f"https://raw.githubusercontent.com/{repo}/{ref}/{relpath}"
    last_err = None
    for attempt in range(1, 4):
        try:
            req = urllib.request.Request(raw, headers={"User-Agent": "compiler-script"})
            with urllib.request.urlopen(req, timeout=120) as resp:
                data = resp.read()
            if not data:
                raise RuntimeError("empty response")
            out.write_bytes(data)
            return
        except Exception as exc:  # noqa: BLE001
            last_err = exc
            print(f"raw fetch attempt {attempt} failed for {repo}@{ref}:{relpath}: {exc}")
            time.sleep(5)
    token = os.environ.get("GH_TOKEN")
    if token:
        api = f"https://api.github.com/repos/{repo}/contents/{relpath}?ref={ref}"
        req = urllib.request.Request(api, headers={
            "Authorization": "Bearer " + token,
            "Accept": "application/vnd.github+json",
            "User-Agent": "compiler-script",
        })
        with urllib.request.urlopen(req, timeout=120) as resp:
            payload = json.load(resp)
        data = base64.b64decode(payload["content"])
        if len(data) != payload["size"] or not data:
            raise RuntimeError("API content size mismatch")
        out.write_bytes(data)
        return
    raise RuntimeError(f"failed to fetch {repo}@{ref}:{relpath}: {last_err}")

for repo, ref, relpath, dest in files:
    out = proto / dest
    out.parent.mkdir(parents=True, exist_ok=True)
    fetch(repo, ref, relpath, out)
    print(f"fetched {repo}@{ref}:{relpath} -> {dest} ({out.stat().st_size} bytes)")

cmake = root / "mindspore-lite" / "tools" / "converter" / "CMakeLists.txt"
text = cmake.read_text(encoding="utf-8")
text, n_dl = re.subn(
    r"__download_pkg\((?:onnx|tensorflow|caffe)\s+https://[^\n]+\n[^\n]+\)\n",
    "", text,
)
text, n_cp = re.subn(
    r"file\(COPY \$\{(?:onnx|tensorflow|caffe)_SOURCE_DIR\}.*?\)\n",
    "", text, flags=re.S,
)
assert n_dl == 3, f"unexpected __download_pkg count: {n_dl}"
assert n_cp == 15, f"unexpected file(COPY) count: {n_cp}"
cmake.write_text(text, encoding="utf-8")
print(f"patched converter CMakeLists.txt: removed {n_dl} downloads, {n_cp} copies")
PY
export MSLITE_ENABLE_CLOUD_INFERENCE=on
export MSLITE_ENABLE_SKIP_SUBMODULE_UPDATE=on
export MSLITE_ENABLE_GITEE_MIRROR=off
# Runner 预装了 JAVA_HOME（JDK 11），上游 build_lite.sh 检测到 JAVA_HOME 非空会额外
# 构建 Java JNI/JAR（Gradle wrapper 6.6.1 与 runner 的 Gradle/JDK 组合不兼容，且与
# Python wheel / C++ 运行时无关）；置空 JAVA_HOME 跳过 Java 构建。
export JAVA_HOME=""
run build bash build.sh -I x86_64 -j"$(nproc)"
OUT_DIR="$SRC_DIR/output"
ls -lh "$OUT_DIR" | sed 's/^/  /'
WHL="$(find "$OUT_DIR" -maxdepth 1 -type f -name 'mindspore_lite-*.whl' | head -n 1)"
LITE_TAR="$(find "$OUT_DIR" -maxdepth 1 -type f -name 'mindspore-lite-*.tar.gz' | head -n 1)"
[ -n "$WHL" ] && [ -s "$WHL" ] || die "未生成 mindspore_lite wheel: $OUT_DIR"
[ -n "$LITE_TAR" ] && [ -s "$LITE_TAR" ] || die "未生成 mindspore-lite tar: $OUT_DIR"
log "PASS: wheel=$(basename "$WHL") ($(ls -lh "$WHL" | awk '{print $5}')) tar=$(basename "$LITE_TAR") ($(ls -lh "$LITE_TAR" | awk '{print $5}'))"

echo "==== 5. 冒烟：安装 wheel 并执行 CPU 推理 ===="
run smoke-install "$VENV_DIR/bin/python" -m pip install --no-deps --force-reinstall "$WHL"
SMOKE_ASSET_DIR="$WORK_DIR/smoke_assets"
mkdir -p "$SMOKE_ASSET_DIR"
run model-download curl -fL --retry 4 --retry-delay 5 \
    --max-time 600 -o "$SMOKE_ASSET_DIR/mobilenetv2.mindir" "$MODEL_URL"
run input-download curl -fL --retry 4 --retry-delay 5 \
    --max-time 300 -o "$SMOKE_ASSET_DIR/input.bin" "$INPUT_URL"
[ "$(stat -c '%s' "$SMOKE_ASSET_DIR/mobilenetv2.mindir")" = "14325172" ] \
    || die "mobilenetv2.mindir 大小异常"
[ "$(stat -c '%s' "$SMOKE_ASSET_DIR/input.bin")" = "602112" ] \
    || die "input.bin 大小异常"

cat >"$WORK_DIR/smoke.py" <<'PY'
import glob
import os
import sys

import numpy as np
import mindspore_lite as mslite

model_path, input_path = sys.argv[1], sys.argv[2]
pkg_root = os.path.dirname(os.path.abspath(mslite.__file__))
print("MINDSPORE_LITE_ROOT=" + pkg_root)
print("MINDSPORE_LITE_VERSION=" + str(mslite.__version__))
assert mslite.__version__ == os.environ["EXPECTED_VERSION"], (mslite.__version__, os.environ.get("EXPECTED_VERSION"))
for pattern in ["__init__.py", "lite_infer.py", "lib/libmindspore-lite.so", "lib/*_c_lite_wrapper*.so", "version.py"]:
    matches = sorted(glob.glob(os.path.join(pkg_root, pattern)))
    print(f"CHECK {pattern}: {len(matches)} -> {[os.path.basename(m) for m in matches[:4]]}")
    assert matches, pattern

context = mslite.Context()
context.target = ["cpu"]
context.cpu.thread_num = 1
context.cpu.thread_affinity_mode = 2
model = mslite.Model()
model.build_from_file(model_path, mslite.ModelType.MINDIR, context)
inputs = model.get_inputs()
assert inputs, "model has no inputs"
in_data = np.fromfile(input_path, dtype=np.float32)
inputs[0].set_data_from_numpy(in_data)
outputs = model.predict(inputs)
assert outputs, "model produced no outputs"
for idx, output in enumerate(outputs):
    name = output.name.rstrip()
    data = output.get_data_to_numpy().flatten()
    print(f"OUTPUT[{idx}] name={name} size={output.data_size} elements={output.element_num} dtype={data.dtype} shape={output.shape}")
    assert data.size > 0, name
    assert np.all(np.isfinite(data)), name
    print("OUTPUT_PREVIEW=" + " ".join(f"{float(x):.6f}" for x in data[:8]))
print("MINDSPORE_LITE_SMOKE_OK")
PY
export EXPECTED_VERSION="$VERSION"
run smoke-run "$VENV_DIR/bin/python" "$WORK_DIR/smoke.py" \
    "$SMOKE_ASSET_DIR/mobilenetv2.mindir" "$SMOKE_ASSET_DIR/input.bin"
grep -q '^MINDSPORE_LITE_VERSION=' "$LOG_DIR/smoke-run.log" || die "MindSpore Lite 版本输出异常"
grep -q 'MINDSPORE_LITE_SMOKE_OK' "$LOG_DIR/smoke-run.log" || die "MindSpore Lite 推理冒烟失败"
log "PASS: $(tr '\n' ' ' < "$LOG_DIR/smoke-run.log" | cut -c1-500)"

echo "==== 6. 打包产物 ===="
WHEEL_NAME="$(basename "$WHL")"
LITE_TAR_NAME="$(basename "$LITE_TAR")"
PKG_NAME="${NAME}-${VERSION}-linux-x86_64"
PKG_ROOT="$WORK_DIR/pkg/$PKG_NAME"
rm -rf "$WORK_DIR/pkg"
mkdir -p "$PKG_ROOT"
cp "$WHL" "$PKG_ROOT/"
cp "$LITE_TAR" "$PKG_ROOT/"
cp "$SRC_DIR/LICENSE" "$PKG_ROOT/LICENSE" 2>/dev/null || true
cp "$SRC_DIR/README.md" "$PKG_ROOT/README.md" 2>/dev/null || true
cp "$WORK_DIR/smoke.py" "$PKG_ROOT/smoke.py"
run wheel-list "$VENV_DIR/bin/python" -m zipfile -l "$WHL"
grep -q 'mindspore_lite/lite_infer.py' "$LOG_DIR/wheel-list.log" || die "wheel 缺少 lite_infer.py"
grep -q 'mindspore_lite/lib/libmindspore-lite.so' "$LOG_DIR/wheel-list.log" || die "wheel 缺少 libmindspore-lite.so"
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
    sed -n '1,80p' "$LOG_DIR/wheel-list.log"
    echo
    echo "==== build log tail ===="
    tail -n 120 "$LOG_DIR/build.log"
} >"$ART_DIR/BUILD_SMOKE.log"

printf '%s\n' "$VERSION" >"$ART_DIR/VERSION.txt"
printf '%s\n' "$COMMIT" >"$ART_DIR/COMMIT.txt"
{
    echo "project=mindspore/mindspore-lite"
    echo "repo=${REPO_URL}"
    echo "ref=${TAG}"
    echo "version=${VERSION}"
    echo "commit=${COMMIT}"
    echo "short_commit=${SHORT_COMMIT}"
    echo "mindspore_submodule_commit=${MINDSPORE_COMMIT}"
    echo "built=$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    echo "gcc=$(gcc --version | head -n 1)"
    echo "cmake=$(cmake --version | head -n 1)"
    echo "python=$("$VENV_DIR/bin/python" --version 2>&1)"
    echo "artifact=${PKG_NAME}.tar.gz"
    echo "wheel=${WHEEL_NAME}"
    echo "binary_package=${LITE_TAR_NAME}"
    echo "checks=src-build,cloud-inference-build,wheel,tar,cpu-inference-smoke"
} >"$ART_DIR/BUILD-INFO.txt"

echo "==== 7. 产物校验 ===="
[ -s "$ART_DIR/${PKG_NAME}.tar.gz" ] || die "发布包为空"
[ -s "$ART_DIR/${NAME}-${VERSION}-source.tar.gz" ] || die "源码包为空"
tar -tzf "$ART_DIR/${PKG_NAME}.tar.gz" | sed -n '1,40p'
( cd "$ART_DIR" && find . -maxdepth 1 -type f ! -name 'sha256sums.txt' -print0 \
    | sort -z | xargs -0 sha256sum >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
log "PASS: MindSpore Lite 构建打包完成（version=${VERSION} commit=${SHORT_COMMIT}）"
