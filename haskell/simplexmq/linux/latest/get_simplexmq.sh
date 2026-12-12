#!/bin/bash
# SimpleXMQ（simplex-chat/simplexmq）Linux x86_64 构建：smp-server / ntf-server / xftp / xftp-server 四个可执行 + simplexmq 库。
#
# 说明：
#   - 上游用 GHC 9.6.3 + cabal 3.10.2.0（见其 Dockerfile.build），simplexmq.cabal 要求 base >=4.14
#     且针对 GHC >= 9.6.2 有单独分支编译选项，这里固定同一套工具链，用 ghcup 非交互安装。
#   - cabal.project 里大量 source-repository-package（aeson / hs-socks / warp / direct-sqlcipher 等
#     都是 simplex 自己的 fork），必须走 cabal build 而不是 stack，首次全量编译较久。
#   - direct-sqlcipher 需要 +openssl 标志（上游 CI 也是往 cabal.project.local 里写这几行）。
#   - 只编 exe，不跑 test-suite（simplexmq-test 体量大且需要网络服务端夹具）。
set -euo pipefail

SIMPLEX_REF="${SIMPLEX_REF:-master}"
REPO_URL="${REPO_URL:-https://github.com/simplex-chat/simplexmq.git}"
GHC_VER="${GHC_VER:-9.6.3}"
CABAL_VER="${CABAL_VER:-3.10.2.0}"
WORK="${WORK:-${HOME}/simplexmq-build}"
REPOSITORY_ROOT="${REPOSITORY_ROOT:-$PWD}"
BUILD_DIR="${REPOSITORY_ROOT}/_simplexmq_build"
ARTIFACT_DIR="${BUILD_DIR}/artifacts"
SRC_DIR="${WORK}/simplexmq"
BINS="smp-server ntf-server xftp xftp-server"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

echo "==== 构建参数 ===="
echo "SIMPLEX_REF = ${SIMPLEX_REF}"
echo "GHC         = ${GHC_VER}"
echo "CABAL       = ${CABAL_VER}"
echo "BINS        = ${BINS}"
echo "================"

# ---------------------------------------------------------------- 1. 依赖
log "安装系统依赖（对齐上游 Dockerfile.build 的 Haskell CLI 子集）"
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
SIMPLEX_VERSION="$(sed -n 's/^version:[[:space:]]*//p' simplexmq.cabal | head -1 | tr -d ' ')"
SIMPLEX_COMMIT="$(git rev-parse HEAD)"
log "simplexmq version=${SIMPLEX_VERSION} commit=${SIMPLEX_COMMIT}"

cat >> cabal.project.local <<'EOF'
ignore-project: False
package direct-sqlcipher
    flags: +openssl
EOF

# ---------------------------------------------------------------- 3. 构建
log "cabal update"
cabal update

log "cabal build（四个可执行）"
cabal build -j --disable-tests --disable-benchmarks \
  exe:smp-server exe:ntf-server exe:xftp exe:xftp-server 2>&1 | tail -60

# ---------------------------------------------------------------- 4. 收产物
log "收集产物"
rm -rf "${ARTIFACT_DIR}"
mkdir -p "${ARTIFACT_DIR}/bin" "${ARTIFACT_DIR}/config"
for b in ${BINS}; do
  src="$(cabal list-bin "exe:${b}")"
  cp "${src}" "${ARTIFACT_DIR}/bin/${b}"
  chmod +x "${ARTIFACT_DIR}/bin/${b}"
  strip --strip-debug "${ARTIFACT_DIR}/bin/${b}" 2>/dev/null || strip-nondeterminism "${ARTIFACT_DIR}/bin/${b}" || true
done
if [ -d apps ]; then
  find apps -maxdepth 2 -name '*.ini' -o -maxdepth 2 -name '*.conf' 2>/dev/null | while read -r f; do
    cp "${f}" "${ARTIFACT_DIR}/config/" 2>/dev/null || true
  done
fi
cp LICENSE "${ARTIFACT_DIR}/LICENSE" 2>/dev/null || true
cp README.md "${ARTIFACT_DIR}/README.md" 2>/dev/null || true

cat > "${ARTIFACT_DIR}/VERSION.txt" <<EOF
project=simplex-chat/simplexmq
ref=${SIMPLEX_REF}
version=${SIMPLEX_VERSION}
commit=${SIMPLEX_COMMIT}
ghc=$(ghc --version)
cabal=$(cabal --version | head -1)
bins=${BINS}
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

# ---------------------------------------------------------------- 5. 冒烟
log "冒烟测试"
for b in ${BINS}; do
  bin="${ARTIFACT_DIR}/bin/${b}"
  size=$(stat -c%s "${bin}")
  log "${b}: ${size} bytes"
  if [ "${size}" -lt 100000 ]; then
    echo "FATAL: ${b} 体积异常（${size} 字节）" >&2
    exit 1
  fi
done
"${ARTIFACT_DIR}/bin/smp-server" --help >/dev/null 2>&1 && log "smp-server --help OK" || log "WARN: smp-server --help 非零退出（不致命）"

# ---------------------------------------------------------------- 6. 打包
log "打包"
cd "${BUILD_DIR}"
pkg="simplexmq-${SIMPLEX_VERSION}-linux-x64"
tar -czf "${pkg}.tar.gz" -C "${ARTIFACT_DIR}" .
tar -cJf "${pkg}.tar.xz" -C "${ARTIFACT_DIR}" .

log "产物清单："
find "${BUILD_DIR}" -maxdepth 1 -type f \( -name '*.tar.gz' -o -name '*.tar.xz' \) -printf '%12s  %p\n'
find "${ARTIFACT_DIR}" -maxdepth 2 -type f -printf '%12s  %p\n' | sort -k2 | head -30
