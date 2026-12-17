#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
WORK_DIR="$ROOT/_mariadb_build"
SRC_DIR="$WORK_DIR/src"
BUILD_DIR="$WORK_DIR/build"
PREFIX="$WORK_DIR/prefix"
ART_DIR="$WORK_DIR/artifacts"

rm -rf "$WORK_DIR"
mkdir -p "$ART_DIR" "$BUILD_DIR" "$PREFIX"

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

echo "== resolve latest MariaDB stable tag =="
MARIADB_TAG="$(git ls-remote --tags --refs https://github.com/MariaDB/server.git \
  | sed 's#.*refs/tags/##' \
  | grep -E '^mariadb-[0-9]+\.[0-9]+\.[0-9]+$' \
  | sort -V | tail -1)"
if [ -z "$MARIADB_TAG" ]; then
  echo "failed to resolve MariaDB tag"
  exit 1
fi
MARIADB_VERSION="${MARIADB_TAG#mariadb-}"
echo "MARIADB_TAG=$MARIADB_TAG"
echo "MARIADB_VERSION=$MARIADB_VERSION"

echo "== install build dependencies =="
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  ca-certificates git curl file xz-utils \
  build-essential cmake pkg-config \
  bison flex gawk gettext \
  libncurses-dev libssl-dev libaio-dev libpcre2-dev \
  zlib1g-dev libzstd-dev liblz4-dev libxml2-dev libedit-dev \
  libcurl4-openssl-dev liburing-dev libnuma-dev libsystemd-dev

echo "== download MariaDB source tarball =="
TARBALL="$WORK_DIR/mariadb-${MARIADB_VERSION}.tar.gz"
curl -fL --retry 3 --retry-delay 5 \
  "https://archive.mariadb.org/mariadb-${MARIADB_VERSION}/source/mariadb-${MARIADB_VERSION}.tar.gz" \
  -o "$TARBALL"
mkdir -p "$SRC_DIR"
tar -xzf "$TARBALL" -C "$SRC_DIR" --strip-components=1
cd "$SRC_DIR"
echo "source extracted: $MARIADB_VERSION"
ls -la | head -20

echo "== configure MariaDB =="
cmake -S "$SRC_DIR" -B "$BUILD_DIR" \
  -DCMAKE_INSTALL_PREFIX="$PREFIX" \
  -DCMAKE_BUILD_TYPE=Release \
  -DWITH_UNIT_TESTS=OFF \
  -DWITH_EMBEDDED_SERVER=OFF \
  -DWITH_MARIABACKUP=OFF \
  -DWITH_WSREP=OFF \
  -DWITH_SSL=system \
  -DWITH_ZLIB=system \
  -DWITH_PCRE=system \
  -DPLUGIN_COLUMNSTORE=NO \
  -DPLUGIN_MROONGA=NO \
  -DPLUGIN_ROCKSDB=NO \
  -DPLUGIN_CONNECT=NO \
  -DPLUGIN_SPIDER=NO

echo "== build MariaDB =="
cmake --build "$BUILD_DIR" -j"$(nproc)"

echo "== install MariaDB =="
cmake --install "$BUILD_DIR"

echo "== verify binaries =="
export LD_LIBRARY_PATH="$PREFIX/lib:$PREFIX/lib/mariadb:${LD_LIBRARY_PATH:-}"
for bin in "$PREFIX/bin/mariadbd" "$PREFIX/bin/mariadb" "$PREFIX/scripts/mariadb-install-db" "$PREFIX/bin/mariadb-dump"; do
  if [ ! -e "$bin" ]; then
    echo "missing binary: $bin"
    exit 1
  fi
done
"$PREFIX/bin/mariadbd" --version | tee "$ART_DIR/MARIADB_VERSION.txt"
"$PREFIX/bin/mariadb" --version
file "$PREFIX/bin/mariadbd"

echo "== collect artifacts =="
tar -czf "$ART_DIR/mariadb-${MARIADB_VERSION}-linux-x64.tar.gz" -C "$PREFIX" .
echo "mariadb ${MARIADB_VERSION} tag=${MARIADB_TAG}" > "$ART_DIR/COMMIT.txt"
(
  cd "$ART_DIR"
  find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt
)
ls -lh "$ART_DIR"
du -sh "$PREFIX"
echo "== done =="