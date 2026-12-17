#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
WORK_DIR="$ROOT/_openwrt_build"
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

echo "== clone OpenWrt =="
git clone --depth 1 --branch "$OPENWRT_TAG" https://github.com/openwrt/openwrt.git "$SRC_DIR"
cd "$SRC_DIR"
OPENWRT_COMMIT="$(git rev-parse HEAD)"
echo "OPENWRT_COMMIT=$OPENWRT_COMMIT"

echo "== update feeds =="
./scripts/feeds update -a
./scripts/feeds install -a

echo "== configure x86_64 =="
cat > .config <<'EOF'
CONFIG_TARGET_x86=y
CONFIG_TARGET_x86_64=y
CONFIG_TARGET_x86_64_Generic=y
EOF
make defconfig

echo "== build firmware =="
if ! make -j"$(nproc)" > build.log 2>&1; then
  echo "BUILD FAILED, last 200 lines:"
  tail -n 200 build.log
  exit 1
fi
echo "build finished"
tail -n 30 build.log || true

echo "== collect artifacts =="
OUT_DIR="$SRC_DIR/bin/targets/x86/64"
if [ ! -d "$OUT_DIR" ]; then
  echo "missing output dir: $OUT_DIR"
  exit 1
fi
if ! find "$OUT_DIR" -maxdepth 1 -type f \( -name '*.img*' -o -name '*.tar.gz' -o -name '*.bin' -o -name '*.rootfs*' \) | grep -q .; then
  echo "no firmware images found"
  ls -lh "$OUT_DIR" || true
  exit 1
fi
mkdir -p "$ART_DIR/images"
cp -a "$OUT_DIR"/. "$ART_DIR/images/"
cp .config "$ART_DIR/config.txt"
tar -czf "$ART_DIR/openwrt-${OPENWRT_VERSION}-x86-64-images.tar.gz" -C "$ART_DIR/images" .
echo "openwrt $OPENWRT_COMMIT" > "$ART_DIR/COMMIT.txt"
(
  cd "$ART_DIR"
  find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt
)
ls -lh "$ART_DIR" "$ART_DIR/images"
echo "== done =="