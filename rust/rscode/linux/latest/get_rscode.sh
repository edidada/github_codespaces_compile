#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
WORK_DIR="$ROOT/_rscode_build"
SRC_DIR="$WORK_DIR/upstream"
ART_DIR="$WORK_DIR/artifacts"
ZIG_VER="0.17.1"
ZIG_SHA256="3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a"

rm -rf "$WORK_DIR"
mkdir -p "$ART_DIR"

echo "== host =="
uname -a
free -h
df -h /
node --version
bun --version
rustc --version
cargo --version

echo "== install system packages =="
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  pkg-config clang file make python3 g++ \
  libasound2-dev libfontconfig-dev libfreetype-dev libwayland-dev \
  libx11-xcb-dev libxcb1-dev libxkbcommon-x11-dev \
  libssl-dev libzstd-dev libdbus-1-dev libwebkit2gtk-4.1-dev \
  libsecret-1-dev libkrb5-dev libxkbfile-dev

echo "== install Zig ${ZIG_VER} =="
curl -fsSL -o "$WORK_DIR/zig.tar.xz" "https://ziglang.org/download/${ZIG_VER}/zig-x86_64-linux-${ZIG_VER}.tar.xz"
echo "${ZIG_SHA256}  $WORK_DIR/zig.tar.xz" | sha256sum -c -
tar xJf "$WORK_DIR/zig.tar.xz" -C "$WORK_DIR"
export PATH="$WORK_DIR/zig-x86_64-linux-${ZIG_VER}:$PATH"
zig version

echo "== clone rscode =="
git clone --depth 1 --branch main https://github.com/rokartur/rscode.git "$SRC_DIR"
cd "$SRC_DIR"
echo "rscode commit: $(git rev-parse HEAD)"

echo "== fetch ghostty zig packages =="
port/tools/fetch-ghostty-zig-packages

echo "== clone and build VS Code 1.151.0 =="
git clone --branch 1.151.0 --depth 1 https://github.com/microsoft/vscode upstream
echo "vscode commit: $(git -C upstream rev-parse HEAD)"
cd upstream
VSCODE_SKIP_NODE_VERSION_CHECK=1 npx -y pnpm@12.26.0 install
npx -y pnpm@12.26.0 run compile
cd "$SRC_DIR"

echo "== build extension host bundle =="
bun port/tools/build-exthost

echo "== add swap for fat LTO link =="
sudo swapoff -a || true
if [ ! -f /swapfile2 ]; then
  sudo fallocate -l 16G /swapfile2
  sudo chmod 600 /swapfile2
  sudo mkswap /swapfile2
fi
sudo swapon /swapfile2 || true
free -h
df -h /

echo "== cargo build release app =="
cd "$SRC_DIR/native"
CARGO_PROFILE_RELEASE_DEBUG=false cargo build --release -p app --locked
cd "$SRC_DIR"

echo "== collect artifacts =="
strip --strip-debug native/target/release/rscode
cp -p native/target/release/rscode "$ART_DIR/rscode"
file "$ART_DIR/rscode"
if ! file "$ART_DIR/rscode" | grep -q 'ELF 64-bit.*x86-64'; then
  echo "unexpected binary format"
  exit 1
fi
if [ "$(stat -c%s "$ART_DIR/rscode")" -lt 5000000 ]; then
  echo "binary unexpectedly small"
  exit 1
fi
tar -czf "$ART_DIR/rscode-linux-x64.tar.gz" -C "$ART_DIR" rscode
if [ -d out-exthost ]; then
  tar -czf "$ART_DIR/rscode-exthost.tar.gz" -C "$SRC_DIR" --exclude='out-exthost/node_modules' out-exthost
fi
{
  echo "rscode $(git -C "$SRC_DIR" rev-parse HEAD)"
  echo "vscode $(git -C "$SRC_DIR/upstream" rev-parse HEAD)"
} > "$ART_DIR/COMMIT.txt"
(
  cd "$ART_DIR"
  find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt
)
ls -lh "$ART_DIR"
echo "== done =="