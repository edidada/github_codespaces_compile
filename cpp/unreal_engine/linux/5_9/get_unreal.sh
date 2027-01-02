#!/usr/bin/env bash
# Unreal Engine 5.9 最小可验证构建（BlankProgram，运行输出 Hello World）。
#
# 不运行完整 Setup.sh / 全量 GitDependencies，而是：
#   1) blobless + sparse 浅克隆 EpicGames/UnrealEngine 指定分支；
#   2) 生成宿主专用的 .gitdepsignore 白名单，只下载构建 BlankProgram 需要的
#      二进制依赖（Oodle / TBB / zlib / BLAKE3 / allocator / .NET 运行时 / UBA 等）；
#   3) 用 .NET 10 SDK 发布 UnrealBuildTool；
#   4) 直接调用 UBT 构建 BlankProgram Development 并运行验证 Hello World。
#
# 工作目录放在 RUNNER_TEMP / /tmp 下的短路径，避免 Windows 260 字符路径限制；
# 产物写到仓库根下的 _unreal_engine_build/artifacts/。
set -euo pipefail

UE_VERSION="5.9"
UE_GIT_BRANCH="${UE_GIT_BRANCH:-${UE_VERSION}}"
UE_REPO_URL="https://github.com/EpicGames/UnrealEngine.git"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../../.." && pwd)"
ARTIFACT_DIR="${REPO_ROOT}/_unreal_engine_build/artifacts"

UNAME_S="$(uname -s)"
UNAME_M="$(uname -m)"
case "${UNAME_S}" in
    Linux)
        [ "${UNAME_M}" = "x86_64" ] || { echo "FATAL: Linux 构建只支持 x86_64，当前 ${UNAME_M}" >&2; exit 1; }
        HOST_OS="linux"
        HOST_ARCH="x86_64"
        UE_PLATFORM="Linux"
        DOTNET_RID="linux-x64"
        DOTNET_EXE=""
        GITDEPS_DIR="linux-x64"
        GITDEPS_BIN="Engine/Binaries/DotNET/GitDependencies/${GITDEPS_DIR}/GitDependencies"
        OODLE_LIB_DIR="Linux"
        TBB_LIB_DIR="Unix/x86_64-unknown-linux-gnu"
        UBA_DIR="Engine/Binaries/Linux/UnrealBuildAccelerator"
        ;;
    Darwin)
        HOST_OS="macos"
        UE_PLATFORM="Mac"
        DOTNET_EXE=""
        case "${UNAME_M}" in
            arm64)
                HOST_ARCH="arm64"
                DOTNET_RID="mac-arm64"
                GITDEPS_DIR="osx-arm64"
                ;;
            x86_64)
                HOST_ARCH="x86_64"
                DOTNET_RID="mac-x64"
                GITDEPS_DIR="osx-x64"
                ;;
            *)
                echo "FATAL: 不支持的 macOS 架构 ${UNAME_M}" >&2
                exit 1
                ;;
        esac
        GITDEPS_BIN="Engine/Binaries/DotNET/GitDependencies/${GITDEPS_DIR}/GitDependencies"
        OODLE_LIB_DIR="Mac"
        TBB_LIB_DIR="Mac"
        UBA_DIR="Engine/Binaries/Mac/UnrealBuildAccelerator"
        ;;
    MINGW*|MSYS*|CYGWIN*)
        [ "${UNAME_M}" = "x86_64" ] || { echo "FATAL: Windows 构建只支持 x86_64，当前 ${UNAME_M}" >&2; exit 1; }
        HOST_OS="windows"
        HOST_ARCH="x86_64"
        UE_PLATFORM="Win64"
        DOTNET_RID="win-x64"
        DOTNET_EXE=".exe"
        GITDEPS_DIR="win-x64"
        GITDEPS_BIN="Engine/Binaries/DotNET/GitDependencies/${GITDEPS_DIR}/GitDependencies.exe"
        OODLE_LIB_DIR="Win64"
        TBB_LIB_DIR="VS2015/x64"
        UBA_DIR="Engine/Binaries/Win64/UnrealBuildAccelerator/x64"
        ;;
    *)
        echo "FATAL: 不支持的宿主系统 ${UNAME_S}" >&2
        exit 1
        ;;
esac

TMP_BASE="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
if command -v cygpath >/dev/null 2>&1; then
    TMP_BASE="$(cygpath -u "${TMP_BASE}")"
fi
WORK_ROOT="${UE_WORK_DIR:-${TMP_BASE%/}/ue-${UE_VERSION//./_}-build}"
SRC_DIR="${WORK_ROOT}/u"

