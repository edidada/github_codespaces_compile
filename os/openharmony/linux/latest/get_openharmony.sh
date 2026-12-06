#!/bin/bash
# OpenHarmony（Code - OSS 之外的另一条"整机 OS"线）整体构建：
#   repo init/sync manifest → build/prebuilts_download.sh → build.sh --product-name <product>
#
# 和 AOSP 那条不同，这条跑在 GitHub 托管 runner 上：OpenHarmony 的 manifest
# 只有 492 个仓（AOSP 是 1000+ 且单仓巨大），--depth=1 全量大约 20~25 GB，
# 加上 prebuilts（clang/node/python，约 8 GB）和 out/（mini 产品约 6~8 GB），
# 清理掉 runner 预装的 dotnet / Android SDK / hostedtoolcache 后能塞进 ~84 GB 根盘。
#
# 产品默认取 rk3568_mini_system：它是标准系统构建链（GN + ninja + build.sh）上的
# 最小产品集（base/standard_system.json，无 selinux、无 JS api），产物仍是
# out/<product>/packages/phone/images 下的完整镜像集。换完整 rk3568 只改 PRODUCT。
set -euo pipefail

OH_BRANCH="${OH_BRANCH:-OpenHarmony-6.1-Release}"
PRODUCT="${PRODUCT:-rk3568}"
MANIFEST_URL="${MANIFEST_URL:-https://gitcode.com/openharmony/manifest.git}"
# gitee 版 repo 工具（google 那份也行，但海外 IP 拉 storage.googleapis.com 不稳）
REPO_URL="${REPO_URL:-https://gitee.com/oschina/repo/raw/fork_flow/repo-py3}"
OH_WORK_DIR="${OH_WORK_DIR:-${HOME}/oh-build}"
JOBS="${JOBS:-}"
SKIP_PREBUILTS="${SKIP_PREBUILTS:-0}"
MIN_FREE_GB="${MIN_FREE_GB:-8}"

[ -n "${JOBS}" ] || JOBS="$(nproc)"
REPOSITORY_ROOT="${REPOSITORY_ROOT:-$PWD}"
ARTIFACT_DIR="${REPOSITORY_ROOT}/_openharmony_build/artifacts"

log() { echo "[$(date -u +%H:%M:%S)] $*"; }
free_gb() { df -BG --output=avail / | tail -1 | tr -dc '0-9'; }
need_free() {
  local want="$1" step="$2" have
  have="$(free_gb)"
  log "磁盘：${step} 前剩余 ${have} GB（要求 >= ${want} GB）"
  if [ "${have}" -lt "${want}" ]; then
    echo "FATAL: 磁盘不够，${step} 会失败。当前 ${have} GB < ${want} GB" >&2
    df -h >&2
    exit 1
  fi
}

echo "==== 构建参数 ===="
echo "OH_BRANCH   = ${OH_BRANCH}"
echo "PRODUCT     = ${PRODUCT}"
echo "MANIFEST    = ${MANIFEST_URL}"
echo "WORK_DIR    = ${OH_WORK_DIR}"
echo "JOBS        = ${JOBS}"
echo "=================="

# ---------------------------------------------------------------- 1. 腾磁盘
log "清理 runner 预装大件（dotnet / Android SDK / hostedtoolcache / docker 镜像）"
sudo rm -rf /usr/share/dotnet /usr/local/lib/android /opt/ghc /opt/hostedtoolcache \
            /usr/local/share/chromium /usr/local/share/powershell 2>/dev/null || true
sudo apt-get clean || true
docker image prune -af >/dev/null 2>&1 || true
df -h /

