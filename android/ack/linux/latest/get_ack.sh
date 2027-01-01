#!/bin/bash
# Android Common Kernel (ACK) GKI arm64 源码同步与 Bazel/Kleaf 构建。
#
# 上游代码与清单分离：
#   清单仓库：https://android.googlesource.com/kernel/manifest
#   默认分支：common-android17-6.18（Android 17 / Linux 6.18）
# 官方文档的构建流程：
#   repo init -u https://android.googlesource.com/kernel/manifest -b common-android17-6.18
#   repo sync
#   tools/bazel run //common:kernel_aarch64_dist -- --destdir=$DIST_DIR
#
# 托管 runner 只有 4 vCPU / 16 GB 内存 / 十几 GB 初始空闲磁盘，而 ACK 清单包含
# GBL、U-Boot、Fuchsia SDK、VMM、Pixel 设备模块等大量与 GKI 内核无关的仓库。
# 因此这里只选择性同步 //common:kernel_aarch64_dist 实际需要的项目，并用
# --config=fast（隐含 --config=local，减少 sandbox 复制和中间产物）构建。
# 同时传入 --ignore_missing_projects，允许 repo 清单中存在但未同步的项目。
#
# 产物：_ack_build/artifacts/android-ack-<manifest-branch>-linux-aarch64.tar.gz
#       其中包含完整的 kernel_aarch64_dist 输出（Image*、vmlinux、System.map、
#       boot*.img、modules、gki-info.txt 等）以及 BUILD_INFO.txt；旁边另存
#       BUILD_INFO.txt 和 tar.gz 的 sha256。
set -euo pipefail

ACK_BRANCH="${ACK_BRANCH:-common-android17-6.18}"
ACK_MANIFEST_URL="${ACK_MANIFEST_URL:-https://android.googlesource.com/kernel/manifest}"
ACK_REPO_LAUNCHER_URL="${ACK_REPO_LAUNCHER_URL:-https://storage.googleapis.com/git-repo-downloads/repo}"
ACK_BUILD_TARGET="${ACK_BUILD_TARGET:-//common:kernel_aarch64_dist}"
SYNC_DEPTH="${SYNC_DEPTH:-1}"
JOBS="${JOBS:-}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../../.." && pwd)"
ARTIFACT_DIR="${REPO_ROOT}/_ack_build/artifacts"
WORK_DIR="${ACK_WORK_DIR:-${RUNNER_WORKSPACE:-${HOME:-/tmp}}/ack-build}"

echo "==== ACK 构建参数 ===="
echo "ACK_BRANCH       = ${ACK_BRANCH}"
echo "ACK_MANIFEST_URL = ${ACK_MANIFEST_URL}"
echo "ACK_BUILD_TARGET = ${ACK_BUILD_TARGET}"
echo "ACK_WORK_DIR     = ${WORK_DIR}"
echo "ARTIFACT_DIR     = ${ARTIFACT_DIR}"
echo "SYNC_DEPTH       = ${SYNC_DEPTH}"

[ "$(uname -s)" = "Linux" ] || { echo "FATAL: ACK/Kleaf 构建只能在 Linux 上运行" >&2; exit 1; }
[ "$(uname -m)" = "x86_64" ] || { echo "FATAL: Android 预编译工具链只覆盖 x86_64 宿主，当前 $(uname -m)" >&2; exit 1; }

# 1. 依赖检查。托管 runner 通常已预装；缺了就用 apt 补齐。
need=(git curl python3 tar gzip unzip zip cpio rsync file gpg)
missing=()
for c in "${need[@]}"; do
    command -v "${c}" >/dev/null 2>&1 || missing+=("${c}")
done
if [ "${#missing[@]}" -gt 0 ]; then
    echo "==== 安装缺失依赖: ${missing[*]} ===="
    SUDO=""; [ "$(id -u)" != "0" ] && SUDO="sudo"
    ${SUDO} apt-get update -y
    ${SUDO} apt-get install -y --no-install-recommends "${missing[@]}"
