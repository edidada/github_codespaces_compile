#!/usr/bin/env bash
set -euo pipefail

export PROJECT_NAME='VSCode'
export PROJECT_REPOSITORY='https://github.com/microsoft/vscode.git'
export PROJECT_VERSION='latest'
export PROJECT_REF=''

# VS Code 开源版（Code - OSS）没有官方预编译 Linux 包，只能从源码构建。
# 上游 main 已从 yarn 1 迁移到 pnpm（package.json: "packageManager": "pnpm@12.16.0"），
# 因此这里按 build/azure-pipelines/linux 的 CI 路径复现：
#   1) Node 版本严格取自仓库 .nvmrc（preinstall 会校验）；
#   2) 先装 build/ 子包依赖，再跑 pnpm run preinstall 打 v8 头补丁，最后装根依赖；
#   3) pnpm run gulp vscode-linux-x64-min-ci 产出 ../VSCode-linux-x64，再打成 tar.gz。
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

npm install -g pnpm@12.16.0
pnpm -v

export npm_config_arch=x64
export ELECTRON_SKIP_BINARY_DOWNLOAD=1
export PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD=1
export ONNXRUNTIME_NODE_INSTALL=skip
export FOUNDRY_LOCAL_SKIP_INSTALL=1
export NODE_OPTIONS="--max-old-space-size=8192"

echo "== install build/ dependencies =="
pnpm --dir build install --frozen-lockfile

echo "== preinstall (patch v8 headers) =="
pnpm run preinstall

echo "== install root dependencies =="
pnpm install --frozen-lockfile

echo "== prepare electron types =="
node build/npm/electronTypes.ts

echo "== build linux x64 client: extensions + desktop bundle + package =="
# upstream 的 core-ci 会并行打 desktop / reh / reh-web 三个 bundle，在 16 GB runner 上
# nls 抽取阶段必然 OOM 被 runner 关机信号杀掉；vscode-linux-x64-min 是官方注册的
# 完整任务（编译内置扩展 -> esbuild 只打 desktop 包 -> 打包产物），内存只有单份。
pnpm run gulp vscode-linux-x64-min

out_dir="$(cd .. && pwd)/VSCode-linux-x64"
# Code - OSS 的启动器名是 code-oss（发行版才改名 code），两个都接受
launcher=""
for candidate in "${out_dir}/bin/code" "${out_dir}/bin/code-oss"; do
  if [[ -x "$candidate" ]]; then launcher="$candidate"; break; fi
done
if [[ -z "$launcher" ]]; then
  echo "no code launcher under ${out_dir}/bin" >&2
  ls -la "${out_dir}/bin" >&2 || true
  ls -la "$out_dir" >&2 || true
  exit 1
fi
echo "launcher: $launcher"

mkdir -p "$PWD/_vscode_build/artifacts"
node -p "require(\"./package.json\").version" > "$PWD/_vscode_build/artifacts/VERSION.txt"
git rev-parse HEAD > "$PWD/_vscode_build/artifacts/COMMIT.txt"
"$launcher" --version > "$PWD/_vscode_build/artifacts/code-version.txt" 2>&1 || true
tar -czf "$PWD/_vscode_build/artifacts/VSCode-linux-x64.tar.gz" -C "$(dirname "$out_dir")" VSCode-linux-x64
ls -lh "$PWD/_vscode_build/artifacts"
'

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
exec bash "$repository_root/tools/foundations/build_project.sh"
