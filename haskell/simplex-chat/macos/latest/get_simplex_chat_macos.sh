#!/bin/bash
# SimpleX Chat（simplex-chat/simplex-chat）macOS arm64 构建：simplex-chat CLI。
#
# 与 Linux 版的差异（照上游 build.yml 的 build-macos 作业）：
#   1. macOS 上不走系统 OpenSSL，brew 装 openssl@3，并在 cabal.project.local 里给
#      simplexmq 和 direct-sqlcipher 同时注入 extra-include-dirs / extra-lib-dirs；
#   2. GHC 的 bindist 会去 /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk 找 SDK，
#      Xcode 26 的 SDK 不在那，需要把该路径软链到 xcrun 报的 SDK；
#   3. 产物做 ad-hoc 签名（codesign -s -），否则从网上下来的 tar 包解出来会被 Gatekeeper
#      直接拦住，用户还得自己 xattr -d com.apple.quarantine。
#
# 工具链（GHC 9.6.3 + cabal 3.10.2.0）由 workflow 的 haskell-actions/setup 提供。
set -euo pipefail

SIMPLEX_REF="${SIMPLEX_REF:-master}"
REPO_URL="${REPO_URL:-https://github.com/simplex-chat/simplex-chat.git}"
WORK="${WORK:-${HOME}/simplex-chat-macos-build}"
REPOSITORY_ROOT="${REPOSITORY_ROOT:-$PWD}"
BUILD_DIR="${REPOSITORY_ROOT}/_simplex_chat_macos_build"
ARTIFACT_DIR="${BUILD_DIR}/artifacts"
SRC_DIR="${WORK}/simplex-chat"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

echo "==== 构建参数 ===="
echo "SIMPLEX_REF = ${SIMPLEX_REF}"
echo "SRC_DIR     = ${SRC_DIR}"
echo "================"

# ---------------------------------------------------------------- 1. 环境
log "Xcode / SDK"
xcode-select -p
xcodebuild -version
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
echo "SDK=${SDK_PATH}"
sudo mkdir -p /Library/Developer/CommandLineTools/SDKs
sudo ln -sfn "${SDK_PATH}" /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk || true

export PATH="${HOME}/.ghcup/bin:${HOME}/.cabal/bin:/opt/homebrew/bin:/usr/local/bin:${PATH}"
if ! command -v ghc >/dev/null 2>&1; then
  echo "FATAL: 未找到 ghc。workflow 里需先用 haskell-actions/setup 提供 GHC 9.6.3 + cabal 3.10.2.0" >&2
  exit 1
fi
hash -r
ghc --version
cabal --version

log "安装 openssl@3（brew）"
brew list openssl@3 >/dev/null 2>&1 || brew install openssl@3
OPENSSL_PREFIX="$(brew --prefix openssl@3)"
echo "OPENSSL_PREFIX=${OPENSSL_PREFIX}"
ls "${OPENSSL_PREFIX}/include/openssl/ssl.h" >/dev/null

# ---------------------------------------------------------------- 2. 源码
mkdir -p "${WORK}"
if [ ! -d "${SRC_DIR}/.git" ]; then
  rm -rf "${SRC_DIR}"
  git -c core.autocrlf=false clone --depth 1 --branch "${SIMPLEX_REF}" "${REPO_URL}" "${SRC_DIR}"
fi
cd "${SRC_DIR}"
SIMPLEX_VERSION="$(sed -n 's/^version:[[:space:]]*//p' simplex-chat.cabal | head -1 | tr -d ' ')"
SIMPLEX_COMMIT="$(git rev-parse HEAD)"
log "simplex-chat version=${SIMPLEX_VERSION} commit=${SIMPLEX_COMMIT}"

cat >> cabal.project.local <<EOF
ignore-project: False
package simplexmq
    extra-include-dirs: ${OPENSSL_PREFIX}/include
    extra-lib-dirs: ${OPENSSL_PREFIX}/lib

package direct-sqlcipher
    extra-include-dirs: ${OPENSSL_PREFIX}/include
    extra-lib-dirs: ${OPENSSL_PREFIX}/lib
    flags: +openssl
EOF

# ---------------------------------------------------------------- 3. 构建
log "cabal update"
cabal update

log "cabal build exe:simplex-chat（macOS 首次全量）"
cabal build -j --disable-tests --disable-benchmarks exe:simplex-chat 2>&1 | tail -80

# ---------------------------------------------------------------- 4. 收产物
log "收集产物"
rm -rf "${ARTIFACT_DIR}"
mkdir -p "${ARTIFACT_DIR}/bin"
bin_src="$(cabal list-bin exe:simplex-chat)"
cp "${bin_src}" "${ARTIFACT_DIR}/bin/simplex-chat"
chmod +x "${ARTIFACT_DIR}/bin/simplex-chat"
strip -x "${ARTIFACT_DIR}/bin/simplex-chat" 2>/dev/null || true
codesign --force --sign - "${ARTIFACT_DIR}/bin/simplex-chat"
codesign -dv "${ARTIFACT_DIR}/bin/simplex-chat" 2>&1 | head -3 || true
cp LICENSE "${ARTIFACT_DIR}/LICENSE" 2>/dev/null || true
cp README.md "${ARTIFACT_DIR}/README.md" 2>/dev/null || true

cat > "${ARTIFACT_DIR}/VERSION.txt" <<EOF
project=simplex-chat/simplex-chat
ref=${SIMPLEX_REF}
version=${SIMPLEX_VERSION}
commit=${SIMPLEX_COMMIT}
ghc=$(ghc --version)
cabal=$(cabal --version | head -1)
xcode=$(xcodebuild -version | tr '\n' ' ')
openssl=$(brew --prefix openssl@3)
signing=ad-hoc
bins=simplex-chat
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

# ---------------------------------------------------------------- 5. 冒烟
log "冒烟测试"
size=$(stat -f%z "${ARTIFACT_DIR}/bin/simplex-chat")
log "simplex-chat: ${size} bytes"
if [ "${size}" -lt 1000000 ]; then
  echo "FATAL: simplex-chat 体积异常（${size} 字节）" >&2
  exit 1
fi
"${ARTIFACT_DIR}/bin/simplex-chat" --version 2>&1 | head -3 || true
file "${ARTIFACT_DIR}/bin/simplex-chat"

# ---------------------------------------------------------------- 6. 打包
log "打包"
cd "${BUILD_DIR}"
pkg="simplex-chat-${SIMPLEX_VERSION}-macos-arm64"
tar -czf "${pkg}.tar.gz" -C "${ARTIFACT_DIR}" .

log "产物清单："
find "${BUILD_DIR}" -maxdepth 1 -type f -name '*.tar.gz' -exec ls -l {} \; | awk '{print $5, $9}'
find "${ARTIFACT_DIR}" -maxdepth 2 -type f -exec ls -l {} \; | awk '{print $5, $9}'
