# TeamTalk Windows 客户端（vki/TTWinClient master，VS2013/MFC 旧工程）
# 现代 VS2022（v143）重定向编译：自动把 v120/v120_xp 工程升级到 v143，
# 移除旧 mfcs120/MSVCR msvcrt 硬编码，并以 MSBuild 构建 Release|Win32。
# 依赖同级的 seishuchen/TTCppServer（提供 src/base/ImPdu*）。
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$Name = 'teamtalk-win-client'
$ClientUrl = 'https://github.com/vki/TTWinClient.git'
$ServerUrl = 'https://github.com/seishuchen/TTCppServer.git'
$WorkDir = Join-Path (Get-Location).Path '_teamtalk_win_client_build'
$LogDir = Join-Path $WorkDir 'logs'
$ArtDir = Join-Path $WorkDir 'artifacts'
$ClientDir = Join-Path $WorkDir 'TTWinClient'
$ServerDir = Join-Path $WorkDir 'ttcppserver'

if (Test-Path $WorkDir) { Remove-Item -Recurse -Force $WorkDir }
New-Item -ItemType Directory -Force -Path $LogDir, $ArtDir | Out-Null

function Write-Log([string]$Message) {
    $ts = (Get-Date).ToUniversalTime().ToString('HH:mm:ss')
    Write-Host "[$ts] $Message"
}

function Invoke-Native([string]$Step, [string]$FilePath, [string[]]$Arguments) {
    $log = Join-Path $LogDir "$Step.log"
    Write-Log "开始 $Step`: $FilePath $($Arguments -join ' ')"
    $start = Get-Date
    & $FilePath @Arguments *> $log
    $rc = $LASTEXITCODE
    if ($rc -ne 0) {
        Write-Host "---- $Step 失败（exit=$rc），日志末尾 ----"
        Get-Content -LiteralPath $log -Tail 260 | ForEach-Object { Write-Host $_ }
        throw "步骤 $Step 失败（exit=$rc）"
    }
    $sec = [int]((Get-Date) - $start).TotalSeconds
    Write-Log "PASS: $Step（${sec}s）"
}

Write-Host '==== 0. 宿主环境 ===='
Write-Host "OS: $([System.Environment]::OSVersion.VersionString)"
Write-Host "Arch: $env:PROCESSOR_ARCHITECTURE"
Write-Host "PowerShell: $($PSVersionTable.PSVersion)"
$gitVersion = (& git --version 2>&1 | Select-Object -First 1)
Write-Host "git: $gitVersion"
Write-Host "nproc: $env:NUMBER_OF_PROCESSORS"
Get-PSDrive C | Select-Object Name, @{n='UsedGB';e={[math]::Round($_.Used/1GB,1)}}, @{n='FreeGB';e={[math]::Round($_.Free/1GB,1)}} | Format-Table -AutoSize | Out-String | Write-Host

$msbuild = (Get-Command msbuild.exe -ErrorAction SilentlyContinue).Source
if (-not $msbuild) {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path $vswhere) {
        $msbuild = & $vswhere -latest -products * -requires Microsoft.Component.MSBuild -find 'MSBuild\**\Bin\MSBuild.exe' | Select-Object -First 1
    }
}
if (-not $msbuild) { throw '未找到 MSBuild.exe' }
Write-Host "msbuild: $msbuild"

Write-Host '==== 1. 取源码（TTWinClient master + TTCppServer master） ===='
& git config --global core.autocrlf false
& git config --global core.longpaths true
Invoke-Native 'clone-client' 'git' @('-c', 'core.autocrlf=false', 'clone', '--depth=1', '--single-branch', '--branch', 'master', $ClientUrl, $ClientDir)
Invoke-Native 'clone-server' 'git' @('-c', 'core.autocrlf=false', 'clone', '--depth=1', '--single-branch', '--branch', 'master', $ServerUrl, $ServerDir)

$commit = (& git -C $ClientDir rev-parse HEAD).Trim()
$shortCommit = (& git -C $ClientDir rev-parse --short HEAD).Trim()
$serverCommit = (& git -C $ServerDir rev-parse --short HEAD).Trim()
$version = "0.0.1-$shortCommit"
Write-Log "PASS: source ready version=$version commit=$shortCommit server=$serverCommit"

