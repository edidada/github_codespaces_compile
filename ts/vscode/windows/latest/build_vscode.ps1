# VS Code (Code - OSS) — Windows x64 latest
#
# 仓库约定 windows 侧用 pwsh 脚本（不经过 tools/foundations/build_project.sh）。
# 上游 main 已迁移到 pnpm 12，Node 版本必须取自 .nvmrc，core-ci 会并行打三个 bundle
# 把 runner 内存打爆，因此直接跑单目标 vscode-win32-x64-min。

$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..\..\..')).Path
$work = Join-Path $env:RUNNER_TEMP 'vscode-build'
Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
New-Item -ItemType Directory -Force $work | Out-Null
Set-Location $work

Write-Host '== clone upstream =='
git clone --filter=blob:none --depth=1 https://github.com/microsoft/vscode.git src
Set-Location (Join-Path $work 'src')

$nodeVersion = (Get-Content .nvmrc -Raw).Trim().TrimStart('v')
Write-Host "Node required by .nvmrc: $nodeVersion"

Write-Host '== install node =='
$nodeDir = Join-Path $env:RUNNER_TEMP 'node'
Remove-Item -Recurse -Force $nodeDir -ErrorAction SilentlyContinue
$nodeZip = Join-Path $env:RUNNER_TEMP 'node.zip'
Invoke-WebRequest -Uri "https://nodejs.org/dist/v$nodeVersion/node-v$nodeVersion-win-x64.zip" -OutFile $nodeZip
Expand-Archive -Path $nodeZip -DestinationPath (Join-Path $env:RUNNER_TEMP 'node-extract') -Force
$extracted = Get-ChildItem (Join-Path $env:RUNNER_TEMP 'node-extract') -Directory | Select-Object -First 1
Move-Item $extracted.FullName $nodeDir
$env:PATH = "$nodeDir;$env:PATH"
node -v
npm -v

Write-Host '== install pnpm =='
npm install -g pnpm@12.16.0
pnpm -v

$env:npm_config_arch = 'x64'
$env:ELECTRON_SKIP_BINARY_DOWNLOAD = '1'
$env:PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD = '1'
$env:ONNXRUNTIME_NODE_INSTALL = 'skip'
$env:FOUNDRY_LOCAL_SKIP_INSTALL = '1'
$env:NODE_OPTIONS = '--max-old-space-size=8192'

# patchWin32DependenciesTask 会调用 signtool.exe 校验/剥离 Electron 依赖的 Authenticode 签名，
# 它只在 Windows SDK 目录里，默认不在 PATH 上。
Write-Host '== locate signtool =='
$signtool = Get-ChildItem 'C:\Program Files (x86)\Windows Kits\10\bin' -Recurse -Filter 'signtool.exe' -ErrorAction SilentlyContinue |
  Where-Object { $_.DirectoryName -match '\\x64$' } |
  Sort-Object FullName -Descending |
  Select-Object -First 1
if ($signtool) {
  $env:PATH = "$($signtool.DirectoryName);$env:PATH"
  Write-Host "signtool: $($signtool.FullName)"
} else {
  Write-Warning 'signtool.exe not found under Windows Kits; win32 packaging will likely fail'
}

Write-Host '== install build/ dependencies =='
pnpm --dir build install --frozen-lockfile
if ($LASTEXITCODE -ne 0) { throw 'build/ dependency install failed' }

Write-Host '== preinstall (patch v8 headers) =='
pnpm run preinstall
if ($LASTEXITCODE -ne 0) { throw 'preinstall failed' }

Write-Host '== install root dependencies =='
pnpm install --frozen-lockfile
if ($LASTEXITCODE -ne 0) { throw 'root dependency install failed' }

Write-Host '== prepare electron types =='
node build/npm/electronTypes.ts
if ($LASTEXITCODE -ne 0) { throw 'electron types preparation failed' }

Write-Host '== build win32 x64 client =='
pnpm run gulp vscode-win32-x64-min
if ($LASTEXITCODE -ne 0) { throw 'gulp vscode-win32-x64-min failed' }

$outDir = Join-Path $work 'VSCode-win32-x64'
if (-not (Test-Path $outDir)) { throw "expected $outDir not found" }
# Code - OSS 的主程序名带空格：`Code - OSS.exe`（发行版才是 Code.exe）
$exe = Get-ChildItem $outDir -Filter '*.exe' -File | Where-Object { $_.Name -like 'Code*.exe' } | Select-Object -First 1
if (-not $exe) {
  Get-ChildItem $outDir | Select-Object Name, Length | Format-Table | Out-String | Write-Host
  throw "no Code.exe/VSCode.exe inside $outDir"
}
Write-Host "launcher: $($exe.FullName)"

$artifactDir = Join-Path $repoRoot '_vscode_build\artifacts'
New-Item -ItemType Directory -Force $artifactDir | Out-Null
(Get-Content (Join-Path $work 'src\package.json') -Raw | ConvertFrom-Json).version | Set-Content (Join-Path $artifactDir 'VERSION.txt')
git rev-parse HEAD | Set-Content (Join-Path $artifactDir 'COMMIT.txt')

$zipPath = Join-Path $artifactDir 'VSCode-win32-x64.zip'
$sevenZip = 'C:\Program Files\7-Zip\7z.exe'
Set-Location $work
if (Test-Path $sevenZip) {
  & $sevenZip a -tzip -mx=1 $zipPath 'VSCode-win32-x64' | Out-Null
  if ($LASTEXITCODE -ne 0) { throw '7z packaging failed' }
} else {
  Compress-Archive -Path (Join-Path $work 'VSCode-win32-x64') -DestinationPath $zipPath -CompressionLevel Optimal
}

Get-ChildItem $artifactDir | Select-Object Name, @{n = 'MB'; e = { [math]::Round($_.Length / 1MB, 1) } } | Format-Table | Out-String | Write-Host
