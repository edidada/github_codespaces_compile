#!/bin/bash
# Zed（zed-industries/zed）macOS arm64 源码构建：走上游 script/bundle-mac 出 .app 与 .dmg。
#
# 说明：
#   - 上游 bundle-mac 强制要求 macOS SDK >= 26，所以 runner 必须是 macos-26（Xcode 26），
#     macos-14/15 的 SDK 只有 15.x，脚本会直接 exit 1。
#   - 不注入 MACOS_CERTIFICATE 等密钥，脚本走 can_code_sign=false 分支：用 ad-hoc 签名
#     （codesign --sign -），产物能本机运行，但不能公证、universal links 不可用。
#   - bundle-mac 依赖 cargo-bundle（zed 的 zed-deploy 分支）、cargo-about 生成三方 licenses、
#     dmg-license 打 DMG，这几步都可能因网络/证书环节失败，所以失败不判死：
#     只要最终拿到 .app 或 DMG 就打包，两者都没有才 FATAL。
#   - 版本默认解析上游最新稳定 tag（vX.Y.Z，排除 -pre），可用 ZED_REF 覆盖。
set -euo pipefail

ZED_REF="${ZED_REF:-}"
REPO_URL="${REPO_URL:-https://github.com/zed-industries/zed.git}"
WORK="${WORK:-${HOME}/zed-build-macos}"
REPOSITORY_ROOT="${REPOSITORY_ROOT:-$PWD}"
BUILD_DIR="${REPOSITORY_ROOT}/_zed_build_macos"
ARTIFACT_DIR="${BUILD_DIR}/artifacts"
SRC_DIR="${WORK}/zed"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

# ---------------------------------------------------------------- 0. 解析版本
if [ -z "${ZED_REF}" ]; then
  ZED_REF="$(git ls-remote --tags --refs "${REPO_URL}" \
    | sed 's#.*refs/tags/##' \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
    | sort -V | tail -1)"
  [ -n "${ZED_REF}" ] || { echo "FATAL: 解析不到 Zed 稳定 tag" >&2; exit 1; }
fi
ZED_VERSION="${ZED_REF#v}"

echo "==== 构建参数 ===="
echo "ZED_REF     = ${ZED_REF}"
echo "ZED_VERSION = ${ZED_VERSION}"
echo "SRC_DIR     = ${SRC_DIR}"
echo "================"

# ---------------------------------------------------------------- 1. 环境
log "检查 Xcode / SDK"
xcode-select -p
xcodebuild -version
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
SDK_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :Version' "${SDKROOT}/SDKSettings.plist")"
echo "SDKROOT=${SDKROOT} SDK=${SDK_VERSION}"
export SDKROOT
export MACOSX_DEPLOYMENT_TARGET=12.0

mkdir -p "${WORK}"
if [ ! -d "${SRC_DIR}/.git" ]; then
  rm -rf "${SRC_DIR}"
  git clone --depth 1 --branch "${ZED_REF}" "${REPO_URL}" "${SRC_DIR}"
fi
cd "${SRC_DIR}"

export PATH="${HOME}/.cargo/bin:/opt/homebrew/bin:${PATH}"
log "工具链"
rustup show active-toolchain || rustup show
cargo --version
rustc --version
node --version || log "WARN: 无 node（dmg-license 步骤会失败）"

# ---------------------------------------------------------------- 2. 打包
log "执行上游 script/bundle-mac（ad-hoc 签名）"
set +e
./script/bundle-mac 2>&1 | tee "${BUILD_DIR}.log"
bundle_rc="${PIPESTATUS[0]}"
set -e
log "bundle-mac 退出码 = ${bundle_rc}"

# ---------------------------------------------------------------- 3. 收产物
log "收集产物"
rm -rf "${ARTIFACT_DIR}"
mkdir -p "${ARTIFACT_DIR}"

dmg_path="$(ls -1 target/*/release/*.dmg 2>/dev/null | head -1 || true)"
app_path="$(ls -d target/*/release/dmg/*.app 2>/dev/null | head -1 || true)"
[ -n "${app_path}" ] || app_path="$(ls -d target/*/release/*.app 2>/dev/null | head -1 || true)"

if [ -n "${dmg_path}" ]; then
  cp "${dmg_path}" "${ARTIFACT_DIR}/"
  log "DMG: ${dmg_path}"
fi
if [ -n "${app_path}" ]; then
  cp -R "${app_path}" "${ARTIFACT_DIR}/"
  log "APP: ${app_path}"
fi

if [ -z "${dmg_path}" ] && [ -z "${app_path}" ]; then
  echo "FATAL: bundle-mac 未产出 .app 或 .dmg（退出码 ${bundle_rc}）" >&2
  tail -80 "${BUILD_DIR}.log" >&2 || true
  exit 1
fi

cat > "${ARTIFACT_DIR}/VERSION.txt" <<EOF
project=zed-industries/zed
tag=${ZED_REF}
version=${ZED_VERSION}
commit=$(git rev-parse HEAD)
rustc=$(rustc --version)
xcode=$(xcodebuild -version | tr '\n' ' ')
macos_sdk=${SDK_VERSION}
bundle_script_exit=${bundle_rc}
signing=ad-hoc
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

# ---------------------------------------------------------------- 4. 冒烟
log "冒烟测试"
if [ -n "${app_path}" ]; then
  "${app_path}/Contents/MacOS/cli" --version || log "WARN: cli --version 非零退出"
  codesign -dv "${app_path}" 2>&1 | head -5 || true
  plutil -p "${app_path}/Contents/Info.plist" | grep -E 'CFBundleShortVersionString|CFBundleIdentifier' || true
fi

# ---------------------------------------------------------------- 5. 打包
log "打包"
cd "${BUILD_DIR}"
pkg="zed-${ZED_VERSION}-macos-arm64"
if [ -n "${app_path}" ]; then
  tar -czf "${pkg}.app.tar.gz" -C "${ARTIFACT_DIR}" "$(basename "${app_path}")" VERSION.txt
fi
log "产物清单："
find "${BUILD_DIR}" -maxdepth 1 -type f \( -name '*.dmg' -o -name '*.tar.gz' \) -printf '%12s  %p\n' 2>/dev/null \
  || ls -lh "${BUILD_DIR}"/*.dmg "${BUILD_DIR}"/*.tar.gz 2>/dev/null || true