Write-Host '==== 2. 工程升级：v120/v120_xp -> v143，清理旧 MFC/MSVCR ===='
$patched = 0
$projects = Get-ChildItem -LiteralPath $ClientDir -Recurse -Filter '*.vcxproj'
foreach ($proj in $projects) {
    $text = [System.IO.File]::ReadAllText($proj.FullName)
    $new = [regex]::Replace($text, '<PlatformToolset>v120(?:_xp)?</PlatformToolset>', '<PlatformToolset>v143</PlatformToolset>')
    # 保留原工程的库顺序：MFC 库必须排在 CRT 之前（否则 DllMain 重复定义）。
    $new = [regex]::Replace($new, 'mfcs120ud\.lib', 'mfcs140ud.lib')
    $new = [regex]::Replace($new, 'mfcs120u\.lib', 'mfcs140u.lib')
    # 旧 Winsock/CRT API 在现代 SDK 中触发 C4996 错误（SDL 检查），统一加兼容宏。
    $prep = '_WINSOCK_DEPRECATED_NO_WARNINGS;_CRT_SECURE_NO_WARNINGS;_SCL_SECURE_NO_WARNINGS;'
    $new = [regex]::Replace($new, '<PreprocessorDefinitions>(?!_WINSOCK_DEPRECATED_NO_WARNINGS;)', "<PreprocessorDefinitions>$prep")
    if ($new -ne $text) {
        [System.IO.File]::WriteAllText($proj.FullName, $new, [System.Text.UTF8Encoding]::new($false))
        $patched++
    }
}
Write-Log "PASS: patched $patched .vcxproj files"

# VS2022 STL 不再经 <algorithm>/其它头间接引入标准库头（MSVC 19.4x 更严格）。
# 只对实际用到对应符号的源码按需补 include，插在 stdafx.h 之后以兼容预编译头。
$includeRules = @(
    @{ Header = 'stdexcept';  Pattern = 'std::(runtime_error|logic_error|out_of_range|invalid_argument)' },
    @{ Header = 'iterator';   Pattern = '(std::)?(back_inserter|inserter)\s*\(' },
    @{ Header = 'string';     Pattern = 'std::string' },
    @{ Header = 'vector';     Pattern = 'std::vector' },
    @{ Header = 'map';        Pattern = 'std::map' },
    @{ Header = 'list';       Pattern = 'std::list' },
    @{ Header = 'set';        Pattern = 'std::set' },
    @{ Header = 'deque';      Pattern = 'std::deque' },
    @{ Header = 'utility';    Pattern = 'std::(pair|make_pair|move|forward)\b' },
    @{ Header = 'memory';     Pattern = 'std::(shared_ptr|unique_ptr|weak_ptr|make_shared|make_unique)\b' },
    @{ Header = 'functional'; Pattern = 'std::(function|bind|placeholders)\b' },
    @{ Header = 'sstream';    Pattern = 'std::(stringstream|ostringstream|istringstream)\b' },
    @{ Header = 'algorithm';  Pattern = 'std::(sort|stable_sort|find_if|copy|transform|min_element|max_element|remove_if|unique|reverse|for_each|replace|count_if)\s*\(' },
    @{ Header = 'numeric';    Pattern = 'std::(accumulate|iota)\s*\(' }
)
$includePatched = 0
$sourceFiles = @()
foreach ($sub in @('include', 'src', 'core')) {
    $subPath = Join-Path $ClientDir $sub
    if (Test-Path -LiteralPath $subPath) {
        $sourceFiles += Get-ChildItem -LiteralPath $subPath -Recurse -Include '*.cpp', '*.h', '*.hpp' -File |
            Where-Object { $_.FullName -notmatch '\\DuiLib\\' }
    }
}
foreach ($sf in $sourceFiles) {
    $st = [System.IO.File]::ReadAllText($sf.FullName)
    $changed = $false
    foreach ($rule in $includeRules) {
        $hdr = $rule.Header
        if ($st -match ('#include\s*<' + [regex]::Escape($hdr) + '>')) { continue }
        if ($st -notmatch $rule.Pattern) { continue }
        $st2 = [regex]::Replace($st, '(#include\s+"[Ss]tdafx\.h"[^\r\n]*)', "`$1`r`n#include <$hdr>", 1)
        if ($st2 -eq $st) { $st2 = "#include <$hdr>`r`n" + $st }
        $st = $st2
        $changed = $true
        if ($sf.Name -eq 'LogicOperationManager.cpp' -and $hdr -eq 'stdexcept') {
            Write-Log 'PASS: added <stdexcept> to LogicOperationManager.cpp'
        }
        if ($sf.Name -eq 'SearchLayout.h' -and $hdr -eq 'string') {
            Write-Log 'PASS: added <string> to SearchLayout.h'
        }
    }
    if ($changed) {
        [System.IO.File]::WriteAllText($sf.FullName, $st, [System.Text.UTF8Encoding]::new($false))
        $includePatched++
    }
}
Write-Log "PASS: include compatibility patched $includePatched source files"

