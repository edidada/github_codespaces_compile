#!/usr/bin/env bash
# TransFusion（官方 PyTorch 版，XuyangBai/TransFusion，CVPR 2022，mmdetection3d 0.11.0 分支）Linux x86_64 源码编译。
#
# 上游是 CVPR 2022 TransFusion（鲁棒 LiDAR-相机软注意力融合）官方 PyTorch 实现，
# 基于 mmdetection3d 0.11.0 定制分支；核心可编译产物是 mmdet3d/ops 下的自定义
# C++/CUDA 扩展（spconv 稀疏卷积、voxelization、iou3d、roiaware_pool3d、
# pointnet2 系列等），由仓库根目录 setup.py 构建。
# 上游 README 指定 mmdet 2.10.0 + mmcv 1.2.4；本脚本按 setup.py 原样编译全部 10 个扩展：
#   - 固定兼容环境：Ubuntu 22.04 + Python 3.9 + PyTorch 1.10.1+cu113
#     （适配旧源码中的 THC/THC.h 与 AT_CUDA_CHECK，PyTorch 1.10.x 为最后含 THC 的版本）
#     + CUDA 11.8 toolkit（同 major 11）；
#   - 源码为上游默认分支最新提交（可用 TRANSFUSION_REF 覆盖），浅克隆；
#   - `FORCE_CUDA=1 python setup.py build_ext --inplace`，CUDA 架构按 setup.py
#     与 TORCH_CUDA_ARCH_LIST 编译 sm_70/75/80/86；
#   - 校验每个 .so：ELF 64-bit、ldd 无缺失、导出 PyInit_<module> 符号；
#   - 冒烟：在无 GPU runner 上加载全部 10 个扩展，检查 pybind 导出函数，
#     并执行 roiaware_pool3d_ext 的 CPU 函数 points_in_boxes_cpu 做功能验证；
#     GPU 内核不执行（产物面向 NVIDIA GPU 环境）。
#   - 打包扩展 .so（保持 mmdet3d/ops/<module>/ 目录结构）、spconv 头文件、
#     许可证、文档、BUILD_INFO 与 SHA256。
set -euo pipefail

REPO_URL="https://github.com/XuyangBai/TransFusion.git"
WORK_DIR="$PWD/_transfusion_official_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/src"
VENV_DIR="$WORK_DIR/venv"
STAGE_DIR="$WORK_DIR/stage"
JOBS="${TRANSFUSION_JOBS:-4}"
TORCH_CUDA_ARCH_LIST="${TORCH_CUDA_ARCH_LIST:-7.0;7.5;8.0;8.6}"
export TORCH_CUDA_ARCH_LIST

EXPECTED_MODULES=(
    "sparse_conv_ext:get_indice_pairs_2d,get_indice_pairs_3d,indice_conv_fp32,fused_indice_conv_fp32,indice_maxpool_fp32"
    "iou3d_cuda:boxes_iou_bev_gpu,boxes_overlap_bev_gpu,nms_gpu"
    "voxel_layer:hard_voxelize,dynamic_voxelize,dynamic_point_to_voxel_forward"
    "roiaware_pool3d_ext:forward,backward,points_in_boxes_cpu,points_in_boxes_gpu"
    "ball_query_ext:ball_query_wrapper"
    "knn_ext:knn_wrapper"
    "group_points_ext:forward,backward"
    "interpolate_ext:three_nn_wrapper,three_interpolate_wrapper"
    "furthest_point_sample_ext:furthest_point_sampling_wrapper,furthest_point_sampling_with_dist_wrapper"
    "gather_points_ext:gather_points_wrapper"
)

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
die() { echo "FATAL: $*" >&2; exit 1; }

