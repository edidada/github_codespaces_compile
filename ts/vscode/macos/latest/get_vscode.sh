#!/usr/bin/env bash
set -euo pipefail

export PROJECT_NAME='VSCode'
export PROJECT_REPOSITORY='https://github.com/microsoft/vscode.git'
export PROJECT_VERSION='latest'
export PROJECT_REF=''

# VS Code 开源版（Code - OSS）没有官方预编译 macOS 包，只能从源码构建 Electron 桌面版。
# 与 Linux 分支同样的约束：上游 main 已迁移到 pnpm 12、Node 版本必须取自 .nvmrc，
# 且 core-ci 会并行打三个 bundle 把内存打爆，因此走单目标的 vscode-darwin-<arch>-min。
export PROJECT_BUILD_COMMAND='
set -euo pipefail

case "$(uname -m)" in
  arm64) NODE_ARCH=darwin-arm64; TARGET_ARCH=arm64 ;;
  *)     NODE_ARCH=darwin-x64;   TARGET_ARCH=x64 ;;
esac

NODE_VERSION="$(tr -d "v \r\n" < .nvmrc)"
echo "Node required by .nvmrc: ${NODE_VERSION} (${NODE_ARCH})"
curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/node-v${NODE_VERSION}-${NODE_ARCH}.tar.gz" -o /tmp/node.tgz
mkdir -p "$HOME/.local/node"
tar -xzf /tmp/node.tgz -C "$HOME/.local/node" --strip-components=1
export PATH="$HOME/.local/node/bin:$PATH"
node -v
npm -v

npm install -g pnpm@12.16.0
pnpm -v

export npm_config_arch="$TARGET_ARCH"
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

echo "== build darwin ${TARGET_ARCH} client: extensions + desktop bundle + package =="
pnpm run gulp "vscode-darwin-${TARGET_ARCH}-min"

out_dir="$(cd .. && pwd)/VSCode-darwin-${TARGET_ARCH}"
if [[ ! -d "$out_dir" ]]; then
  echo "expected ${out_dir} not found" >&2
  ls -la "$(dirname "$out_dir")" >&2 || true
  exit 1
fi
app="$(find "$out_dir" -maxdepth 1 -name "*.app" -print -quit)"
if [[ -z "$app" ]]; then
  echo "no .app bundle inside ${out_dir}" >&2
  ls -la "$out_dir" >&2 || true
  exit 1
fi
echo "app bundle: $app"

mkdir -p "$OS_ARTIFACT_DIR"
node -p "require(\"./package.json\").version" > "$OS_ARTIFACT_DIR/VERSION.txt"
git rev-parse HEAD > "$OS_ARTIFACT_DIR/COMMIT.txt"
ditto -c -k --sequesterRsrc --keepParent "$out_dir" "$OS_ARTIFACT_DIR/VSCode-darwin-${TARGET_ARCH}.zip"
ls -lh "$OS_ARTIFACT_DIR"
'

repository_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
export OS_ARTIFACT_DIR="$repository_root/_vscode_build/artifacts"
exec bash "$repository_root/tools/foundations/build_project.sh"