# ---------------------------------------------------------------- 2. 依赖
# 注意：不能把整串包名一次 apt install。任何一个包名在当前镜像里不存在，
# 整个事务会失败（一个都不装），日志还被 tail 吞掉。逐个装 + 单独报错。
log "安装构建依赖"
sudo apt-get update -qq
APT_PKGS="git git-lfs curl wget unzip zip rsync ccache bc cpio m4 flex bison libfl-dev
  libfl2
  python3 python3-pip python3-venv build-essential zlib1g-dev libssl-dev
  libelf-dev libncurses5-dev libgl1-mesa-dev libc6-dev-i386 lib32z1-dev
  dosfstools mtools gcc-multilib genext2fs device-tree-compiler u-boot-tools
  mtd-utils lz4 liblz4-tool e2fsprogs xz-utils bzip2
  f2fs-tools squashfs-tools android-sdk-libsparse-utils
  libxcursor-dev libxrandr-dev libxinerama-dev libxi-dev libx11-dev libx11-xcb-dev
  libtinfo5 libncurses5 lib32ncurses5
  libxext-dev libxrender-dev libxfixes-dev libxkbcommon-dev libwayland-dev
  libxcb1-dev libxcb-icccm4-dev libxcb-image0-dev libxcb-keysyms1-dev
  libxcb-randr0-dev libxcb-render-util0-dev libxcb-shape0-dev libxcb-xfixes0-dev
  libgl1-mesa-dev libegl1-mesa-dev libgles2-mesa-dev libasound2-dev
  libtinfo5 libncurses5"
for pkg in ${APT_PKGS}; do
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${pkg}" >/tmp/apt.log 2>&1 \
    || log "WARN: apt 装 ${pkg} 失败（$(grep -m1 -E 'E: |Unable to locate' /tmp/apt.log || echo 未知原因)）"
done

# FlexLexer.h 在 Ubuntu 上是 libfl-dev 提供的（不是 flex 包），updater 的 lexer 生成脚本硬读这个路径。
#
# 编译期必须存在的工具/头文件，缺了就在 30 分钟后才炸（updater 的 lexer 需要 FlexLexer.h）
missing=""
for f in /usr/include/FlexLexer.h; do [ -f "$f" ] || missing="${missing} ${f}"; done
for c in flex bison m4 bc rsync zip cpio make gcc g++ genext2fs dtc mkimage; do
  command -v "$c" >/dev/null 2>&1 || missing="${missing} ${c}"
done
if [ -n "${missing}" ]; then
  echo "FATAL: 构建依赖不齐，缺：${missing}" >&2
  dpkg -l flex bison 2>/dev/null | tail -3 >&2
  exit 1
fi
log "依赖检查通过（flex/bison/m4/bc/zip 都在，FlexLexer.h 存在）"
git lfs install --skip-repo >/dev/null 2>&1 || true
python3 -m pip install --quiet --upgrade pip requests 2>/dev/null || \
  python3 -m pip install --quiet --break-system-packages -i https://repo.huaweicloud.com/repository/pypi/simple requests || true

# repo 工具放到 PATH
if ! command -v repo >/dev/null 2>&1; then
  sudo mkdir -p /usr/local/bin
  sudo curl -fsSL "${REPO_URL}" -o /usr/local/bin/repo
  sudo chmod a+x /usr/local/bin/repo
fi
repo --version 2>&1 | head -2 || true

# ---------------------------------------------------------------- 3. repo init / sync
need_free 25 "repo sync"
mkdir -p "${OH_WORK_DIR}"
cd "${OH_WORK_DIR}"
if [ ! -d .repo ]; then
  log "repo init -b ${OH_BRANCH}"
  # --depth=1：manifest 里每个仓只取一个提交，体积能砍掉一半以上
  repo init -u "${MANIFEST_URL}" -b "${OH_BRANCH}" --no-repo-verify --depth=1
fi
# 只覆盖当前分支的 manifest（上游偶尔会改 include 结构）
log "repo sync（-c --no-tags，失败重试 3 轮）"
for attempt in 1 2 3; do
  if repo sync -c --no-tags --no-clone-bundle --force-sync -j"${JOBS}"; then
    log "repo sync 成功（第 ${attempt} 轮）"
    break
  fi
  if [ "${attempt}" = 3 ]; then
    echo "FATAL: repo sync 连续 3 轮失败" >&2
    exit 1
  fi
  log "repo sync 第 ${attempt} 轮失败，30s 后重试"
  sleep 30
done
log "源码体积：$(du -sh --exclude=.repo . 2>/dev/null | cut -f1)，.repo：$(du -sh .repo | cut -f1)"

# LFS 大文件（部分 device_soc / third_party 仓用 LFS 存 .so、固件），失败不致命
log "git lfs pull（失败忽略）"
repo forall -c 'git lfs pull' >/tmp/lfs.log 2>&1 || log "lfs pull 有仓失败，已忽略（详见 /tmp/lfs.log）"

