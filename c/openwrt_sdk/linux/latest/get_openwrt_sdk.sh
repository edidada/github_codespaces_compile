#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
WORK_DIR="$ROOT/_openwrt_sdk_build"
SRC_DIR="$WORK_DIR/src"
ART_DIR="$WORK_DIR/artifacts"

rm -rf "$WORK_DIR"
mkdir -p "$ART_DIR"

echo "== host =="
uname -a
echo "cpus=$(nproc)"
free -h
df -h /

echo "== free disk and add swap =="
sudo rm -rf /usr/share/dotnet /usr/share/swift /usr/local/lib/android /opt/ghc \
  /opt/hostedtoolcache/CodeQL /usr/local/.ghcup /usr/lib/jvm /usr/share/miniconda \
  /opt/microsoft /usr/lib/google-cloud-sdk /usr/local/.ndk /usr/lib/mono || true
sudo apt-get clean || true
sudo docker image prune -af >/dev/null 2>&1 || true
sudo swapoff -a || true
sudo rm -f /swapfile
sudo fallocate -l 8G /swapfile || sudo dd if=/dev/zero of=/swapfile bs=1M count=8192
sudo chmod 600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile
df -h /
free -h

echo "== install build dependencies =="
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  ca-certificates git file wget curl rsync subversion patch diffutils \
  build-essential gcc g++ make gawk gettext xsltproc \
  libncurses-dev zlib1g-dev libssl-dev libelf-dev \
  flex bison gperf bc time \
  libmpc-dev libmpfr-dev libgmp-dev libpam0g-dev \
  python3 python3-setuptools python3-pyelftools \
  unzip xz-utils zstd bzip2

echo "== resolve latest OpenWrt stable tag =="
OPENWRT_TAG="$(git ls-remote --tags --refs https://github.com/openwrt/openwrt.git \
  | sed 's#.*refs/tags/##' \
  | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
  | sort -V | tail -1)"
if [ -z "$OPENWRT_TAG" ]; then
  echo "failed to resolve OpenWrt tag"
  exit 1
fi
OPENWRT_VERSION="${OPENWRT_TAG#v}"
echo "OPENWRT_TAG=$OPENWRT_TAG"
echo "OPENWRT_VERSION=$OPENWRT_VERSION"

echo "== clone OpenWrt =="
git clone --depth 1 --branch "$OPENWRT_TAG" https://github.com/openwrt/openwrt.git "$SRC_DIR"
cd "$SRC_DIR"
OPENWRT_COMMIT="$(git rev-parse HEAD)"
echo "OPENWRT_COMMIT=$OPENWRT_COMMIT"

echo "== update feeds =="
./scripts/feeds update -a
./scripts/feeds install -a

echo "== configure x86_64 SDK =="
cat > .config <<'EOF'
CONFIG_TARGET_x86=y
CONFIG_TARGET_x86_64=y
CONFIG_TARGET_x86_64_Generic=y
CONFIG_SDK=y
EOF
make defconfig
if ! grep -q '^CONFIG_SDK=y' .config; then
  echo "CONFIG_SDK is not enabled after defconfig"
  exit 1
fi

echo "== build firmware + SDK =="
if ! make -j"$(nproc)" > build.log 2>&1; then
  echo "BUILD FAILED, last 200 lines:"
  tail -n 200 build.log
  exit 1
fi
echo "build finished"
tail -n 40 build.log || true

echo "== verify SDK artifact =="
OUT_DIR="$SRC_DIR/bin/targets/x86/64"
SDK_FILE="$(find "$OUT_DIR" -maxdepth 1 -type f -name 'openwrt-sdk-*.tar.zst' | sort | tail -1)"
if [ -z "$SDK_FILE" ] || [ ! -f "$SDK_FILE" ]; then
  echo "SDK archive not found in $OUT_DIR"
  ls -lh "$OUT_DIR" || true
  exit 1
fi
echo "SDK_FILE=$SDK_FILE"
ls -lh "$SDK_FILE"
file "$SDK_FILE"
SDK_BASE="$(basename "$SDK_FILE")"
if [[ "$SDK_BASE" != "openwrt-sdk-${OPENWRT_VERSION}-"* ]]; then
  VERSIONED_NAME="openwrt-sdk-${OPENWRT_VERSION}-${SDK_BASE#openwrt-sdk-}"
  cp -p "$SDK_FILE" "$WORK_DIR/$VERSIONED_NAME"
  SDK_FILE="$WORK_DIR/$VERSIONED_NAME"
  echo "Renamed artifact to $VERSIONED_NAME"
fi
tar -I zstd -tf "$SDK_FILE" > "$WORK_DIR/sdk_files.txt"
if ! grep -q '/Makefile$' "$WORK_DIR/sdk_files.txt"; then
  echo "SDK archive content check failed"
  head -n 20 "$WORK_DIR/sdk_files.txt" || true
  exit 1
fi
echo "SDK archive entries: $(wc -l < "$WORK_DIR/sdk_files.txt")"
head -n 5 "$WORK_DIR/sdk_files.txt" || true

echo "== collect artifacts =="
cp -p "$SDK_FILE" "$ART_DIR/"
if [ -f "$OUT_DIR/sha256sums" ]; then
  cp -p "$OUT_DIR/sha256sums" "$ART_DIR/sha256sums"
fi
cp .config "$ART_DIR/config.txt"
{
  echo "openwrt ${OPENWRT_VERSION}"
  echo "tag=${OPENWRT_TAG}"
  echo "commit=${OPENWRT_COMMIT}"
  echo "sdk=$(basename "$SDK_FILE")"
} > "$ART_DIR/COMMIT.txt"
(
  cd "$ART_DIR"
  find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt
)
ls -lh "$ART_DIR"
echo "== done =="