echo "==== Unreal Engine ${UE_VERSION} BlankProgram 构建参数 ===="
echo "UE_VERSION      = ${UE_VERSION}"
echo "UE_GIT_BRANCH   = ${UE_GIT_BRANCH}"
echo "HOST            = ${HOST_OS}-${HOST_ARCH}"
echo "UE_PLATFORM     = ${UE_PLATFORM}"
echo "DOTNET_RID      = ${DOTNET_RID}"
echo "WORK_ROOT       = ${WORK_ROOT}"
echo "SRC_DIR         = ${SRC_DIR}"
echo "ARTIFACT_DIR    = ${ARTIFACT_DIR}"

for c in git dotnet; do
    command -v "${c}" >/dev/null 2>&1 || { echo "FATAL: 缺少命令 ${c}" >&2; exit 1; }
done

if [ "${HOST_OS}" = "windows" ]; then
    git config --global core.autocrlf false
    git config --global core.longpaths true
fi

echo "==== 0. 准备干净工作目录 ===="
rm -rf "${WORK_ROOT}"
mkdir -p "${WORK_ROOT}" "${ARTIFACT_DIR}"
rm -rf "${ARTIFACT_DIR:?}"/*

echo "==== 1. 克隆 UnrealEngine ${UE_GIT_BRANCH}（blobless + sparse）===="
# EpicGames/UnrealEngine 为私有仓库，需要 COMPILER_PAT 具备访问权限；
# UE_TOKEN 优先，其次回退到 GH_TOKEN。token 只通过 http.extraHeader 传递，不写进 URL。
CLONE_TOKEN="${UE_TOKEN:-${GH_TOKEN:-}}"
if [ -n "${CLONE_TOKEN}" ]; then
    AUTH_B64="$(printf 'x-access-token:%s' "${CLONE_TOKEN}" | base64 | tr -d '\r\n')"
    GIT_TERMINAL_PROMPT=0 git -c core.autocrlf=false \
        -c http.https://github.com/.extraheader="AUTHORIZATION: basic ${AUTH_B64}" \
        clone --filter=blob:none --depth=1 --single-branch \
        --branch "${UE_GIT_BRANCH}" --no-checkout "${UE_REPO_URL}" "${SRC_DIR}"
else
    GIT_TERMINAL_PROMPT=0 git -c core.autocrlf=false clone \
        --filter=blob:none --depth=1 --single-branch \
        --branch "${UE_GIT_BRANCH}" --no-checkout "${UE_REPO_URL}" "${SRC_DIR}"
fi

cd "${SRC_DIR}"
if [ -n "${CLONE_TOKEN:-}" ]; then
    # promisor lazy fetch（read-tree/稀疏检出）要在本地仓库里继续带认证
    git config --local http.https://github.com/.extraheader "AUTHORIZATION: basic ${AUTH_B64}"
fi
git config core.sparseCheckout true
git config core.sparseCheckoutCone false
cat > .git/info/sparse-checkout <<'SPARSE'
/Engine/Build/BatchFiles/
/Engine/Build/Build.version
/Engine/Build/Linux/
/Engine/Build/Mac/
/Engine/Build/Windows/
/Engine/Config/
/Engine/Source/Programs/UnrealBuildTool/
/Engine/Source/Programs/Shared/
/Engine/Source/Programs/BlankProgram/
/Engine/Binaries/DotNET/GitDependencies/
/Engine/Source/Runtime/Core/
/Engine/Source/Runtime/CoreUObject/Public/
/Engine/Source/Runtime/Projects/
/Engine/Source/Runtime/Json/
/Engine/Source/Runtime/Launch/
/Engine/Source/Runtime/TraceLog/
/Engine/Source/Runtime/BuildSettings/
/Engine/Source/Runtime/AutoRTFM/
/Engine/Source/Runtime/OodleDataCompression/
/Engine/Source/Runtime/RapidJSON/
/Engine/Source/Runtime/Unix/
/Engine/Source/Runtime/Linux/
/Engine/Source/Runtime/Apple/
/Engine/Source/Runtime/Experimental/Chaos/Chaos.Build.cs
/Engine/Source/ThirdParty/
/Engine/Source/Developer/
/Engine/Source/Editor/
/Engine/Source/*.Target.cs
/Engine/Source/**/*.Build.cs
/Engine/Source/**/*.build.cs
/Engine/Source/Runtime/CorePreciseFP/
/Directory.Build.*
/Engine/Build/Commit.gitdeps.xml
SPARSE
git read-tree -mu HEAD
UE_COMMIT="$(git rev-parse HEAD)"
echo "UE_COMMIT=${UE_COMMIT}"

