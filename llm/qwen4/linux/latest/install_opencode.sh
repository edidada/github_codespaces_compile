#!/usr/bin/env bash
# Install Node.js v22.23.5 and OpenCode v2.6.4 (Linux x64) with SHA-256 verification.
set -euo pipefail

NODE_VERSION="22.23.5"
NODE_SHA256="cdeb8670a0c81f51b4dc4ac61919f9b1ad917b304bf8221eb939570663d240f8"
NODE_DIR="${NODE_DIR:-/root/node}"
NODE_TAR="/tmp/node-v${NODE_VERSION}-linux-x64.tar.xz"
NODE_URL="${NODE_URL:-https://npmmirror.com/mirrors/node/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz}"

OC_VERSION="2.6.4"
OC_SHA256="df2551f1e95cb7f2a2582643303693faf09d0cda16689d5f9f7b1ff380bdd170"
OC_BIN_DIR="${OC_BIN_DIR:-/root/.opencode/bin}"
OC_TAR="/tmp/opencode-linux-x64-v${OC_VERSION}.tar.gz"
OC_URL="${OC_URL:-https://gh-proxy.com/https://github.com/anomalyco/opencode/releases/download/v${OC_VERSION}/opencode-linux-x64.tar.gz}"
OC_SUMS_URL="${OC_SUMS_URL:-https://gh-proxy.com/https://github.com/anomalyco/opencode/releases/download/v${OC_VERSION}/SHA256SUMS}"

if [[ -x "$NODE_DIR/bin/node" && "$("$NODE_DIR/bin/node" -v 2>/dev/null || true)" == "v${NODE_VERSION}" ]]; then
  echo "Node.js already installed: $("$NODE_DIR/bin/node" -v)"
else
  echo "[$(date +%T)] download Node.js v${NODE_VERSION}"
  curl -fL --retry 5 --retry-delay 3 --connect-timeout 20 -o "$NODE_TAR" "$NODE_URL"
  echo "${NODE_SHA256}  ${NODE_TAR}" | sha256sum -c -
  rm -rf "$NODE_DIR"
  mkdir -p "$NODE_DIR"
  tar -xJf "$NODE_TAR" --strip-components=1 -C "$NODE_DIR"
  rm -f "$NODE_TAR"
fi
"$NODE_DIR/bin/node" -v

if [[ -x "$OC_BIN_DIR/opencode" ]] && "$OC_BIN_DIR/opencode" --version 2>/dev/null | grep -q "$OC_VERSION"; then
  echo "OpenCode already installed: $("$OC_BIN_DIR/opencode" --version 2>&1 | head -1)"
else
  echo "[$(date +%T)] download OpenCode v${OC_VERSION}"
  curl -fL --retry 5 --retry-delay 3 --connect-timeout 20 -o /tmp/opencode_SHA256SUMS.txt "$OC_SUMS_URL" || true
  curl -fL --retry 5 --retry-delay 3 --connect-timeout 20 -o "$OC_TAR" "$OC_URL"
  echo "${OC_SHA256}  ${OC_TAR}" | sha256sum -c -
  mkdir -p "$OC_BIN_DIR"
  tar -xzf "$OC_TAR" -C "$OC_BIN_DIR"
  rm -f "$OC_TAR"
  chmod +x "$OC_BIN_DIR/opencode"
fi
"$OC_BIN_DIR/opencode" --version

export PATH="$OC_BIN_DIR:$NODE_DIR/bin:$PATH"
echo "INSTALL_OPENCODE_FINISHED node=$(node -v) opencode=$(opencode --version 2>&1 | head -1)"