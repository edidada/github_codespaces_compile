#!/bin/bash
# TorchTPU（google-pytorch/torch_tpu，Google × Meta/PyTorch 团队开源的 TPU 原生后端）源码编译。
#
# 上游：https://github.com/google-pytorch/torch_tpu
# 产物：pip wheel（torch_tpu-<ver>-cp312-cp312-manylinux_2_31_x86_64.whl）
#
# 上游的构建方式是 Bazel（bzlmod）编原生扩展 + XLA/MLIR 后端：
#   ci/build_wheels.sh --release --output-dir dist 3.12 -- --config=wheel_release --config=no_rbe
# 其中：
#   - `--config=wheel_common` 是硬要求（设 //:wheel_build=True，把 XLA 后端收敛成单个
#     libxla_base.so；缺了它编出来的 wheel 一 import 就会因重复静态注册而崩）；
#   - wheel_release = wheel_common + 去掉 nightly glue（发布渠道用）；
#   - wheel_common 默认开 RBE 远程执行（需要 Google 凭据），必须在其后追加 --config=no_rbe；
#   - v0.2.0 的 no_rbe 不会清掉 RBE 配置带进来的 --jobs=200 和 --extra_execution_platforms，
#     所以这里再显式追加 --jobs=N 和 --extra_execution_platforms=，否则 4 核 runner 会被
#     200 并发直接 OOM。
#
# 上游 CI 在 Google 自有的 16 核机器 + ml-build 容器里跑（私有 RBE），我们用 GitHub 托管
# runner（4 vCPU / 16 GB / 小磁盘）跑不了 RBE，所以：
#   - 用同一个公开容器镜像 us-docker.pkg.dev/.../ml-build（匿名可拉，约 1.6 GB 压缩）
#     通过 docker run 执行构建，保证工具链（clang / bazelisk / python3.12）与上游一致；
#   - 限制 bazel 并发并先清盘（由 workflow 负责清盘 + 加 swap）。
#
# 首次全量要编 LLVM/MLIR + XLA + torch_tpu 扩展，属于超重构建，GitHub 托管 runner 上
# 可能要数小时；脚本里每 60 秒打一行心跳，方便看进度。
set -euo pipefail

TORCHTPU_REF="${TORCHTPU_REF:-}"                 # 空 = 自动取最新稳定 tag（vX.Y.Z）
TORCHTPU_GIT_URL="${TORCHTPU_GIT_URL:-https://github.com/google-pytorch/torch_tpu.git}"
TORCHTPU_PY_VERSION="${TORCHTPU_PY_VERSION:-3.12}"
TORCHTPU_BAZEL_JOBS="${TORCHTPU_BAZEL_JOBS:-3}"
TORCHTPU_BUILD_IMAGE="${TORCHTPU_BUILD_IMAGE:-us-docker.pkg.dev/ml-oss-artifacts-published/ml-public-container/ml-build@sha256:b2c17f237085d2c4da3934d5b1a3e0c776e032a1e6720050d4fd64b99384e449}"

WORK_DIR="${REPOSITORY_ROOT:-$PWD}/_torchtpu_build"
LOG_DIR="$WORK_DIR/logs"
ART_DIR="$WORK_DIR/artifacts"
SRC_DIR="$WORK_DIR/torch_tpu"

tt_die() { echo "FATAL: $*" >&2; exit 1; }
log() { echo "[$(date -u +%H:%M:%S)] $*"; }