need_free 14 "prebuilts + 编译"

# ---------------------------------------------------------------- 4. prebuilts
if [ "${SKIP_PREBUILTS}" != "1" ]; then
  log "build/prebuilts_download.sh"
  export PATH="${OH_WORK_DIR}/prebuilts/build-tools/common/nodejs/current/bin:${PATH}"
  bash build/prebuilts_download.sh || bash build/prebuilts_download.sh
  log "prebuilts 完成：$(du -sh prebuilts 2>/dev/null | cut -f1)"
fi

# ---------------------------------------------------------------- 5. 编译
# 标准系统编译 out/ 要 20 GB 以上，托管 runner 剩 40 GB 上下：
# 编译不需要 git 历史，也不需要 XTS 用例，清掉换空间。
#   * test/ 不能整个删：rk3568 的 product 配置里有 wukong 部件（test/wukong），
#     删掉会报 "find component wukong failed"。只删体积最大的 test/xts。
#   * kernel/linux/* 的 .git 必须保留：kernel 的 build_kernel.sh 里会跑
#     git 取版本，删了会 "fatal: not a git repository" 直接失败。
#   * 其它仓库先删 .git 再删 .repo：repo 的 .git 是指到 .repo/projects 的符号
#     链接，只删 .repo 会留悬空链接，SDK 阶段的 shutil.copytree 会报
#     "No such file or directory: interface/sdk-js/.git/config"。
resolve_gitdir() {
  local p="$1" gd=""
  if [ -L "$p/.git" ]; then
    gd="$(readlink -f "$p/.git" || true)"
  elif [ -f "$p/.git" ]; then
    gd="$(sed -n 's/^gitdir: //p' "$p/.git")"
    [ -n "$gd" ] && gd="$(cd "$p" && readlink -f "$gd")"
  fi
  [ -n "$gd" ] && printf '%s' "$gd"
}

