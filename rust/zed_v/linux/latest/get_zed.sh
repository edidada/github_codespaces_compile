#!/bin/bash
# Zed（zed-industries/zed）Linux x86_64 源码构建：GUI 主体（zed-editor）+ CLI（zed）+ 运行时库。
#
# 说明：
#   - 上游用 rust-toolchain.toml 固定 stable 工具链（1.100.0），系统依赖由 script/linux 安装。
#   - 只构建 -p zed --bin zed 与 -p cli --bin cli，不跑 cargo xtask / 全工作区，
#     避免把 xtask、storybook、测试二进制一起编进去（老流水线用 cargo run，直接把 GUI 拉起来卡满 6 小时）。
#   - 不做上游 bundle-linux 的完整发布打包：那套要 cargo-about 生成三方 licenses、musl 版
#     remote_server、sentry 符号上传，对本仓库用途（拿到可执行产物）过重。
#     这里自己收 binary + ldd 依赖库 + 启动器，产物解包即可运行。
#   - 版本默认解析上游最新稳定 tag（vX.Y.Z，排除 -pre），可用 ZED_REF 覆盖。
set -euo pipefail

ZED_REF="${ZED_REF:-}"
REPO_URL="${REPO_URL:-https://github.com/zed-industries/zed.git}"
WORK="${WORK:-${HOME}/zed-build}"
REPOSITORY_ROOT="${REPOSITORY_ROOT:-$PWD}"
BUILD_DIR="${REPOSITORY_ROOT}/_zed_build"
ARTIFACT_DIR="${BUILD_DIR}/artifacts"
SRC_DIR="${WORK}/zed"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }

# ---------------------------------------------------------------- 0. 解析版本
if [ -z "${ZED_REF}" ]; then
  ZED_REF="$(git ls-remote --tags --refs "${REPO_URL}" \
    | sed 's#.*refs/tags/##' \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
    | sort -V | tail -1)"
  [ -n "${ZED_REF}" ] || { echo "FATAL: 解析不到 Zed 稳定 tag" >&2; exit 1; }
fi

ZED_VERSION="${ZED_REF#v}"

echo "==== 构建参数 ===="
echo "ZED_REF     = ${ZED_REF}"
echo "ZED_VERSION = ${ZED_VERSION}"
echo "SRC_DIR     = ${SRC_DIR}"
echo "================"

# ---------------------------------------------------------------- 1. 依赖
log "安装 Linux 构建依赖（优先用上游 script/linux）"
sudo apt-get update -qq
mkdir -p "${WORK}"
if [ ! -d "${SRC_DIR}/.git" ]; then
  rm -rf "${SRC_DIR}"
  git clone --depth 1 --branch "${ZED_REF}" "${REPO_URL}" "${SRC_DIR}"
fi
cd "${SRC_DIR}"
if ! ./script/linux; then
  log "上游 script/linux 失败，回退到显式依赖安装"
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    build-essential gcc g++ clang lld llvm cmake make git curl jq gettext-base elfutils \
    libasound2-dev libfontconfig-dev libgit2-dev libglib2.0-dev libssl-dev libva-dev \
    libvulkan1 libwayland-dev libx11-xcb-dev libxkbcommon-x11-dev libzstd-dev \
    libsqlite3-dev musl-tools musl-dev pipewire xdg-desktop-portal xvfb >/dev/null
fi
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq xvfb binutils >/dev/null

export PATH="${HOME}/.cargo/bin:${PATH}"
log "工具链"
rustup show active-toolchain || rustup show
cargo --version
rustc --version

# ---------------------------------------------------------------- 2. 构建
log "构建 zed（GUI，release）"
export CARGO_NET_RETRY=10
export CARGO_HTTP_TIMEOUT=120
export CARGO_TERM_COLOR=never
if ! cargo build --release -p zed --bin zed; then
  log "zed release 构建失败，重试一次"
  cargo build --release -p zed --bin zed
fi

log "构建 zed CLI（release）"
cargo build --release -p cli --bin cli

