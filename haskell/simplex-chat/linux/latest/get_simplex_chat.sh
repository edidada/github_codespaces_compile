#!/bin/bash
# SimpleX Chat（simplex-chat/simplex-chat）Linux x86_64 构建：simplex-chat CLI。
#
# 说明：
#   - 工具链固定 GHC 9.6.3 + cabal 3.10.2.0（上游 Dockerfile.build / build.yml 的 variables 一致）。
#   - 上游 cabal.project 把 simplexmq、hs-socks、direct-sqlcipher、sqlcipher-simple、aeson 的 fork、
#     warp、haskell-terminal、JuicyPixels、wide-word 全部按 git tag 拉取，首次编译量很大（含 sqlcipher
#     的 C 代码和 libjpeg-turbo），单核 runner 上要预留一两个小时。
#   - 与上游 CI 一致：cabal.project.local 里打开 direct-sqlcipher 的 +openssl 标志。
#   - 只编 exe:simplex-chat；测试二进制 simplex-chat-test 不编，省时间也省磁盘。
set -euo pipefail

SIMPLEX_REF="${SIMPLEX_REF:-master}"
REPO_URL="${REPO_URL:-https://github.com/simplex-chat/simplex-chat.git}"
GHC_VER="${GHC_VER:-9.6.3}"
CABAL_VER="${CABAL_VER:-3.10.2.0}"
WORK="${WORK:-${HOME}/simplex-chat-build}"
REPOSITORY_ROOT="${REPOSITORY_ROOT:-$PWD}"
BUILD_DIR="${REPOSITORY_ROOT}/_simplex_chat_build"
ARTIFACT_DIR="${BUILD_DIR}/artifacts"
SRC_DIR="${WORK}/simplex-chat"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

echo "==== 构建参数 ===="
echo "SIMPLEX_REF = ${SIMPLEX_REF}"
echo "GHC         = ${GHC_VER}"
echo "CABAL       = ${CABAL_VER}"
echo "================"

# ---------------------------------------------------------------- 1. 依赖
log "安装系统依赖（对齐上游 Dockerfile.build）"
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  curl git ca-certificates build-essential pkg-config \
  libgmp3-dev zlib1g-dev libnuma-dev libssl-dev \
  llvm llvm-dev cmake sqlite3 libsqlite3-dev libpq-dev \
  strip-nondeterminism patchelf zip unzip xz-utils file >/dev/null

log "安装 GHC ${GHC_VER} + cabal ${CABAL_VER}（ghcup 二进制直装，不用带交互的 bootstrap 脚本）"
mkdir -p "${HOME}/.ghcup/bin"
export PATH="${HOME}/.ghcup/bin:${HOME}/.cabal/bin:${PATH}"
if ! command -v ghc >/dev/null 2>&1 || ! ghc --version 2>/dev/null | grep -q "${GHC_VER}"; then
  curl -sSfL "https://downloads.haskell.org/~ghcup/0.2.6.2/x86_64-linux-ghcup-0.2.6.2" \
    -o "${HOME}/.ghcup/bin/ghcup" \
    || curl -sSfL "https://downloads.haskell.org/~ghcup/x86_64-linux-ghcup" -o "${HOME}/.ghcup/bin/ghcup"
  chmod +x "${HOME}/.ghcup/bin/ghcup"
  ghcup install ghc "${GHC_VER}" --set
  ghcup install cabal "${CABAL_VER}" --set
fi
hash -r
ghc --version
cabal --version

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

cat >> cabal.project.local <<'EOF'
ignore-project: False
package direct-sqlcipher
    flags: +openssl
EOF

# ---------------------------------------------------------------- 3. 构建
log "cabal update"
cabal update

log "cabal build exe:simplex-chat（首次全量，耗时长）"
cabal build -j --disable-tests --disable-benchmarks exe:simplex-chat 2>&1 | tail -80

# ---------------------------------------------------------------- 4. 收产物
log "收集产物"
rm -rf "${ARTIFACT_DIR}"
mkdir -p "${ARTIFACT_DIR}/bin"
bin_src="$(cabal list-bin exe:simplex-chat)"
cp "${bin_src}" "${ARTIFACT_DIR}/bin/simplex-chat"
chmod +x "${ARTIFACT_DIR}/bin/simplex-chat"
strip --strip-debug "${ARTIFACT_DIR}/bin/simplex-chat" 2>/dev/null || strip-nondeterminism "${ARTIFACT_DIR}/bin/simplex-chat" || true
cp LICENSE "${ARTIFACT_DIR}/LICENSE" 2>/dev/null || true
cp README.md "${ARTIFACT_DIR}/README.md" 2>/dev/null || true

cat > "${ARTIFACT_DIR}/VERSION.txt" <<EOF
project=simplex-chat/simplex-chat
ref=${SIMPLEX_REF}
version=${SIMPLEX_VERSION}
commit=${SIMPLEX_COMMIT}
ghc=$(ghc --version)
cabal=$(cabal --version | head -1)
bins=simplex-chat
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

# ---------------------------------------------------------------- 5. 冒烟
log "冒烟测试"
size=$(stat -c%s "${ARTIFACT_DIR}/bin/simplex-chat")
log "simplex-chat: ${size} bytes"
if [ "${size}" -lt 1000000 ]; then
  echo "FATAL: simplex-chat 体积异常（${size} 字节）" >&2
  exit 1
fi
"${ARTIFACT_DIR}/bin/simplex-chat" --version 2>&1 | head -5 || true
"${ARTIFACT_DIR}/bin/simplex-chat" -h >/dev/null 2>&1 && log "simplex-chat -h OK" || log "WARN: simplex-chat -h 非零退出（不致命）"

# ---------------------------------------------------------------- 6. 打包
log "打包"
cd "${BUILD_DIR}"
pkg="simplex-chat-${SIMPLEX_VERSION}-linux-x64"
tar -czf "${pkg}.tar.gz" -C "${ARTIFACT_DIR}" .
tar -cJf "${pkg}.tar.xz" -C "${ARTIFACT_DIR}" .

log "产物清单："
find "${BUILD_DIR}" -maxdepth 1 -type f \( -name '*.tar.gz' -o -name '*.tar.xz' \) -printf '%12s  %p\n'
find "${ARTIFACT_DIR}" -maxdepth 2 -type f -printf '%12s  %p\n'
