#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
WORK_DIR="$ROOT/_dropbear_build"
SRC_DIR="$WORK_DIR/src"
PREFIX="$WORK_DIR/prefix"
ART_DIR="$WORK_DIR/artifacts"

rm -rf "$WORK_DIR"
mkdir -p "$ART_DIR" "$PREFIX"

echo "== host =="
uname -a
echo "cpus=$(nproc)"
free -h
df -h /

echo "== resolve latest Dropbear stable release tag =="
DROPBEAR_TAG="$(git ls-remote --tags --refs https://github.com/mkj/dropbear.git \
  | sed 's#.*refs/tags/##' \
  | grep -E '^DROPBEAR_[0-9]{4}\.[0-9]+$' \
  | sort -V | tail -1)"
if [ -z "$DROPBEAR_TAG" ]; then
  echo "failed to resolve Dropbear tag"
  exit 1
fi
DROPBEAR_VERSION="${DROPBEAR_TAG#DROPBEAR_}"
echo "DROPBEAR_TAG=${DROPBEAR_TAG}"
echo "DROPBEAR_VERSION=${DROPBEAR_VERSION}"

echo "== install build dependencies =="
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  ca-certificates git file xz-utils \
  build-essential make gcc pkg-config \
  zlib1g-dev

echo "== clone dropbear =="
git clone --depth 1 --branch "$DROPBEAR_TAG" https://github.com/mkj/dropbear.git "$SRC_DIR"
cd "$SRC_DIR"
echo "dropbear commit: $(git rev-parse HEAD)"

echo "== configure =="
./configure --prefix="$PREFIX"

echo "== build =="
PROGS="dropbear dbclient dropbearkey dropbearconvert scp"
make -j"$(nproc)" PROGRAMS="$PROGS"

echo "== install =="
make PROGRAMS="$PROGS" install

echo "== verify binaries =="
for bin in "$PREFIX/sbin/dropbear" "$PREFIX/bin/dbclient" "$PREFIX/bin/dropbearkey" "$PREFIX/bin/dropbearconvert" "$PREFIX/bin/scp"; do
  if [ ! -x "$bin" ]; then
    echo "missing binary: $bin"
    exit 1
  fi
  file "$bin"
done
"$PREFIX/sbin/dropbear" -V 2>&1 | head -2 || true

echo "== collect artifacts =="
strip --strip-debug "$PREFIX/sbin/dropbear" "$PREFIX/bin/dbclient" "$PREFIX/bin/dropbearkey" "$PREFIX/bin/dropbearconvert" "$PREFIX/bin/scp"
mkdir -p "$ART_DIR/bin"
cp -p "$PREFIX/sbin/dropbear" "$ART_DIR/bin/dropbear"
cp -p "$PREFIX/bin/dbclient" "$ART_DIR/bin/dbclient"
cp -p "$PREFIX/bin/dropbearkey" "$ART_DIR/bin/dropbearkey"
cp -p "$PREFIX/bin/dropbearconvert" "$ART_DIR/bin/dropbearconvert"
cp -p "$PREFIX/bin/scp" "$ART_DIR/bin/scp"
for bin in "$ART_DIR"/bin/*; do
  if ! file "$bin" | grep -q 'ELF 64-bit.*x86-64'; then
    echo "unexpected binary format: $bin"
    exit 1
  fi
done
tar -czf "$ART_DIR/dropbear-${DROPBEAR_VERSION}-linux-x64.tar.gz" -C "$PREFIX" .
echo "dropbear ${DROPBEAR_VERSION} $(git -C "$SRC_DIR" rev-parse HEAD)" > "$ART_DIR/COMMIT.txt"
(
  cd "$ART_DIR"
  find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt
)
ls -lh "$ART_DIR" "$ART_DIR/bin"
echo "== done =="