$sln = Join-Path $ClientDir 'solution\teamtalk.sln'
if (-not (Test-Path $sln)) { throw "未找到解决方案 $sln" }

Write-Host '==== 3. MSBuild Release|Win32（VS2022 v143） ===='
$msbuildArgs = @(
    $sln,
    '/p:Configuration=Release',
    '/p:Platform=Win32',
    '/p:PlatformToolset=v143',
    '/p:WindowsTargetPlatformVersion=10.0',
    '/m:4',
    '/verbosity:minimal'
)
Invoke-Native 'msbuild' $msbuild $msbuildArgs

$outDir = Join-Path $ClientDir 'bin\teamtalk\Release'
foreach ($f in @('teamtalk.exe', 'utility.dll', 'DuiLib.dll', 'TTLogic.dll', 'Modules.dll', 'httpclient.dll', 'sqlite3.dll')) {
    $p = Join-Path $outDir $f
    if (-not (Test-Path $p)) { throw "缺少编译产物 $p" }
}
$exe = Join-Path $outDir 'teamtalk.exe'
$exeSize = (Get-Item -LiteralPath $exe).Length
if ($exeSize -lt 100000) { throw "teamtalk.exe 体积异常：$exeSize" }
Write-Log "PASS: 编译产物齐全（teamtalk.exe=$exeSize bytes）"

Write-Host '==== 4. 冒烟：PE 导入表与依赖 DLL 检查 ===='
$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
$vsPath = & $vswhere -latest -products * -property installationPath | Select-Object -First 1
$dumpbin = $null
if ($vsPath) {
    $dumpbin = Get-ChildItem -LiteralPath (Join-Path $vsPath 'VC\Tools\MSVC') -Recurse -Filter 'dumpbin.exe' -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -match 'Hostx64\\x86\\dumpbin\.exe$' } | Select-Object -First 1 -ExpandProperty FullName
}
if (-not $dumpbin) { throw '未找到 dumpbin.exe' }
Invoke-Native 'dumpbin-teamtalk' $dumpbin @('/dependents', $exe)
$depsText = Get-Content -LiteralPath (Join-Path $LogDir 'dumpbin-teamtalk.log') -Raw
foreach ($dll in @('utility.dll', 'DuiLib.dll', 'TTLogic.dll', 'Modules.dll', 'mfc140u.dll')) {
    if ($depsText -notmatch [regex]::Escape($dll)) { throw "teamtalk.exe 导入表缺少 $dll" }
}
foreach ($f in @('teamtalk.exe', 'utility.dll', 'DuiLib.dll', 'TTLogic.dll', 'Modules.dll', 'GifSmiley.dll', 'httpclient.dll')) {
    $p = Join-Path $outDir $f
    if (Test-Path $p) {
        $bytes = [System.IO.File]::ReadAllBytes($p)
        if ($bytes.Length -lt 2 -or $bytes[0] -ne 0x4D -or $bytes[1] -ne 0x5A) { throw "$f 不是 PE 文件" }
    }
}
Write-Log 'PASS: PE 导入表包含 utility/DuiLib/TTLogic/Modules/mfc140u，产物均为 PE 文件'

Write-Host '==== 5. 打包产物 ===='
$pkgName = "$Name-$version-win32"
$pkgDir = Join-Path $WorkDir 'pkg'
$pkgRoot = Join-Path $pkgDir $pkgName
if (Test-Path $pkgDir) { Remove-Item -Recurse -Force $pkgDir }
New-Item -ItemType Directory -Force -Path $pkgRoot | Out-Null