# ---------------------------------------------------------------- 3. 收产物
log "收集产物"
rm -rf "${ARTIFACT_DIR}"
mkdir -p "${ARTIFACT_DIR}/bin" "${ARTIFACT_DIR}/lib"

cp target/release/zed "${ARTIFACT_DIR}/bin/zed-editor"
cp target/release/cli "${ARTIFACT_DIR}/bin/zed"
chmod +x "${ARTIFACT_DIR}/bin/zed-editor" "${ARTIFACT_DIR}/bin/zed"
strip --strip-debug "${ARTIFACT_DIR}/bin/zed-editor" || true
strip --strip-debug "${ARTIFACT_DIR}/bin/zed" || true

# 依赖库：只拷非系统库；GLib 系与 libc/libm/libpthread 等一律用宿主自带（dlopen 的插件必须匹配宿主 GLib）
missing_libs="$(ldd "${ARTIFACT_DIR}/bin/zed-editor" | grep 'not found' || true)"
if [ -n "${missing_libs}" ]; then
  echo "FATAL: zed-editor 缺少运行库：" >&2
  echo "${missing_libs}" >&2
  exit 1
fi
ldd "${ARTIFACT_DIR}/bin/zed-editor" \
  | awk '{print $3}' | grep '^/' \
  | grep -vE '/(libc|libm|libpthread|librt|libdl|libgcc_s|libasound|libglib-2\.0|libgobject-2\.0|libgio-2\.0|libgmodule-2\.0|libpcre|libpcre2-8|libmount|libblkid|libselinux|libffi|libresolv|libz)\.so' \
  | sort -u | while read -r lib; do
      cp -L "${lib}" "${ARTIFACT_DIR}/lib/" || true
    done

# 启动器：优先用包内 lib，再回落宿主库
cat > "${ARTIFACT_DIR}/zed" <<'LAUNCHER'
#!/bin/sh
here=$(cd "$(dirname "$0")" && pwd)
export LD_LIBRARY_PATH="$here/lib:${LD_LIBRARY_PATH:-}"
exec "$here/bin/zed-editor" "$@"
LAUNCHER
chmod +x "${ARTIFACT_DIR}/zed"

cp LICENSE-GPL "${ARTIFACT_DIR}/LICENSE-GPL"
cp README.md "${ARTIFACT_DIR}/README.md"

commit="$(git rev-parse HEAD)"
cat > "${ARTIFACT_DIR}/VERSION.txt" <<EOF
project=zed-industries/zed
tag=${ZED_REF}
version=${ZED_VERSION}
commit=${commit}
rustc=$(rustc --version)
bins=zed-editor zed
built=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

# ---------------------------------------------------------------- 4. 冒烟
log "冒烟测试"
"${ARTIFACT_DIR}/bin/zed" --version || log "WARN: CLI --version 非零退出"
if command -v xvfb-run >/dev/null 2>&1; then
  timeout 90 xvfb-run -a -s "-screen 0 1280x800x24" "${ARTIFACT_DIR}/zed" --version \
    || log "WARN: GUI --version 在 xvfb 下非零退出（无 GPU 的 runner 上常见，不影响产物打包）"
else
  log "WARN: 无 xvfb-run，跳过 GUI 冒烟"
fi
"${ARTIFACT_DIR}/bin/zed" --help >/dev/null 2>&1 || log "WARN: CLI --help 非零退出"

# ---------------------------------------------------------------- 5. 打包
log "打包"
cd "${BUILD_DIR}"
pkg="zed-${ZED_VERSION}-linux-x64"
tar -czf "${pkg}.tar.gz" -C "${ARTIFACT_DIR}" .
if command -v xz >/dev/null 2>&1; then
  tar -cJf "${pkg}.tar.xz" -C "${ARTIFACT_DIR}" .
fi

log "产物清单："
find "${BUILD_DIR}" -maxdepth 1 -type f \( -name '*.tar.gz' -o -name '*.tar.xz' \) -printf '%12s  %p\n'
find "${ARTIFACT_DIR}" -maxdepth 2 -type f -printf '%12s  %p\n' | sort -k2 | head -40