run_step() {
    local name="$1"
    shift
    local logf="$LOG_DIR/${name}.log"
    local start end rc
    start="$(date -u +%s)"
    log "开始 ${name} ..."
    set +e
    "$@" >"$logf" 2>&1
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        echo "---- ${name} 输出末尾（exit=${rc}）----" >&2
        tail -n 250 "$logf" >&2 || true
        die "步骤 ${name} 失败（exit=${rc}）"
    fi
    end="$(date -u +%s)"
    log "完成 ${name}（$((end - start))s）"
    tail -n 8 "$logf" | sed 's/^/  /' || true
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G  swap=$(free -g | awk '/^Swap:/{print $2}')G"
df -h / | sed -n '1,2p'
free -h | sed -n '1,2p'

rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"

if command -v python >/dev/null 2>&1 \
    && python -c 'import sys; raise SystemExit(0 if sys.version_info[:2] == (3, 9) else 1)' 2>/dev/null; then
    PYTHON="$(command -v python)"
elif command -v python3.9 >/dev/null 2>&1; then
    PYTHON="$(command -v python3.9)"
else
    die "需要 Python 3.9（PyTorch 1.10.1 兼容环境）；当前 python: $(command -v python || echo none) $(python --version 2>&1 || true)"
fi
log "PYTHON=$PYTHON ($("$PYTHON" --version))"

echo "==== 1. 安装基础构建工具与 CUDA 11.8 toolkit ===="
sudo env DEBIAN_FRONTEND=noninteractive apt-get update -qq
sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
    ca-certificates curl wget gnupg2 git build-essential ninja-build file binutils pkg-config
sudo apt-get clean

CUDA_HOME="/usr/local/cuda-11.8"
if [ ! -x "$CUDA_HOME/bin/nvcc" ]; then
    keyring_deb="$WORK_DIR/cuda-keyring.deb"
    curl -fsSL --retry 3 -o "$keyring_deb" \
        "https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2204/x86_64/cuda-keyring_1.1-1_all.deb" \
        || die "下载 cuda-keyring 失败"
    sudo dpkg -i "$keyring_deb" >"$LOG_DIR/cuda-keyring.log" 2>&1 || die "安装 cuda-keyring 失败"
    sudo env DEBIAN_FRONTEND=noninteractive apt-get update -qq
    sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends cuda-toolkit-11-8 \
        || die "安装 cuda-toolkit-11-8 失败"
    sudo apt-get clean
fi
[ -x "$CUDA_HOME/bin/nvcc" ] || {
    ls -la /usr/local | sed -n '1,60p' || true
    die "未找到 $CUDA_HOME/bin/nvcc"
}
export CUDA_HOME CUDA_PATH="$CUDA_HOME" CUDACXX="$CUDA_HOME/bin/nvcc"
export PATH="$CUDA_HOME/bin:$PATH"
nvcc --version | tail -n 3
g++ --version | sed -n '1p'
ninja --version

echo "==== 2. 解析并克隆 TransFusion（官方）默认分支最新提交 ===="
if [ -n "${TRANSFUSION_REF:-}" ]; then
    git -c core.autocrlf=false clone --quiet --depth=1 --branch "$TRANSFUSION_REF" "$REPO_URL" "$SRC_DIR" \
        || die "git clone 失败：$REPO_URL @ $TRANSFUSION_REF"
else
    git -c core.autocrlf=false clone --quiet --depth=1 "$REPO_URL" "$SRC_DIR" \
        || die "git clone 失败：$REPO_URL"
fi
cd "$SRC_DIR"
REF="$(git rev-parse --abbrev-ref HEAD)"
COMMIT="$(git rev-parse HEAD)"
SHORT_COMMIT="${COMMIT:0:12}"
UPSTREAM_VERSION="$(sed -n "s/^__version__[[:space:]]*=[[:space:]]*['\"]\([^'\"]*\)['\"].*/\1/p" mmdet3d/version.py | head -n 1)"
VERSION="${UPSTREAM_VERSION:-commit-${SHORT_COMMIT}}"
for required in setup.py mmdet3d/version.py mmdet3d/ops/__init__.py mmdet3d/ops/spconv/src/all.cc \
                mmdet3d/ops/voxel/src/voxelization.cpp; do
    [ -f "$required" ] || die "源码缺少 $required"
done
# 兼容性补丁（不改上游历史）：PyTorch 1.10.1 绑定要求 index_put_ 使用 TensorList
# 形式的索引，上游 scatter_points_cuda.cu 传入单个 Tensor 会导致 nvcc 编译失败。
"$PYTHON" - <<'PY'
from pathlib import Path
p = Path("mmdet3d/ops/voxel/src/scatter_points_cuda.cu")
s = p.read_text()
old = "coors_map.index_put_(coors_id_argsort, coors_map_sorted);"
new = "coors_map.index_put_({coors_id_argsort}, coors_map_sorted);"
if old in s:
    p.write_text(s.replace(old, new))
elif new not in s:
    raise SystemExit("unexpected scatter_points_cuda.cu index_put_ call")
print("patched scatter_points_cuda.cu: index_put_ with TensorList index for PyTorch 1.10.1")
PY
log "ref=$REF commit=$COMMIT version=$VERSION"
printf 'ref=%s\ncommit=%s\nshort_commit=%s\nversion=%s\n' "$REF" "$COMMIT" "$SHORT_COMMIT" "$VERSION" >"$LOG_DIR/revision.txt"
printf '%s\n' "$VERSION" >"$LOG_DIR/version.txt"
printf '%s\n' "$COMMIT" >"$LOG_DIR/commit.txt"

echo "==== 3. 创建 Python 3.9 venv 并安装 PyTorch 1.10.1+cu113 ===="
"$PYTHON" -m venv "$VENV_DIR"
export PATH="$VENV_DIR/bin:$PATH"
export PIP_DISABLE_PIP_VERSION_CHECK=1
python --version
run_step pip-bootstrap python -m pip install --quiet --no-cache-dir \
    "pip==23.3.2" "setuptools==59.5.0" "wheel==0.38.4"
run_step pip-torch python -m pip install --quiet --no-cache-dir \
    "numpy==1.23.5" "typing_extensions==4.7.1" "torch==1.10.1+cu113" \
    -f https://download.pytorch.org/whl/torch_stable.html
run_step torch-check python -c "import torch; print('torch', torch.__version__, 'cuda', torch.version.cuda, 'cxx11_abi', torch._C._GLIBCXX_USE_CXX11_ABI); assert torch.__version__.startswith('1.10.1') and torch.version.cuda == '11.3'"

TORCH_LIB_DIR="$(python -c 'import os, torch; print(os.path.join(os.path.dirname(torch.__file__), "lib"))')"
export LD_LIBRARY_PATH="$CUDA_HOME/lib64:$TORCH_LIB_DIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
log "TORCH_LIB_DIR=$TORCH_LIB_DIR"

echo "==== 4. 编译 mmdet3d 全部自定义 C++/CUDA 扩展（setup.py build_ext --inplace）===="
export FORCE_CUDA=1
export MAX_JOBS="$JOBS"
log "FORCE_CUDA=$FORCE_CUDA MAX_JOBS=$MAX_JOBS TORCH_CUDA_ARCH_LIST=$TORCH_CUDA_ARCH_LIST"
build_start="$(date -u +%s)"
cd "$SRC_DIR"
run_step build python setup.py build_ext --inplace
build_seconds=$(( $(date -u +%s) - build_start ))
log "编译完成，耗时 ${build_seconds}s"
df -h / | sed -n '1,2p'
free -h | sed -n '1,2p'

echo "==== 5. 校验构建出的扩展 .so（数量/ELF/ldd/PyInit）===="
for spec in "${EXPECTED_MODULES[@]}"; do
    mod="${spec%%:*}"
    match="$(find "$SRC_DIR/mmdet3d/ops" -type f -name "${mod}.cpython-*.so" -print -quit)"
    [ -n "$match" ] || {
        find "$SRC_DIR/mmdet3d/ops" -maxdepth 3 -name '*.so' -o -name '*.o' | sed -n '1,80p' || true
        die "未生成预期扩展 ${mod}*.so"
    }
done
mapfile -t SO_FILES < <(find "$SRC_DIR/mmdet3d/ops" -type f -name '*.so' | sort)
[ "${#SO_FILES[@]}" -ge "${#EXPECTED_MODULES[@]}" ] || die "扩展数量不足：${#SO_FILES[@]} < ${#EXPECTED_MODULES[@]}"
log "自建扩展 .so 数量：${#SO_FILES[@]}"

LDD_SUMMARY="$LOG_DIR/ldd-check.log"
: >"$LDD_SUMMARY"
for so in "${SO_FILES[@]}"; do
    base="$(basename "$so")"
    mod="${base%%.*}"
    file_out="$(file "$so")"
    printf '%s\n' "$file_out" >>"$LDD_SUMMARY"
    printf '%s\n' "$file_out" | grep -Eq 'ELF 64-bit|shared object' || die "$base 非 64 位 ELF：$file_out"
    ldf="$LOG_DIR/ldd-${mod}.log"
    ldd "$so" >"$ldf" 2>&1 || true
    if grep -q 'not found' "$ldf"; then
        cat "$ldf" >&2
        die "$base 存在缺失动态库"
    fi
    nm -D --defined-only "$so" | grep -q "PyInit_${mod}$" || {
        nm -D --defined-only "$so" | tail -n 40 >&2 || true
        die "$base 缺少导出符号 PyInit_${mod}"
    }
    {
        echo "== $so"
        printf '%s\n' "$file_out"
        grep -E 'NEEDED|SONAME' <(readelf -d "$so" 2>/dev/null || true) | sed -n '1,25p'
        grep -c '=>' "$ldf" | sed 's/^/resolved_libs=/'
    } >>"$LDD_SUMMARY"
    log "  ok: $(echo "$so" | sed "s#^$SRC_DIR/##") ($(stat -c%s "$so") bytes)"
done
log "PASS: 全部 ${#SO_FILES[@]} 个扩展 ELF/ldd/PyInit 校验通过"

echo "==== 6. 冒烟测试（加载扩展 + 导出函数检查 + CPU 功能检查）===="
cat >"$WORK_DIR/smoke.py" <<'PYEOF'
import glob
import importlib.util
import os
import sys

import torch

src = sys.argv[1]
specs = sys.argv[2:]

mods = {}
for spec in specs:
    name, funcs = spec.split(":", 1)
    funcs = [f for f in funcs.split(",") if f]
    matches = glob.glob(
        os.path.join(src, "mmdet3d", "ops", "**", name + ".cpython-*.so"),
        recursive=True,
    )
    if len(matches) != 1:
        raise SystemExit(f"expected exactly one .so for {name}, got {matches}")
    so = matches[0]
    mod_spec = importlib.util.spec_from_file_location(name, so)
    if mod_spec is None or mod_spec.loader is None:
        raise SystemExit(f"cannot load spec for {so}")
    mod = importlib.util.module_from_spec(mod_spec)
    mod_spec.loader.exec_module(mod)
    missing = [f for f in funcs if not hasattr(mod, f)]
    if missing:
        raise SystemExit(f"{name} missing callables: {missing}")
    mods[name] = mod
    print(f"LOADED {name} <- {os.path.relpath(so, src)} ({len(funcs)} callables checked)")

# 纯 CPU 功能冒烟：点是否落入 3D 框（roiaware_pool3d_ext::points_in_boxes_cpu）
if "roiaware_pool3d_ext" not in mods:
    raise SystemExit("roiaware_pool3d_ext not loaded; cannot run CPU functional smoke")
boxes = torch.tensor([[0.0, 0.0, 0.0, 4.0, 2.0, 2.0, 0.0]], dtype=torch.float32)
pts = torch.tensor([[0.0, 0.0, 1.0], [10.0, 10.0, 1.0]], dtype=torch.float32)
idx = torch.zeros((1, 2), dtype=torch.int32)
rc = mods["roiaware_pool3d_ext"].points_in_boxes_cpu(boxes, pts, idx)
if rc != 1 or idx.tolist() != [[1, 0]]:
    raise SystemExit(f"points_in_boxes_cpu mismatch: rc={rc} idx={idx.tolist()}")
print(f"CPU_FUNCTIONAL_SMOKE=PASS points_in_boxes_cpu rc={rc} idx={idx.tolist()}")
print(f"torch={torch.__version__} torch_cuda={torch.version.cuda} cuda_available={torch.cuda.is_available()}")
print(f"ALL_EXTENSIONS_LOADED={len(mods)}")
PYEOF
run_step smoke python "$WORK_DIR/smoke.py" "$SRC_DIR" "${EXPECTED_MODULES[@]}"
cat "$LOG_DIR/smoke.log" | sed 's/^/  /'
grep -q "^ALL_EXTENSIONS_LOADED=${#EXPECTED_MODULES[@]}$" "$LOG_DIR/smoke.log" \
    || die "冒烟未加载全部扩展"
grep -q '^CPU_FUNCTIONAL_SMOKE=PASS ' "$LOG_DIR/smoke.log" \
    || die "冒烟 CPU 功能检查失败"
log "PASS: 扩展加载与 CPU 功能冒烟通过（无 GPU，未执行 CUDA 内核）"

echo "==== 7. 打包产物 ===="
PKG_NAME="transfusion-official-${VERSION}-${SHORT_COMMIT}-linux-x86_64-cu118-py39-sm70-86"
PKG_ROOT="$STAGE_DIR/$PKG_NAME"
rm -rf "$STAGE_DIR"
mkdir -p "$PKG_ROOT/share/doc/transfusion-official"
SO_RELS=()
for so in "${SO_FILES[@]}"; do
    rel="${so#$SRC_DIR/}"
    SO_RELS+=("$rel")
    mkdir -p "$PKG_ROOT/$(dirname "$rel")"
    cp -a "$so" "$PKG_ROOT/$rel"
done
if [ -d "$SRC_DIR/mmdet3d/ops/spconv/include" ]; then
    mkdir -p "$PKG_ROOT/mmdet3d/ops/spconv"
    cp -a "$SRC_DIR/mmdet3d/ops/spconv/include" "$PKG_ROOT/mmdet3d/ops/spconv/"
fi
cp "$SRC_DIR/LICENSE" "$PKG_ROOT/share/doc/transfusion-official/" 2>/dev/null || true
cp "$SRC_DIR/README.md" "$PKG_ROOT/share/doc/transfusion-official/" 2>/dev/null || true
cp "$LOG_DIR/version.txt" "$PKG_ROOT/VERSION"
cat >"$PKG_ROOT/BUILD_INFO.txt" <<EOF
project=XuyangBai/TransFusion (TransFusion: Robust LiDAR-Camera Fusion for 3D Object Detection with Transformers, CVPR 2022; mmdetection3d 0.11.0 fork)
repo=${REPO_URL}
ref=${REF}
commit=${COMMIT}
version=${VERSION}
python=$(python --version)
torch=1.10.1+cu113 (torch.version.cuda=11.3 wheel)
cxx11_abi=$(python -c 'import torch; print(int(torch._C._GLIBCXX_USE_CXX11_ABI))')
cuda_toolkit=$(nvcc --version | tail -n 1)
cuda_archs=${TORCH_CUDA_ARCH_LIST}
compiler=$(g++ --version | sed -n '1p')
build_type=Release
build_command=FORCE_CUDA=1 MAX_JOBS=${JOBS} python setup.py build_ext --inplace
build_seconds=${build_seconds}
extensions=${#SO_FILES[@]} (${SO_RELS[*]})
scope=mmdet3d 0.11 custom C++/CUDA extension modules built verbatim from upstream setup.py (spconv/voxel/iou3d/roiaware/pointnet2 ops); mmcv/mmdet (upstream runtime mmdet 2.10.0 + mmcv 1.2.4) and datasets not installed
smoke=.so loaded via importlib + exported callable checks + roiaware_pool3d_ext::points_in_boxes_cpu CPU check; ELF/ldd/PyInit symbols verified; no GPU kernel executed on runner
compat_patch=mmdet3d/ops/voxel/src/scatter_points_cuda.cu: coors_map.index_put_(coors_id_argsort, coors_map_sorted) -> coors_map.index_put_({coors_id_argsort}, coors_map_sorted) for PyTorch 1.10.1
built_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
TAR_NAME="${PKG_NAME}.tar.gz"
tar -C "$STAGE_DIR" -czf "$ART_DIR/$TAR_NAME" "$PKG_NAME"

cp "$LOG_DIR/version.txt" "$ART_DIR/version.txt"
cp "$LOG_DIR/commit.txt" "$ART_DIR/commit.txt"
cp "$LOG_DIR/revision.txt" "$ART_DIR/revision.txt"
cp "$LOG_DIR/smoke.log" "$ART_DIR/smoke.log"
cp "$LDD_SUMMARY" "$ART_DIR/ldd-check.txt"
cp "$PKG_ROOT/BUILD_INFO.txt" "$ART_DIR/BUILD_INFO.txt"
tail -n 500 "$LOG_DIR/build.log" >"$ART_DIR/build-tail.log" 2>/dev/null || true

tar -tzf "$ART_DIR/$TAR_NAME" >"$LOG_DIR/tar-list.txt"
grep -q 'voxel_layer' "$LOG_DIR/tar-list.txt" || die "打包产物缺少 voxel_layer"
grep -q 'sparse_conv_ext' "$LOG_DIR/tar-list.txt" || die "打包产物缺少 sparse_conv_ext"
log "tarball: $TAR_NAME ($(stat -c%s "$ART_DIR/$TAR_NAME") bytes, $(wc -l < "$LOG_DIR/tar-list.txt") entries)"
(
    cd "$ART_DIR"
    find . -maxdepth 1 -type f ! -name SHA256SUMS.txt -printf '%f\n' | sort | xargs sha256sum >SHA256SUMS.txt
)
cat "$ART_DIR/SHA256SUMS.txt" | sed 's/^/  /'
ls -lh "$ART_DIR" | sed 's/^/  /'
du -sh "$ART_DIR" | sed 's/^/  /'
echo "PASS: TransFusion（官方）${VERSION} 扩展源码编译与打包完成（commit=${COMMIT}）"