Get-ChildItem -LiteralPath $outDir -File | Copy-Item -Destination $pkgRoot -Force
# 带上 UI 资源与配置
$binRoot = Join-Path $ClientDir 'bin\teamtalk'
foreach ($item in @('data', 'gui', 'stringtable.ini')) {
    $src = Join-Path $binRoot $item
    if (Test-Path $src) { Copy-Item -LiteralPath $src -Destination $pkgRoot -Recurse -Force }
}
# 带上现代 MFC/VC 运行时（若系统存在）
foreach ($dll in @('mfc140u.dll', 'msvcp140.dll', 'vcruntime140.dll', 'vcruntime140_1.dll', 'concrt140.dll')) {
    $sys = Join-Path $env:WINDIR "System32\$dll"
    if ((Test-Path $sys) -and -not (Test-Path (Join-Path $pkgRoot $dll))) {
        Copy-Item -LiteralPath $sys -Destination $pkgRoot -Force
    }
}
Copy-Item -LiteralPath (Join-Path $ClientDir 'README.md') -Destination (Join-Path $pkgRoot 'README.md') -Force
Set-Content -LiteralPath (Join-Path $pkgRoot 'VERSION.txt') -Value $version -Encoding ascii

$zipPath = Join-Path $ArtDir "$pkgName.zip"
Compress-Archive -Path $pkgRoot -DestinationPath $zipPath -CompressionLevel Optimal -Force
Invoke-Native 'archive-client-source' 'git' @('-C', $ClientDir, 'archive', '--format=zip', "--prefix=TTWinClient-$version/", 'HEAD', "-o$(Join-Path $ArtDir "$Name-$version-source-client.zip")")
Invoke-Native 'archive-server-source' 'git' @('-C', $ServerDir, 'archive', '--format=zip', "--prefix=TTCppServer-$serverCommit/", 'HEAD', "-o$(Join-Path $ArtDir "$Name-$version-source-ttcppserver.zip")")

Copy-Item -LiteralPath (Join-Path $LogDir 'msbuild.log') -Destination (Join-Path $ArtDir 'build.log') -Force
Copy-Item -LiteralPath (Join-Path $LogDir 'dumpbin-teamtalk.log') -Destination (Join-Path $ArtDir 'dumpbin-teamtalk.log') -Force
@"
==== build environment ====
OS: $([System.Environment]::OSVersion.VersionString)
msbuild: $msbuild
version: $version
commit: $commit
server_commit: $serverCommit
project_toolset: v143 (upgraded from v120/v120_xp)
==== dumpbin /dependents teamtalk.exe ====
$depsText
==== package files ====
$((Get-ChildItem -LiteralPath $pkgRoot -Recurse -File | ForEach-Object { $_.FullName.Substring($pkgRoot.Length + 1) }) -join "`n")
"@ | Set-Content -LiteralPath (Join-Path $ArtDir 'BUILD_SMOKE.log') -Encoding utf8

Set-Content -LiteralPath (Join-Path $ArtDir 'VERSION.txt') -Value $version -Encoding ascii
Set-Content -LiteralPath (Join-Path $ArtDir 'COMMIT.txt') -Value $commit -Encoding ascii
@"
project=vki/TTWinClient (TeamTalk Windows Client)
repo=$ClientUrl
ref=master
version=$version
commit=$commit
short_commit=$shortCommit
server_repo=$ServerUrl
server_commit=$serverCommit
built=$((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))
msbuild=$msbuild
toolset=v143
artifact=$pkgName.zip
checks=vcxproj-retarget-v143,msbuild-release-win32,pe-dependents,package-resources
"@ | Set-Content -LiteralPath (Join-Path $ArtDir 'BUILD-INFO.txt') -Encoding utf8

Write-Host '==== 6. 产物校验 ===='
if ((Get-Item -LiteralPath $zipPath).Length -lt 100000) { throw '发布包体积异常' }
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
try {
    Write-Host "zip entries: $($archive.Entries.Count)"
    $archive.Entries | Select-Object -First 30 | ForEach-Object { Write-Host "  $($_.FullName)" }
} finally {
    $archive.Dispose()
}
$sums = Get-ChildItem -LiteralPath $ArtDir -File | Where-Object { $_.Name -ne 'sha256sums.txt' } |
    Sort-Object Name | ForEach-Object { "$((Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLower())  $($_.Name)" }
Set-Content -LiteralPath (Join-Path $ArtDir 'sha256sums.txt') -Value $sums -Encoding ascii
Write-Host ($sums -join "`n")
Get-ChildItem -LiteralPath $ArtDir -File | ForEach-Object { Write-Host ("  {0}  {1:N0} bytes" -f $_.Name, $_.Length) }
Write-Log "PASS: TeamTalk Win Client 构建打包完成（version=$version commit=$shortCommit）"
