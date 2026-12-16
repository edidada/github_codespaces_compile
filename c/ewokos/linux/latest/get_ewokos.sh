#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../../.." && pwd)"
WORK_DIR="$ROOT/_ewokos_build"
SRC_DIR="$WORK_DIR/upstream"
ART_DIR="$WORK_DIR/artifacts"
XPACK_VER="14.2.1-1.1"

rm -rf "$WORK_DIR"
mkdir -p "$ART_DIR"

echo "== host =="
uname -a
echo "cpus=$(nproc)"

echo "== install build dependencies =="
sudo apt-get update
sudo apt-get install -y --no-install-recommends \
  ca-certificates curl xz-utils make python3 e2fsprogs e2tools ccache

echo "== install xpack aarch64-none-elf toolchain =="
if ! curl -fsSL -o "$WORK_DIR/xpack-gcc.tar.gz" \
  "https://github.com/xpack-dev-tools/aarch64-none-elf-gcc-xpack/releases/download/v${XPACK_VER}/xpack-aarch64-none-elf-gcc-${XPACK_VER}-linux-x64.tar.gz"; then
  echo "failed to download xpack toolchain"
  exit 1
fi
tar xzf "$WORK_DIR/xpack-gcc.tar.gz" -C "$WORK_DIR"
export PATH="$WORK_DIR/xpack-aarch64-none-elf-gcc-${XPACK_VER}/bin:$PATH"
aarch64-none-elf-gcc --version | head -1

echo "== clone ewokos and submodules =="
git clone --depth 1 --branch master \
  --recurse-submodules --shallow-submodules \
  https://github.com/MisaZhu/ewokos.git "$SRC_DIR"
cd "$SRC_DIR"
echo "ewokos commit: $(git rev-parse HEAD)"
git submodule status || true

echo "== build kernel =="
make -C porting.qemu/kernel -j"$(nproc)"

echo "== build rootfs =="
make -C porting.qemu/system -j"$(nproc)"

echo "== create rootfs disk image =="
make -C porting.qemu/system sd

echo "== build EFI bootloader and initramfs =="
make -C porting.qemu/efi -j"$(nproc)"

echo "== collect artifacts =="
cp -p porting.qemu/kernel/kernel8.img "$ART_DIR/"
if [ -f porting.qemu/kernel/kernel8.elf ]; then
  cp -p porting.qemu/kernel/kernel8.elf "$ART_DIR/"
fi
cp -p porting.qemu/system/root_aarch64.img "$ART_DIR/"
cp -a porting.qemu/efi/build/esp "$ART_DIR/efi-esp"
git rev-parse HEAD > "$ART_DIR/COMMIT.txt"

for f in "$ART_DIR/kernel8.img" "$ART_DIR/root_aarch64.img" \
         "$ART_DIR/efi-esp/EFI/BOOT/BOOTAA64.EFI" \
         "$ART_DIR/efi-esp/virt/KERNEL.BIN" \
         "$ART_DIR/efi-esp/virt/INITRAMFS.IMG"; do
  if [ ! -s "$f" ]; then
    echo "missing or empty artifact: $f"
    exit 1
  fi
done

(
  cd "$ART_DIR"
  find . -type f ! -name sha256sums.txt -print0 | sort -z | xargs -0 sha256sum > sha256sums.txt
)
ls -lh "$ART_DIR"
echo "== done =="