log "把 kernel/linux/* 的 git 目录落盘（编译期要 git 版本号）"
for d in "${OH_WORK_DIR}"/kernel/linux/*/; do
  d="${d%/}"
  [ -e "$d/.git" ] || continue
  if gd="$(resolve_gitdir "$d")" && [ -n "$gd" ] && [ -d "$gd" ]; then
    rm -f "$d/.git" && mv "$gd" "$d/.git" && log "  keep git: ${d#${OH_WORK_DIR}/}"
  fi
done

log "清掉 .repo / 其余仓库 .git / test/xts"
du -sh .repo 2>/dev/null || true
du -sh test/xts 2>/dev/null || true
repo forall -c 'case "$REPO_PATH" in kernel/linux/*) ;; *) rm -rf .git ;; esac' >/dev/null 2>&1 || true
rm -rf .repo test/xts
log "清理后剩余 $(free_gb) GB"
need_free 30 "build.sh"

# 注：不加 --no-prebuilt-sdk。build.sh 默认追加 --prebuilt-sdk=true，缺 SDK 时 hb 会
# 先自己把 ohos-sdk 编译进 prebuilts/ohos-sdk/linux/<api>（web/webview 的
# libbundle_ndk.z.so 从这里来），加 --no-prebuilt-sdk 会让 ninja 找不到它。
#
# rk3568_mini_system 的 vendor 配置里写了 feature `is_support_boot_animation`，
# 但 6.1-Release 的 rockchip_products bundle.json 没定义它，hb 会直接抛
# OHOSException 2006。上游配置和部件不同步，这里就地删掉这条 feature。
# productdefine/common/inherit/ipcamera.json 里列了 thirdparty/libsnd 组件，
# 但 6.1-Release 的源码树里没有任何 bundle 声明 component libsnd（LOAD 阶段
# 直接 "find component libsnd failed"）。产品配置先剔掉，避免整份构建立刻失败。
IPCAM_INHERIT="${OH_WORK_DIR}/productdefine/common/inherit/ipcamera.json"
if [ -f "${IPCAM_INHERIT}" ]; then
  log "剔除 ipcamera inherit 中未定义的组件：libsnd"
  python3 - "${IPCAM_INHERIT}" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding='utf-8'))
for sub in d.get('subsystems', []):
    if isinstance(sub.get('components'), list):
        sub['components'] = [c for c in sub['components']
                             if c.get('component') != 'libsnd']
json.dump(d, open(p, 'w', encoding='utf-8'), indent=2, ensure_ascii=False)
PY
fi
PRODUCT_CONFIG="${OH_WORK_DIR}/vendor/hihope/${PRODUCT}/config.json"
if [ -f "${PRODUCT_CONFIG}" ] && grep -q 'is_support_boot_animation' "${PRODUCT_CONFIG}"; then
  log "剔除 ${PRODUCT} 配置中未定义的 feature：is_support_boot_animation"
  python3 - "${PRODUCT_CONFIG}" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding='utf-8'))
for sub in d.get('subsystems', []):
    for comp in sub.get('components', []):
        if isinstance(comp.get('features'), list):
            comp['features'] = [f for f in comp['features']
                                if not str(f).startswith('is_support_boot_animation')]
json.dump(d, open(p, 'w', encoding='utf-8'), indent=2, ensure_ascii=False)
PY
fi

# 部分部件（arkui 的 ark_breakpoint 等）在编译期跑 npm install 拉依赖，
# 默认 registry.npmjs.org 在 runner 上经常 cb() never called 直接失败。
export NPM_CONFIG_REGISTRY="${NPM_CONFIG_REGISTRY:-https://registry.npmmirror.com}"
export npm_config_registry="${NPM_CONFIG_REGISTRY}"
if command -v npm >/dev/null 2>&1; then
  npm config set registry "${NPM_CONFIG_REGISTRY}" >/dev/null 2>&1 || true
  log "npm registry = $(npm config get registry 2>/dev/null)"
fi

# arkcompiler 的 isa/gen.rb 直接用 OpenStruct 却没 require：
# Ruby 3.4+ 把 ostruct 变成 bundled gem 不再自动加载，SDK 阶段会
# "uninitialized constant OpenStruct (NameError)"。用 RUBYOPT 全进程预加载。
export RUBYOPT="-rostruct"
ruby -v 2>&1 | head -1 || true

# drivers/interface 的部分头文件（如 display composer）在当前 manifest 里放在
# <ver>/include/ 下，但 device_soc_rockchip 等旧代码按 <ver>/xxx.h 引用。
# 补一层兼容链接，新旧两种 include 布局都能解析。
log "补 drivers/interface 头文件旧布局兼容链接"
for inc in "${OH_WORK_DIR}"/drivers/interface/*/*/v*/include; do
  [ -d "${inc}" ] || continue
  vdir="$(dirname "${inc}")"
  vname="$(basename "${vdir}")"
  if [ ! -e "${inc}/${vname}" ]; then
    ln -sfn . "${inc}/${vname}"
  fi
  for h in "${inc}"/*.h; do
    [ -e "${h}" ] || continue
    ln -sfn "include/$(basename "${h}")" "${vdir}/$(basename "${h}")"
  done
done
log "build.sh --product-name ${PRODUCT}"
cd "${OH_WORK_DIR}"
strip_component() {
  local comp="$1"
  python3 - "${OH_WORK_DIR}" "${comp}" <<'PY'
import json, os, sys
root, comp = sys.argv[1], sys.argv[2]
removed = 0
for base in ("productdefine/common", "vendor"):
    base_dir = os.path.join(root, base)
    if not os.path.isdir(base_dir):
        continue
    for dp, dn, fn in os.walk(base_dir):
        for f in fn:
            if not f.endswith('.json'):
                continue
            p = os.path.join(dp, f)
            try:
                d = json.load(open(p, encoding='utf-8'))
            except Exception:
                continue
            subs = d.get('subsystems') if isinstance(d, dict) else None
            if not isinstance(subs, list):
                continue
            changed = False
            for sub in subs:
                comps = sub.get('components')
                if isinstance(comps, list):
                    keep = [c for c in comps if c.get('component') != comp]
                    if len(keep) != len(comps):
                        sub['components'] = keep
                        changed = True
                        removed += 1
            if changed:
                json.dump(d, open(p, 'w', encoding='utf-8'), indent=2, ensure_ascii=False)
                print("  patched " + os.path.relpath(p, root))
print("removed component '%s' from %d config entries" % (comp, removed))
PY
}

build_attempt=0
while :; do
  build_attempt=$((build_attempt+1))
  set +e
  ./build.sh --product-name "${PRODUCT}" --ccache=false -j"${JOBS}" \
    2>&1 | tee /tmp/oh-build.log
  build_rc=${PIPESTATUS[0]}
  set -e
  if [ "${build_rc}" -eq 0 ]; then
    break
  fi

  missing="$(grep -oE 'find component [A-Za-z0-9_.-]+ failed' /tmp/oh-build.log | head -1 | awk '{print $3}' || true)"
  if [ -z "${missing}" ] || [ "${build_attempt}" -ge 12 ]; then
    echo "===== build.sh 失败 rc=${build_rc}（attempt=${build_attempt}，missing='${missing}'）=====" >&2
    echo "===== error.log 尾部 =====" >&2
    tail -120 "${OH_WORK_DIR}/out/${PRODUCT}/error.log" 2>/dev/null >&2 || true
    echo "===== /tmp/oh-build.log 尾部 =====" >&2
    tail -60 /tmp/oh-build.log >&2 || true
    exit "${build_rc}"
  fi
  log "产品配置引用了不存在的组件 '${missing}'，剔除后重试（attempt=${build_attempt}）"
  strip_component "${missing}"
done

# ---------------------------------------------------------------- 6. 收产物
# 标准系统输出在 out/<device_name>/packages/phone/images（rk3568 产品 -> out/rk3568）；
# mini/small 系统的产物是 out/<board>/ 下的 *.bin，两者都兜住。
mkdir -p "${ARTIFACT_DIR}"
IMAGE_DIR=""

# product=ohos-sdk 时产物是 SDK 包，不是镜像
if [ "${PRODUCT}" = "ohos-sdk" ]; then
  SDK_OUT="$(ls -d "${OH_WORK_DIR}"/out/sdk/packages/ohos-sdk 2>/dev/null | head -1)"
  if [ -z "${SDK_OUT}" ]; then
    echo "FATAL: ohos-sdk 编译结束但没找到 out/sdk/packages/ohos-sdk" >&2
    ls -la "${OH_WORK_DIR}/out/sdk/packages" 2>/dev/null || true
    exit 1
  fi
  log "SDK 产物：${SDK_OUT}（$(du -sh "${SDK_OUT}" | cut -f1)）"
  ( cd "$(dirname "${SDK_OUT}")" && zip -0 -q -r "${ARTIFACT_DIR}/openharmony-ohos-sdk.zip" ohos-sdk )
  ls -lh "${ARTIFACT_DIR}"
  df -h /
  exit 0
fi

for d in "${OH_WORK_DIR}"/out/*/packages/phone/images; do
  [ -d "${d}" ] && IMAGE_DIR="${d}" && break
