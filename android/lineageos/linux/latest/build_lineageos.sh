#!/usr/bin/env bash
# LineageOS 完整 ROM 构建（repo init + repo sync + breakfast/brunch）
#
# 与 AOSP 工作流相同：完整 LineageOS 源码 + out/ 需要 450 GB 以上空闲磁盘，
# 标准 GitHub 托管 runner 只有约 84 GB 根盘且单 job 上限 6 小时，无法完成。
# 因此 build job 只跑在带 lineageos 标签的 self-hosted runner 上；
# 没有在线 runner 时 preflight 会让 build job 跳过。
set -euo pipefail

LINEAGE_BRANCH="${LINEAGE_BRANCH:-}"
LINEAGE_DEVICE="${LINEAGE_DEVICE:-}"
MANIFEST_URL="${MANIFEST_URL:-https://github.com/LineageOS/android.git}"
REPO_URL="${REPO_URL:-https://storage.googleapis.com/git-repo-downloads/repo}"
SYNC_DEPTH="${SYNC_DEPTH:-1}"
JOBS="${JOBS:-}"
LINEAGE_WORK_DIR="${LINEAGE_WORK_DIR:-${RUNNER_WORKSPACE:-${HOME:-/tmp}}/lineageos-build}"

[ "$(uname -s)" = "Linux" ] || { echo "FATAL: LineageOS 构建只能跑在 Linux 上" >&2; exit 1; }
[ "$(uname -m)" = "x86_64" ] || { echo "FATAL: 需要 x86_64 宿主，当前 $(uname -m)" >&2; exit 1; }

if [ -z "$LINEAGE_BRANCH" ]; then
  LINEAGE_BRANCH="$(git ls-remote --heads https://github.com/LineageOS/android.git \
    | sed 's#.*refs/heads/##' \
    | grep -E '^lineage-[0-9]+\.[0-9]+$' \
    | sort -V | tail -1)"
fi
if [ -z "$LINEAGE_BRANCH" ]; then
  echo "FATAL: 无法解析 LineageOS 分支" >&2
  exit 1
fi
if [ -z "$LINEAGE_DEVICE" ]; then
  echo "FATAL: 缺少 LINEAGE_DEVICE（设备代号，例如 beryllium）" >&2
  exit 1
fi

echo "==== 构建参数 ===="
echo "LINEAGE_BRANCH = ${LINEAGE_BRANCH}"
echo "LINEAGE_DEVICE = ${LINEAGE_DEVICE}"
echo "MANIFEST_URL   = ${MANIFEST_URL}"
echo "WORK_DIR       = ${LINEAGE_WORK_DIR}"

mkdir -p "$LINEAGE_WORK_DIR"
WORK_REAL="$(cd "$LINEAGE_WORK_DIR" && pwd)"
FREE_GB="$(df -BG --output=avail "$WORK_REAL" | tail -1 | tr -dc '0-9')"
TOTAL_CPU="$(nproc)"
MEM_GB="$(awk '/MemTotal/ {printf "%d", $2/1024/1024}' /proc/meminfo)"
echo "CPU = ${TOTAL_CPU}, MEM = ${MEM_GB} GB, FREE = ${FREE_GB} GB"
REQUIRED_GB=450
if [ "$FREE_GB" -lt "$REQUIRED_GB" ]; then
  echo "FATAL: 磁盘只剩 ${FREE_GB} GB，LineageOS 完整构建至少需要 ${REQUIRED_GB} GB 空闲" >&2
  exit 1
fi
if [ "$MEM_GB" -lt 16 ]; then
  echo "WARN: 内存只有 ${MEM_GB} GB，soong 链接阶段可能 OOM" >&2
fi

echo "==== 安装构建依赖 ===="
if command -v apt-get >/dev/null 2>&1; then
  SUDO=""; [ "$(id -u)" != "0" ] && SUDO="sudo"
  $SUDO apt-get update -y
  $SUDO apt-get install -y --no-install-recommends \
    git git-lfs curl python3 unzip zip cpio rsync bc bison flex \
    build-essential gcc-multilib g++-multilib libssl-dev libxml2-utils \
    lz4 zlib1g-dev schedtool imagemagick ca-certificates
fi

mkdir -p "${HOME}/.bin"
if ! command -v repo >/dev/null 2>&1; then
  curl -fsSL "${REPO_URL%/}/bin/repo" -o "${HOME}/.bin/repo"
  chmod +x "${HOME}/.bin/repo"
fi
export PATH="${HOME}/.bin:${PATH}"
repo --version | head -3 || true

if [ -z "$JOBS" ]; then
  by_mem=$(( MEM_GB / 4 ))
  [ "$by_mem" -lt 1 ] && by_mem=1
  JOBS="$TOTAL_CPU"
  [ "$by_mem" -lt "$JOBS" ] && JOBS="$by_mem"
  [ "$JOBS" -gt 32 ] && JOBS=32
fi
echo "JOBS = ${JOBS}"

cd "$WORK_REAL"
if [ ! -d .repo ]; then
  echo "==== repo init ===="
  repo init -u "$MANIFEST_URL" -b "$LINEAGE_BRANCH" --git-lfs \
    --repo-url="$REPO_URL" --depth="$SYNC_DEPTH" --no-tags
else
  echo "==== 复用已有 .repo ===="
  repo init -b "$LINEAGE_BRANCH" --depth="$SYNC_DEPTH" --no-tags || true
fi

echo "==== repo sync ===="
repo sync -c -j"$JOBS" --no-tags --fail-fast --force-sync

if ! ls -d vendor/*/"$LINEAGE_DEVICE" >/dev/null 2>&1; then
  echo "FATAL: 缺少 vendor blobs：未找到 vendor/*/${LINEAGE_DEVICE}" >&2
  echo "请先按设备准备 proprietary vendor blobs（例如 extract-files.sh 或对应 vendor 仓库）后重试" >&2
  exit 1
fi

echo "==== brunch ${LINEAGE_DEVICE} ===="
set +u
source build/envsetup.sh
breakfast "$LINEAGE_DEVICE"
if ! brunch "$LINEAGE_DEVICE" -j"$JOBS" > build.log 2>&1; then
  echo "BUILD FAILED, last 200 lines:"
  tail -n 200 build.log
  exit 1
fi
set -e
tail -n 30 build.log || true

OUT_DIR="out/target/product/${LINEAGE_DEVICE}"
if ! ls "$OUT_DIR"/*.zip >/dev/null 2>&1; then
  echo "FATAL: 未找到产物 $OUT_DIR/*.zip"
  ls -lh "$OUT_DIR" || true
  exit 1
fi
echo "==== 产物 ===="
ls -lh "$OUT_DIR"/*.zip "$OUT_DIR"/*.img 2>/dev/null || true
echo "== done =="