echo "==== 2. 生成宿主专用 .gitdepsignore ===="
cat > .gitdepsignore <<'EOF'
# 仅下载构建 BlankProgram 所需的宿主二进制依赖（默认全部排除，! 表示包含）
*
!/Directory.Build.props
!/Directory.Build.targets
!/Directory.Packages.props
!/Engine/Source/Programs/Shared/**
!/Engine/Source/Programs/UnrealBuildTool/**
!/Engine/Source/Programs/UnrealBuildAccelerator/**
!/Engine/Source/Programs/BlankProgram/Resources/**
!/Engine/Source/Runtime/AutoRTFM/**
!/Engine/Source/Runtime/TraceLog/**
!/Engine/Source/Runtime/Launch/Resources/**
!/Engine/Source/Runtime/OodleDataCompression/Sdks/2.9.16/include/**
!/Engine/Source/ThirdParty/BLAKE3/**
!/Engine/Source/ThirdParty/GuidelinesSupportLibrary/**
!/Engine/Source/ThirdParty/xxhash/**
!/Engine/Source/ThirdParty/mimalloc/**
EOF

{
    echo "!/Engine/Source/Runtime/OodleDataCompression/Sdks/2.9.16/lib/${OODLE_LIB_DIR}/**"
    echo "!/Engine/Source/ThirdParty/Intel/TBB/Deploy/oneTBB-2022.3.0/${TBB_LIB_DIR}/**"
    echo "!/Engine/Binaries/ThirdParty/DotNet/10.0/${DOTNET_RID}/dotnet${DOTNET_EXE}"
    echo "!/Engine/Binaries/ThirdParty/DotNet/10.0/${DOTNET_RID}/host/fxr/**"
    echo "!/Engine/Binaries/ThirdParty/DotNet/10.0/${DOTNET_RID}/shared/Microsoft.NETCore.App/**"
    case "${HOST_OS}" in
        windows)
            echo "!/Engine/Source/ThirdParty/zlib/1.3/lib/Win64/**"
            echo "!/Engine/Source/ThirdParty/Intel/VTune/VTune-2023/lib/Win64/**"
            echo "!/Engine/Source/ThirdParty/libpas/x64/**"
            echo "!/Engine/Source/ThirdParty/Detours/Windows/x64-windows-static-md/**"
            echo "!/Engine/Source/ThirdParty/ConcurrencyVisualizer/Lib/x64/**"
            echo "!/Engine/Source/ThirdParty/SuperLuminal/Lib/x64/**"
            echo "!/Engine/Source/ThirdParty/VSPerfExternalProfiler/Lib/x64/**"
            echo "!/Engine/Binaries/ThirdParty/DbgHelp/**"
            echo "!/Engine/Source/ThirdParty/Windows/PIX/Lib/x64/**"
            echo "!/Engine/Source/ThirdParty/Windows/DirectX/Lib/x64/**"
            echo "!/Engine/Source/ThirdParty/Windows/DirectXLegacy/Lib/x64/**"
            echo "!/Engine/Binaries/Win64/UnrealBuildAccelerator/x64/**"
            echo "/Engine/Binaries/Win64/UnrealBuildAccelerator/x64/*.pdb"
            echo "!/Engine/Build/Windows/**"
            ;;
        linux)
            echo "!/Engine/Source/ThirdParty/zlib/1.3/lib/Unix/x86_64-unknown-linux-gnu/**"
            echo "!/Engine/Source/ThirdParty/jemalloc/lib/Unix/x86_64-unknown-linux-gnu/**"
            echo "!/Engine/Binaries/Linux/UnrealBuildAccelerator/**"
            echo "/Engine/Binaries/Linux/UnrealBuildAccelerator/*.debug"
            echo "/Engine/Binaries/Linux/UnrealBuildAccelerator/*.sym"
            ;;
        macos)
            echo "!/Engine/Source/ThirdParty/zlib/1.3/lib/Mac/**"
            echo "!/Engine/Source/ThirdParty/PLCrashReporter/lib/lib-Xcode-16.2/Mac/**"
            echo "!/Engine/Binaries/Mac/UnrealBuildAccelerator/**"
            echo "/Engine/Binaries/Mac/UnrealBuildAccelerator/UbaVisualizer.app/**"
            ;;
    esac
} >> .gitdepsignore

echo "==== 2.1 执行 GitDependencies 下载宿主依赖 ===="
chmod +x "./${GITDEPS_BIN}" 2>/dev/null || true
"./${GITDEPS_BIN}" -force -threads=8

DOTNET_RUNTIME="Engine/Binaries/ThirdParty/DotNet/10.0/${DOTNET_RID}/dotnet${DOTNET_EXE}"
[ -f "${DOTNET_RUNTIME}" ] || { echo "FATAL: 缺少内置 .NET 运行时 ${DOTNET_RUNTIME}" >&2; exit 1; }
[ -d "${UBA_DIR}" ] || { echo "FATAL: 缺少 UBA 目录 ${UBA_DIR}" >&2; exit 1; }

if [ "${HOST_OS}" != "windows" ]; then
    chmod +x "./${GITDEPS_BIN}" "${DOTNET_RUNTIME}"
    for f in "${UBA_DIR}"/*; do
        [ -f "${f}" ] && chmod +x "${f}" 2>/dev/null || true
    done
fi

if [ "${HOST_OS}" = "linux" ]; then
    # .NET 在 Unix 上按 C++ 规则解析 ProcessStartInfo.Arguments，不识别单引号；
    # UBT 的 LinuxCommon.Which 用 `-c 'which ...'` 会被拆成参数 `'which`，
    # /bin/sh 报引号未闭合并返回 null。改成双引号后可正常定位系统工具链。
    LINUX_COMMON="Engine/Source/Programs/UnrealBuildTool/Platform/Linux/LinuxCommon.cs"
    [ -f "${LINUX_COMMON}" ] || { echo "FATAL: 缺少 ${LINUX_COMMON}" >&2; exit 1; }
    python3 - "${LINUX_COMMON}" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
old = r'''System.String.Format("-c 'which {0}'", name)'''
new = r'''System.String.Format("-c \"which {0}\"", name)'''
if old not in text:
    raise SystemExit("FATAL: LinuxCommon.Which pattern not found")
path.write_text(text.replace(old, new), encoding="utf-8")
PY
    grep -n 'which {0}' "${LINUX_COMMON}"

    # Ubuntu 24.04 的 glibc 2.39 在 _GNU_SOURCE 下把 SIGSTKSZ 定义为
    # sysconf(_SC_SIGSTKSZ)，无法用在 UE 的 enum 常量表达式里；官方 UE Linux SDK
    # 使用 glibc 2.28（SIGSTKSZ=8192），这里恢复相同的静态常量值。
    UNIX_RUNNABLE_THREAD="Engine/Source/Runtime/Core/Public/Unix/UnixPlatformRunnableThread.h"
    [ -f "${UNIX_RUNNABLE_THREAD}" ] || { echo "FATAL: 缺少 ${UNIX_RUNNABLE_THREAD}" >&2; exit 1; }
    python3 - "${UNIX_RUNNABLE_THREAD}" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
replacements = [
    ("CrashHandlerStackSize = SIGSTKSZ + 192 * 1024", "CrashHandlerStackSize = 8192 + 192 * 1024"),
    ("CrashHandlerStackSizeMin = SIGSTKSZ + 8 * 1024", "CrashHandlerStackSizeMin = 8192 + 8 * 1024"),
]
for old, new in replacements:
    if old not in text:
        raise SystemExit(f"FATAL: UnixPlatformRunnableThread.h pattern not found: {old}")
    text = text.replace(old, new)
path.write_text(text, encoding="utf-8")
PY
    grep -n 'CrashHandlerStackSize' "${UNIX_RUNNABLE_THREAD}"
fi

echo "==== 3. 发布 UnrealBuildTool ===="
dotnet --version
dotnet publish "Engine/Source/Programs/UnrealBuildTool/UnrealBuildTool.csproj" \
    -c Development \
    -o "Engine/Binaries/DotNET/UnrealBuildTool" \
    -p:UseSharedCompilation=false
[ -f "Engine/Binaries/DotNET/UnrealBuildTool/UnrealBuildTool.dll" ] || {
    echo "FATAL: UnrealBuildTool 发布失败" >&2
    exit 1
}

echo "==== 4. 构建 BlankProgram（${UE_PLATFORM} Development）===="
UBT_ARGS=(BlankProgram "${UE_PLATFORM}" Development -NoUBA)
if [ "${HOST_OS}" = "linux" ]; then
    export UE_LINUX_USE_LIBCXX=0
    # UBT 会按 Engine/Config/Linux/Linux_SDK.json 校验 Linux SDK 版本，
    # 并在引擎树内查找 SDK；这里建立只含版本标记与系统 clang 链接的虚拟
    # in-tree SDK 目录，再配合 -ForceUseSystemCompiler 让工具链使用系统 clang-20。
    LINUX_SDK_VERSION="$(sed -n 's/.*"MainVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' Engine/Config/Linux/Linux_SDK.json | head -n 1)"
    [ -n "${LINUX_SDK_VERSION}" ] || { echo "FATAL: 无法读取 Linux_SDK.json MainVersion" >&2; exit 1; }
    LINUX_SDK_ROOT="$(pwd)/Engine/Extras/ThirdPartyNotUE/SDKs/HostLinux/Linux_x64/${LINUX_SDK_VERSION}"
    LINUX_SDK_ARCH_DIR="${LINUX_SDK_ROOT}/x86_64-unknown-linux-gnu"
    mkdir -p "${LINUX_SDK_ARCH_DIR}/bin"
    printf '%s\n' "${LINUX_SDK_VERSION}" > "${LINUX_SDK_ROOT}/ToolchainVersion.txt"
    ln -sf "$(command -v clang++)" "${LINUX_SDK_ARCH_DIR}/bin/clang++"
    ln -sf "$(command -v clang)" "${LINUX_SDK_ARCH_DIR}/bin/clang"
    ln -sf "$(command -v llvm-ar)" "${LINUX_SDK_ARCH_DIR}/bin/llvm-ar"
    ln -sf "$(command -v llvm-objcopy)" "${LINUX_SDK_ARCH_DIR}/bin/llvm-objcopy"
    unset LINUX_MULTIARCH_ROOT || true
    echo "LINUX_SDK_VERSION = ${LINUX_SDK_VERSION}"
    echo "LINUX_SDK_ROOT    = ${LINUX_SDK_ROOT}"
    UBT_ARGS+=(-ForceUseSystemCompiler -NoDumpSyms)
fi
dotnet "Engine/Binaries/DotNET/UnrealBuildTool/UnrealBuildTool.dll" "${UBT_ARGS[@]}"

if [ "${HOST_OS}" = "windows" ]; then
    BIN_REL="Engine/Binaries/Win64/BlankProgram.exe"
elif [ "${HOST_OS}" = "linux" ]; then
    BIN_REL="Engine/Binaries/Linux/BlankProgram"
else
    BIN_REL="Engine/Binaries/Mac/BlankProgram"
fi
[ -f "${BIN_REL}" ] || { echo "FATAL: 没有生成 ${BIN_REL}" >&2; exit 1; }

echo "==== 5. 运行验证 BlankProgram ===="
set +e
RUN_OUTPUT="$("${BIN_REL}" 2>&1)"
RUN_STATUS=$?
set -e
printf '%s\n' "${RUN_OUTPUT}"
if [ "${RUN_STATUS}" -ne 0 ]; then
    echo "FATAL: BlankProgram 退出码 ${RUN_STATUS}" >&2
    exit 1
fi
if ! printf '%s\n' "${RUN_OUTPUT}" | grep -q 'Hello World'; then
    echo "FATAL: BlankProgram 输出中没有 Hello World" >&2
    exit 1
fi

echo "==== 6. 收集产物 ===="
cp -a "${BIN_REL}" "${ARTIFACT_DIR}/"
case "${HOST_OS}" in
    windows)
        for f in Engine/Binaries/Win64/*.dll; do
            [ -e "${f}" ] && cp "${f}" "${ARTIFACT_DIR}/"
        done
        ;;
    linux)
        for f in Engine/Binaries/Linux/*.so*; do
            [ -e "${f}" ] && cp -a "${f}" "${ARTIFACT_DIR}/"
        done
        ;;
    macos)
        for f in Engine/Binaries/Mac/*.dylib; do
            [ -e "${f}" ] && cp -a "${f}" "${ARTIFACT_DIR}/"
        done
        ;;
esac

{
    echo "project=EpicGames/UnrealEngine"
    echo "version=${UE_VERSION}"
    echo "branch=${UE_GIT_BRANCH}"
    echo "commit=${UE_COMMIT}"
    echo "target=BlankProgram"
    echo "configuration=Development"
    echo "platform=${UE_PLATFORM}"
    echo "host_os=${HOST_OS}"
    echo "host_arch=${HOST_ARCH}"
    echo "dotnet=$(dotnet --version 2>/dev/null | head -n 1)"
    echo "binary=${BIN_REL}"
    echo "verified_output=Hello World"
} > "${ARTIFACT_DIR}/BUILD_INFO.txt"

echo "==== 产物清单 ===="
ls -lh "${ARTIFACT_DIR}"
echo "PASS: Unreal Engine ${UE_VERSION} BlankProgram (${HOST_OS}-${HOST_ARCH})"