done

if [ -n "${IMAGE_DIR}" ] && ls "${IMAGE_DIR}"/*.img >/dev/null 2>&1; then
  log "输出目录：${IMAGE_DIR}"
  ls -lh "${IMAGE_DIR}" | sed -n '1,40p'
  ( cd "$(dirname "${IMAGE_DIR}")" && zip -0 -q -r "${ARTIFACT_DIR}/openharmony-${PRODUCT}-images.zip" images )
else
  log "没找到 packages/phone/images，改为收集 out 下的 *.bin"
  BIN_LIST="$(find "${OH_WORK_DIR}/out" -name '*.bin' -not -path '*/obj/*' -not -path '*/gen/*' 2>/dev/null | head -40)"
  if [ -z "${BIN_LIST}" ]; then
    echo "FATAL: 编译结束但 out 下既没有 .img 也没有 .bin" >&2
    ls -la "${OH_WORK_DIR}/out" 2>/dev/null || true
    tail -40 /tmp/oh-build.log >&2
    exit 1
  fi
  echo "${BIN_LIST}" | while read -r f; do ls -lh "$f"; done
  ( cd "${OH_WORK_DIR}/out" && echo "${BIN_LIST}" | sed "s#^${OH_WORK_DIR}/out/##" | zip -0 -q "${ARTIFACT_DIR}/openharmony-${PRODUCT}-images.zip" -@ )
fi
cp -f "${OH_WORK_DIR}/out/${PRODUCT}/build.log" "${ARTIFACT_DIR}/build.log" 2>/dev/null || true
log "产物："
ls -lh "${ARTIFACT_DIR}"
df -h /