fi
for c in "${need[@]}"; do
    command -v "${c}" >/dev/null 2>&1 || { echo "FATAL: 缺少命令 ${c}" >&2; exit 1; }
done

TOTAL_CPU="$(nproc)"
MEM_GB="$(awk '/MemTotal/ {printf "%d", $2/1024/1024}' /proc/meminfo)"
if [ -z "${JOBS}" ]; then
    by_mem=$(( MEM_GB / 4 ))
    [ "${by_mem}" -lt 1 ] && by_mem=1
    JOBS="${TOTAL_CPU}"
    [ "${by_mem}" -lt "${JOBS}" ] && JOBS="${by_mem}"
    [ "${JOBS}" -gt 8 ] && JOBS=8
fi
echo "CPU=${TOTAL_CPU} MEM=${MEM_GB}GB JOBS=${JOBS}"

mkdir -p "${WORK_DIR}"
WORK_REAL="$(cd "${WORK_DIR}" && pwd -P)"
mkdir -p "${ARTIFACT_DIR}"
rm -rf "${ARTIFACT_DIR:?}"/*

# 2. 磁盘体检。清理 runner 后仍不足就直接失败，避免 sync 到一半写爆盘。
FREE_GB="$(df -BG --output=avail "${WORK_REAL}" | tail -1 | tr -dc '0-9')"
echo "==== 工作目录空闲磁盘: ${FREE_GB} GB ===="
MIN_FREE_GB="${ACK_MIN_FREE_GB:-25}"
if [ "${FREE_GB}" -lt "${MIN_FREE_GB}" ]; then
    echo "FATAL: ${WORK_REAL} 只剩 ${FREE_GB} GB 空闲，低于阈值 ${MIN_FREE_GB} GB。" >&2
    df -h "${WORK_REAL}" >&2 || true
    exit 1
fi
if [ "${MEM_GB}" -lt 16 ]; then
    echo "WARN: 内存只有 ${MEM_GB} GB，内核链接阶段可能内存不足。" >&2
fi

# 3. repo 启动器与 git 基础配置。
mkdir -p "${HOME}/.bin"
curl -fsSL "${ACK_REPO_LAUNCHER_URL}" -o "${HOME}/.bin/repo"
chmod +x "${HOME}/.bin/repo"
export PATH="${HOME}/.bin:${PATH}"
repo --version | head -5 || true

git config --global --get user.name >/dev/null 2>&1 || git config --global user.name "GitHub Actions"
git config --global --get user.email >/dev/null 2>&1 || git config --global user.email "actions@github.com"
git config --global core.autocrlf false

# 4. repo init + 选择性 sync。
# 只列出 GKI arm64 构建需要的清单项目；GBL/U-Boot/Fuchsia/VMM/Pixel 设备模块等跳过。
SYNC_PROJECTS=(
    build/kernel
    common
    prebuilts/clang/host/linux-x86
    prebuilts/clang-tools
    prebuilts/build-tools
    prebuilts/kernel-build-tools
    prebuilts/rust-toolchain/linux-x86
    prebuilts/ndk-r27
    prebuilts/gcc/linux-x86/host/x86_64-linux-glibc2.17-4.8
    prebuilts/jdk/jdk11
    external/argp-standalone
    external/avb
    external/dtc
    external/dwarves
    external/kmod
    external/libcap
    external/libcap-ng
    external/lz4
    external/obstack
    external/pigz
    external/toybox
    external/zlib
    external/zopfli
    external/zstd
    external/python/absl-py
    external/bazel-contrib-bazel_features
    external/bazel-contrib-rules_devicetree
    external/bazel-contrib-supply-chain
    external/bazel-skylib
    external/bazelbuild-bazel-central-registry
    external/bazelbuild-platforms
    external/bazelbuild-rules_cc
    external/bazelbuild-rules_license
    external/bazelbuild-rules_pkg
    external/bazelbuild-rules_python
    external/bazelbuild-rules_rust
    external/bazelbuild-rules_shell
    external/rust/android-crates-io
)

cd "${WORK_REAL}"
if [ ! -d .repo ]; then
    echo "==== repo init ${ACK_BRANCH} ===="
    repo init -u "${ACK_MANIFEST_URL}" -b "${ACK_BRANCH}" \
        --depth="${SYNC_DEPTH}" --manifest-depth=1 --no-tags \
        -g all --no-use-superproject
else
    echo "==== 复用已有 .repo，重新 init ${ACK_BRANCH} ===="
    repo init -u "${ACK_MANIFEST_URL}" -b "${ACK_BRANCH}" \
        --depth="${SYNC_DEPTH}" --manifest-depth=1 --no-tags \
        -g all --no-use-superproject
fi

echo "==== repo sync（选择性同步 ${#SYNC_PROJECTS[@]} 个项目）===="
if [ "${ACK_SYNC_ALL:-0}" = "1" ]; then
    echo "ACK_SYNC_ALL=1：同步清单内全部项目"
    repo sync -c -j"${JOBS}" --no-tags --fail-fast --force-sync
else
    repo sync -c -j"${JOBS}" --no-tags --fail-fast --force-sync "${SYNC_PROJECTS[@]}"
fi

echo "==== 同步后仓库状态 ===="
du -sh "${WORK_REAL}/.repo" 2>/dev/null | tail -1 || true
du -sh "${WORK_REAL}" 2>/dev/null | tail -1 || true
df -h "${WORK_REAL}" || true

# 5. 校验关键源码/工具目录与链接文件。
for d in \
    build/kernel \
    common \
    prebuilts/clang/host/linux-x86 \
    prebuilts/clang-tools \
    prebuilts/build-tools \
    prebuilts/kernel-build-tools \
    prebuilts/rust-toolchain/linux-x86 \
    prebuilts/ndk-r27 \
    prebuilts/jdk/jdk11 \
    external/zlib \
    external/zstd \
    external/dwarves; do
    if [ ! -d "${d}" ]; then
        echo "FATAL: repo sync 后缺少目录 ${d}" >&2
        exit 1
    fi
done

if [ ! -e tools/bazel ]; then
    mkdir -p tools
    rm -f tools/bazel
    ln -s ../build/kernel/kleaf/bazel.sh tools/bazel
fi
if [ ! -e MODULE.bazel ]; then
    rm -f MODULE.bazel
    ln -s build/kernel/kleaf/bzlmod/bazel.MODULE.bazel MODULE.bazel
fi
[ -f build/kernel/kleaf/bazel.sh ] || { echo "FATAL: 缺少 build/kernel/kleaf/bazel.sh" >&2; exit 1; }
chmod +x build/kernel/kleaf/bazel.sh
[ -e tools/bazel ] || { echo "FATAL: 缺少 tools/bazel" >&2; exit 1; }
[ -e MODULE.bazel ] || { echo "FATAL: 缺少 MODULE.bazel" >&2; exit 1; }
[ -x prebuilts/kernel-build-tools/bazel/linux-x86_64/bazel ] || {
    echo "FATAL: 缺少 prebuilts/kernel-build-tools 里的 bazel 可执行文件" >&2
    exit 1
}

MANIFEST_REV="$(git -C .repo/manifests rev-parse HEAD 2>/dev/null || echo unknown)"
COMMON_REV="$(git -C common rev-parse HEAD 2>/dev/null || echo unknown)"
BUILD_KERNEL_REV="$(git -C build/kernel rev-parse HEAD 2>/dev/null || echo unknown)"
CLANG_REV="$(git -C prebuilts/clang/host/linux-x86 rev-parse HEAD 2>/dev/null || echo unknown)"
echo "manifest_rev=${MANIFEST_REV}"
echo "common_rev=${COMMON_REV}"
echo "build_kernel_rev=${BUILD_KERNEL_REV}"
echo "clang_rev=${CLANG_REV}"

# 保存一份固定清单用于取证（缺少未同步项目时失败也不阻塞主构建）。
repo manifest -r -o "${WORK_REAL}/manifest-pinned.xml" 2>/dev/null \
    || repo manifest -o "${WORK_REAL}/manifest-pinned.xml" 2>/dev/null \
    || true

# 6. Bazel/Kleaf 构建。
DIST_DIR="${WORK_REAL}/ack-dist"
rm -rf "${DIST_DIR}"
mkdir -p "${DIST_DIR}"
BUILD_LOG="${WORK_REAL}/build.log"
BUILD_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "==== tools/bazel run --config=fast ${ACK_BUILD_TARGET} ===="
set +e
tools/bazel run \
    --config=fast \
    --jobs="${JOBS}" \
    --make_jobs="${JOBS}" \
    --ignore_missing_projects \
    --verbose_failures \
    "${ACK_BUILD_TARGET}" -- --destdir="${DIST_DIR}" 2>&1 | tee "${BUILD_LOG}"
BUILD_RC="${PIPESTATUS[0]}"
set -e
if [ "${BUILD_RC}" -ne 0 ]; then
    echo "FATAL: Bazel/Kleaf 构建失败，退出码 ${BUILD_RC}；日志尾部：" >&2
    tail -120 "${BUILD_LOG}" >&2 || true
    exit "${BUILD_RC}"
fi

echo "==== 构建产物清单（${DIST_DIR}）===="
find "${DIST_DIR}" -maxdepth 4 -type f -printf '%12s  %P\n' | sort -k2
du -sh "${DIST_DIR}" 2>/dev/null || true
df -h "${WORK_REAL}" || true

# 7. 校验产物是真实可用的 arm64 GKI 内核产物。
fail() { echo "FATAL: $*" >&2; exit 1; }

for f in Image Image.gz Image.lz4 Image.lzma Image.zst vmlinux System.map \
         modules.builtin modules.builtin.modinfo boot.img gki-info.txt; do
    [ -s "${DIST_DIR}/${f}" ] || fail "缺少或空的产物 ${f}"
done
[ -s "${DIST_DIR}/Image" ] || fail "Image 为空"
[ -s "${DIST_DIR}/Image.gz" ] || fail "Image.gz 为空"
gzip -t "${DIST_DIR}/Image.gz" || fail "Image.gz gzip 校验失败"
grep -aq 'Linux version' "${DIST_DIR}/vmlinux" || fail "vmlinux 中找不到 Linux version"
grep -q ' _stext$' "${DIST_DIR}/System.map" || fail "System.map 中找不到 _stext"
[ "$(head -c 8 "${DIST_DIR}/boot.img")" = "ANDROID!" ] || fail "boot.img 不是 Android boot image（magic 不符）"

python3 - "${DIST_DIR}/vmlinux" "${DIST_DIR}/Image" <<'PY'
import struct
import sys

vmlinux, image = sys.argv[1], sys.argv[2]
with open(vmlinux, "rb") as f:
    hdr = f.read(20)
if len(hdr) < 20 or hdr[:4] != b"\x7fELF":
    raise SystemExit("vmlinux is not ELF")
if struct.unpack_from("<H", hdr, 18)[0] != 183:
    raise SystemExit("vmlinux is not AArch64 (e_machine != 183)")

with open(image, "rb") as f:
    hdr = f.read(64)
if len(hdr) < 60 or hdr[56:60] != b"ARMd":
    raise SystemExit("Image does not have ARM64 Linux Image magic at 0x38")
PY

MODULE_FOUND=0
if find "${DIST_DIR}" -type f -name '*.ko' -print -quit | grep -q .; then
    MODULE_FOUND=1
    echo "kernel modules: found unpacked .ko files"
else
    while IFS= read -r archive; do
        [ -n "${archive}" ] || continue
        if tar -tzf "${archive}" 2>/dev/null | grep -q '\.ko$'; then
            MODULE_FOUND=1
            echo "kernel modules: found .ko inside ${archive}"
            break
        fi
    done < <(find "${DIST_DIR}" -maxdepth 2 -type f -name '*.tar.gz' | sort)
fi
[ "${MODULE_FOUND}" = "1" ] || fail "dist 中找不到任何 .ko 模块"

file "${DIST_DIR}/Image" "${DIST_DIR}/vmlinux" "${DIST_DIR}/boot.img" || true

# 8. 生成 BUILD_INFO 并打包。
OUTPUT_ARCH="$(file -b "${DIST_DIR}/Image" 2>/dev/null || true)"
sha256_of() {
    if [ -f "$1" ]; then
        sha256sum "$1" | awk '{print $1}'
    else
        echo "missing"
    fi
}

{
    echo "project=Android Common Kernel (ACK)"
    echo "manifest_url=${ACK_MANIFEST_URL}"
    echo "manifest_branch=${ACK_BRANCH}"
    echo "manifest_revision=${MANIFEST_REV}"
    echo "build_target=${ACK_BUILD_TARGET}"
    echo "build_config=--config=fast"
    echo "sync_depth=${SYNC_DEPTH}"
    echo "sync_mode=$([ "${ACK_SYNC_ALL:-0}" = "1" ] && echo all || echo selective)"
    echo "build_host=$(uname -srm)"
    echo "build_started_utc=${BUILD_START}"
    echo "build_finished_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "jobs=${JOBS}"
    echo "build_kernel_revision=${BUILD_KERNEL_REV}"
    echo "common_revision=${COMMON_REV}"
    echo "clang_revision=${CLANG_REV}"
    echo "image_file=${OUTPUT_ARCH}"
    echo "sha256_Image=$(sha256_of "${DIST_DIR}/Image")"
    echo "sha256_Image.gz=$(sha256_of "${DIST_DIR}/Image.gz")"
    echo "sha256_Image.lz4=$(sha256_of "${DIST_DIR}/Image.lz4")"
    echo "sha256_vmlinux=$(sha256_of "${DIST_DIR}/vmlinux")"
    echo "sha256_System.map=$(sha256_of "${DIST_DIR}/System.map")"
    echo "sha256_boot.img=$(sha256_of "${DIST_DIR}/boot.img")"
    echo "dist_file_count=$(find "${DIST_DIR}" -type f ! -name BUILD_INFO.txt | wc -l | tr -d ' ')"
    echo "dist_size=$(du -sh "${DIST_DIR}" | awk '{print $1}')"
    echo "dist_files:"
    find "${DIST_DIR}" -maxdepth 4 -type f ! -name BUILD_INFO.txt -printf '  %12s  %P\n' | sort -k2
} > "${DIST_DIR}/BUILD_INFO.txt"

cp "${DIST_DIR}/BUILD_INFO.txt" "${ARTIFACT_DIR}/BUILD_INFO.txt"
BRANCH_SAFE="${ACK_BRANCH//\//_}"
ARTIFACT_BASE="android-ack-${BRANCH_SAFE}-linux-aarch64"
TARBALL="${ARTIFACT_DIR}/${ARTIFACT_BASE}.tar.gz"
echo "==== 打包 ${TARBALL} ===="
tar -C "${DIST_DIR}" -czf "${TARBALL}" .
(
    cd "${ARTIFACT_DIR}"
    sha256sum "${ARTIFACT_BASE}.tar.gz" > "${ARTIFACT_BASE}.tar.gz.sha256"
)

echo "==== 最终产物 ===="
ls -lh "${ARTIFACT_DIR}"
cat "${ARTIFACT_DIR}/${ARTIFACT_BASE}.tar.gz.sha256"
echo "完成：ACK ${ACK_BRANCH} / ${ACK_BUILD_TARGET} GKI arm64 构建成功"
