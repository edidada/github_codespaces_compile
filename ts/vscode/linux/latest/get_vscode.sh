#!/usr/bin/env bash
set -euo pipefail

export PROJECT_NAME='VSCode'
export PROJECT_REPOSITORY='https://github.com/microsoft/vscode.git'
export PROJECT_VERSION='latest'
export PROJECT_REF=''

# VS Code 开源版（Code - OSS）没有官方预编译 Linux 包，只能从源码构建 Electron 桌面版。
# 1) Node 版本必须严格匹配仓库 .nvmrc：build/npm/preinstall.js 会做版本校验，不匹配直接 fail；
# 2) 原生模块（native-keymap / node-pty / keytar 等）需要 X11、secret、krb5 的开发头文件；
# 3) yarn 装依赖 -> gulp vscode-linux-x64 产出可解压即用的 VSCode-linux-x64 目录，再打成 tar.gz 作为 artifact。
export PROJECT_BUILD_COMMAND='
set -euo pipefail

sudo apt-get update
sudo apt-get install -y \
  build-essential pkg-config python3 xz-utils \
  libx11-dev libxkbfile-dev libsecret-1-dev libkrb5-dev \
  libnss3 libgbm1 libasound2 libgtk-3-0

NODE_VERSION="$(tr -d "v \r\n" < .nvmrc)"
echo "Node required by .nvmrc: ${NODE_VERSION}"
curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-linux-x64.tar.xz" -o /tmp/node.tar.xz
mkdir -p "$HOME/.local/node"
tar -xJf /tmp/node.tar.xz -C "$HOME/.local/node" --strip-components=1
export PATH="$HOME/.local/node/bin:$PATH"
node -v
npm -v

npm install -g yarn@1.22.22
export NODE_OPTIONS="--max-old-space-size=6144"

yarn --network-timeout 600000
yarn gulp vscode-linux-x64

out_dir="$(cd .. && pwd)/VSCode-linux-x64"
if [[ ! -x "${out_dir}/bin/code" ]]; then
  echo "expected ${out_dir}/bin/code not found" >&2
  ls -la "$out_dir" >&2 || true
  exit 1
fi

mkdir -p "$PWD/_vscode_build/artifacts"
node -p "require(\"./package.json\").version" > "$PWD/_vscode_build/artifacts/VERSION.txt"
git rev-parse HEAD > "$PWD/_vscode_build/artifacts/COMMIT.txt"
"${out_dir}/bin/code" --version > "$PWD/_vscode_build/artifacts/code-version.txt" 2>&1 || true
tar -czf "$PWD/_vscode_build/artifacts/VSCode-linux-x64.tar.gz" -C "$(dirname "$out_dir")" VSCode-linux-x64
ls -lh "$PWD/_vscode_build/artifacts"
'

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
exec bash "$repository_root/tools/foundations/build_project.sh"