# $1 比 $2 新 -> 0。只认点分数字，Bash 3.2 兼容。
tt_newer() {
    local -a xa=() ya=()
    IFS=. read -r -a xa <<<"$1"
    IFS=. read -r -a ya <<<"$2"
    local n=${#xa[@]}
    if [ ${#ya[@]} -gt "$n" ]; then n=${#ya[@]}; fi
    local i=0 a b
    while [ "$i" -lt "$n" ]; do
        a="${xa[$i]:-0}"; b="${ya[$i]:-0}"
        a="${a%%[!0-9]*}"; b="${b%%[!0-9]*}"
        a="${a:-0}"; b="${b:-0}"
        if [ "$((10#$a))" -gt "$((10#$b))" ]; then return 0; fi
        if [ "$((10#$a))" -lt "$((10#$b))" ]; then return 1; fi
        i=$((i + 1))
    done
    return 1
}

echo "==== 0. 宿主环境 ===="
uname -a
sed -n 's/^PRETTY_NAME=//p' /etc/os-release | sed -n '1p' | tr -d '"' || true
echo "nproc=$(nproc)  mem=$(free -g | awk '/^Mem:/{print $2}')G  swap=$(free -g | awk '/^Swap:/{print $2}')G"
df -h / | sed -n '1,2p'
for p in git docker unzip sha256sum file; do
    command -v "$p" >/dev/null 2>&1 || tt_die "缺少 $p"
done
echo "docker: $(docker --version)"

echo "==== 1. 解析版本 ===="
rm -rf "$WORK_DIR"
mkdir -p "$LOG_DIR" "$ART_DIR"
if [ -z "$TORCHTPU_REF" ]; then
    git ls-remote --tags "$TORCHTPU_GIT_URL" \
        | sed -n 's#.*refs/tags/\([^{}]*\)$#\1#p' >"$WORK_DIR/tags-all.txt" || true
    # 只收 vX.Y[.Z] 这种纯版本 tag；0.2.0-docs 之类附属 tag 排除
    sed -n 's/^v\([0-9][0-9]*\(\.[0-9][0-9]*\)*\)$/\1/p' "$WORK_DIR/tags-all.txt" >"$WORK_DIR/tags-num.txt" || true
    if [ -s "$WORK_DIR/tags-num.txt" ]; then
        best=""
        while IFS= read -r t; do
            [ -n "$t" ] || continue
            if [ -z "$best" ] || tt_newer "$t" "$best"; then best="$t"; fi
        done <"$WORK_DIR/tags-num.txt"
        TORCHTPU_REF="v$best"
        log "最新稳定 tag = $TORCHTPU_REF"
    else
        TORCHTPU_REF="main"
        log "上游没有版本 tag，退回默认分支 main"
    fi
fi
log "TORCHTPU_REF = $TORCHTPU_REF"

echo "==== 2. 取源码 ===="
# 仓库 2 GB 级别（含文档/测试大文件），浅克隆只取当前快照
git -c core.autocrlf=false clone --quiet --depth=1 --branch "$TORCHTPU_REF" "$TORCHTPU_GIT_URL" "$SRC_DIR" \
    || tt_die "git clone 失败：$TORCHTPU_GIT_URL @ $TORCHTPU_REF"
cd "$SRC_DIR"
COMMIT="$(git rev-parse HEAD)"
VERSION="$(sed -n 's/^version[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' pyproject.toml | sed -n '1p')"
BAZEL_VER="$(tr -d ' \r\n' < .bazelversion 2>/dev/null || echo '?')"
log "commit=$COMMIT  version=${VERSION:-?}  bazel=${BAZEL_VER}"
du -sh "$SRC_DIR" | sed 's/^/  src size: /'
df -h / | sed -n '2p'

echo "==== 2b. 修补过期的 torch 2.15.0 锁哈希 ===="
# v0.2.0 打 tag 时 PyTorch 2.15.0 还是 RC，requirements_torch_2_15_0.txt 锁的是
# /whl/test/cpu 里 RC 轮子的哈希；2026-10-28 正式版发布后同一文件名（2.15.0+cpu）
# 的轮子内容变了，pip 校验时报 "THESE PACKAGES DO NOT MATCH THE HASHES"。
# 上游 main 已重新 lock；这里对 v0.2.0 就地补上正式版 manylinux x86_64 轮子哈希
# （来自 https://download.pytorch.org/whl/cpu/torch/），让 rules_python 正常拉轮子。
TT_LOCK="requirements/requirements_torch_2_15_0.txt"
if [ -f "$TT_LOCK" ] && ! grep -q 'f089c94912c955269a20e5fee6b6a371209b610849c9ece26e908a748d87a723' "$TT_LOCK"; then
    python3 - "$TT_LOCK" <<'PY'
import sys
p = sys.argv[1]
new_hashes = [
    # torch-2.15.0+cpu cp311/cp312/cp313/cp314/cp314t manylinux_2_28_x86_64
    "cee15855a32ad89a9bb27b8a9d6e07a859dcd2e11ed1b5561f3d6206e31a103b",
    "0955c7e3446326293f48af18fad67872fa31dee5a36a87690eb9e5be8b465be3",
    "0f6f69701b2d38ddc412364dfb92e2e13e74960d33fa3573b4930ced626e81c7",
    "f089c94912c955269a20e5fee6b6a371209b610849c9ece26e908a748d87a723",
    "17d66ae6f8a49d4dfca368b50b7dc15f7129175e80b4ae2832dfa0cce86d3159",
]
lines = open(p, encoding="utf-8").read().splitlines()
start = next((i for i, l in enumerate(lines) if l.startswith("torch==")), None)
if start is None:
    sys.exit(0)
end = start
while end < len(lines) and lines[end].rstrip().endswith("\\"):
    end += 1
head = lines[start].rstrip().rstrip("\\").rstrip()
hashes = []
for l in lines[start + 1:end + 1]:
    s = l.strip().rstrip("\\").strip()
    if s.startswith("--hash="):
        hashes.append(s[len("--hash="):])
for h in new_hashes:
    if ("sha256:" + h) not in hashes:
        hashes.append("sha256:" + h)
block = [head + " \\"]
for i, h in enumerate(hashes):
    block.append("    --hash=" + h + (" \\" if i < len(hashes) - 1 else ""))
out = lines[:start] + block + lines[end + 1:]
open(p, "w", encoding="utf-8").write("\n".join(out) + "\n")
print(f"patched {p}: {len(hashes)} hashes")
PY
    log "已修补 $TT_LOCK（补入 torch 2.15.0+cpu 正式版轮子哈希）"
else
    log "$TT_LOCK 无需修补（已含正式版哈希或文件不存在）"
fi
grep -c 'hash=sha256' "$TT_LOCK" | sed 's/^/  tt_lock hashes: /' || true

echo "==== 3. 拉构建镜像 ===="
log "docker pull $TORCHTPU_BUILD_IMAGE"
docker pull "$TORCHTPU_BUILD_IMAGE" >"$LOG_DIR/docker_pull.log" 2>&1 || {
    tail -n 20 "$LOG_DIR/docker_pull.log"; tt_die "docker pull 失败"
}
docker image inspect --format 'image size={{.Size}} bytes id={{.Id}}' "$TORCHTPU_BUILD_IMAGE"
df -h / | sed -n '2p'

echo "==== 4. 在 ml-build 容器里执行上游 ci/build_wheels.sh ===="
echo "INFO: python=${TORCHTPU_PY_VERSION} jobs=${TORCHTPU_BAZEL_JOBS} config=wheel_release+no_rbe"
build_log="$LOG_DIR/bazel-build.log"
# 轮询器：每 60 秒在日志里打一行当前时间和日志字节数（心跳），日志本身由 bazel 写
(
  while true; do
    sleep 60
    echo "[heartbeat $(date -u +%H:%M:%S)] log_bytes=$(wc -c <"$build_log" 2>/dev/null || echo 0)"
  done
) &
HB_PID=$!
trap 'kill $HB_PID 2>/dev/null || true' EXIT

set +e
docker run --rm --shm-size=2g \
    -e WHEEL_VERSION_EXTRAS= \
    -v "$SRC_DIR:/workspace" \
    -v "$ART_DIR:/out" \
    -w /workspace \
    "$TORCHTPU_BUILD_IMAGE" \
    bash -lc "ci/build_wheels.sh --release --output-dir /out ${TORCHTPU_PY_VERSION} -- --config=wheel_release --config=no_rbe --jobs=${TORCHTPU_BAZEL_JOBS} --extra_execution_platforms= --color=yes --curses=no" \
    >>"$build_log" 2>&1
rc=$?
set -e
kill $HB_PID 2>/dev/null || true
trap - EXIT

if [ "$rc" -ne 0 ]; then
    echo "---- bazel-build.log 末尾 120 行 ----"
    tail -n 120 "$build_log"
    echo "---- 关键报错行 ----"
    grep -nE 'ERROR:|FATAL|No space left|Killed|OutOfMemory|Out of memory' "$build_log" | tail -n 20 || true
    tt_die "TorchTPU ${TORCHTPU_REF} 构建失败（docker rc=$rc，完整日志见 artifact bazel-build.log）"
fi
grep -E 'Target //ci/wheel:torch_tpu_wheel|Build completed|Built wheels|^total ' "$build_log" | tail -n 8 || true

echo "==== 5. 产物验活 ===="
shopt -s nullglob
whls=("$ART_DIR"/*.whl)
shopt -u nullglob
[ "${#whls[@]}" -ge 1 ] || {
    echo "---- /out 内容 ----"; ls -la "$ART_DIR"
    tt_die "构建跑完但 /out 里没有 .whl"
}
echo "INFO: 产出 ${#whls[@]} 个 wheel：$(basename -a "${whls[@]}" | tr '\n' ' ')"
WHL="${whls[0]}"
whl_size="$(stat -c%s "$WHL")"
[ "$whl_size" -gt 10485760 ] || tt_die "wheel 只有 $whl_size 字节，不像正经产物"
unzip -tq "$WHL" >"$LOG_DIR/wheel_zip_test.log" 2>&1 || { tail -n 10 "$LOG_DIR/wheel_zip_test.log"; tt_die "wheel zip 完整性失败"; }
unzip -Z1 "$WHL" >"$ART_DIR/wheel-filelist.txt"
entry_count="$(wc -l <"$ART_DIR/wheel-filelist.txt" | tr -d ' ')"
log "wheel=$(basename "$WHL") size=${whl_size} bytes entries=${entry_count}"
for must in 'torch_tpu/__init__.py' 'libxla_base.so' '.dist-info/METADATA' '.dist-info/WHEEL' '.dist-info/RECORD'; do
    if grep -q "$must" "$ART_DIR/wheel-filelist.txt"; then
        echo "PASS: wheel 内含 $must"
    else
        tt_die "wheel 里缺 $must"
    fi
done
echo "---- wheel 里的 .so ----"
unzip -l "$WHL" | awk 'NR>3 && /\.so$/ {printf "  %12d  %s\n", $1, $4}' | sort -k2 || true
so_count="$(grep -c '\.so$' "$ART_DIR/wheel-filelist.txt" || true)"
[ "$so_count" -ge 2 ] || tt_die "wheel 里只有 $so_count 个 .so，不像多 ABI 布局"

echo "---- METADATA / WHEEL ----"
unzip -p "$WHL" '*.dist-info/METADATA' >"$LOG_DIR/METADATA.txt"
unzip -p "$WHL" '*.dist-info/WHEEL' >"$LOG_DIR/WHEEL.txt"
grep -E '^(Name|Version|Requires-Python|Requires-Dist): ' "$LOG_DIR/METADATA.txt" | head -n 20 | sed 's/^/  /'
grep -E '^(Wheel-Version|Generator|Root-Is-Purelib|Tag): ' "$LOG_DIR/WHEEL.txt" | sed 's/^/  /'
whl_version="$(sed -n 's/^Version: //p' "$LOG_DIR/METADATA.txt" | sed -n '1p')"
whl_name="$(sed -n 's/^Name: //p' "$LOG_DIR/METADATA.txt" | sed -n '1p')"
[ "$whl_name" = "torch_tpu" ] || tt_die "wheel Name=$whl_name，不是 torch_tpu"
[ -n "$VERSION" ] || VERSION="$whl_version"
case "$whl_version" in "$VERSION"*) echo "PASS: wheel 版本 $whl_version 与 pyproject 的 $VERSION 一致" ;; *) tt_die "wheel 版本 $whl_version 对不上 pyproject $VERSION" ;; esac

# 抽一个 .so 验证 ELF 架构（x86-64 共享库）
so_rel="$(grep 'libxla_base\.so$' "$ART_DIR/wheel-filelist.txt" | head -n 1)"
mkdir -p "$WORK_DIR/check"
unzip -q -o "$WHL" "$so_rel" -d "$WORK_DIR/check"
so_file="$(find "$WORK_DIR/check" -name 'libxla_base.so' | head -n 1)"
file "$so_file" | sed 's/^/  /'
case "$(file -b "$so_file")" in
    *ELF*64-bit*LSB*shared*object*x86-64*) echo "PASS: libxla_base.so 是 x86-64 ELF 共享库" ;;
    *) tt_die "libxla_base.so 不是预期的 x86-64 ELF 共享库" ;;
esac

echo "==== 6. 归档 ===="
cp "$build_log" "$ART_DIR/bazel-build.log" || true
cat >"$ART_DIR/VERSION.txt" <<EOF
project=google-pytorch/torch_tpu
repo=${TORCHTPU_GIT_URL}
ref=${TORCHTPU_REF}
commit=${COMMIT}
version=${VERSION}
wheel_version=${whl_version}
wheel=$(basename "$WHL")
python=${TORCHTPU_PY_VERSION}
bazel=${BAZEL_VER}
build_cmd=ci/build_wheels.sh --release --config=wheel_release --config=no_rbe --jobs=${TORCHTPU_BAZEL_JOBS}
build_image=${TORCHTPU_BUILD_IMAGE}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
( cd "$ART_DIR" && sha256sum -- *.whl >sha256sums.txt )
cat "$ART_DIR/sha256sums.txt"
ls -lh "$ART_DIR" | sed 's/^/  /'
echo "PASS: TorchTPU ${VERSION} wheel 构建完成（${whl_version}，$(basename "$WHL")，${whl_size} 字节）"