$ErrorActionPreference = 'Stop'

$Version = 'v1.5.0'
$WorkDir = Join-Path (Get-Location) '_v2ray_plugin_build'
$LogDir = Join-Path $WorkDir 'logs'
$ArtDir = Join-Path $WorkDir 'artifacts'
$SrcDir = Join-Path $WorkDir 'v2ray-plugin'

if (Test-Path $WorkDir) {
    Remove-Item -Recurse -Force $WorkDir
}
New-Item -ItemType Directory -Force -Path $LogDir, $ArtDir | Out-Null

Write-Host '==== 0. Host environment ===='
Write-Host ([System.Environment]::OSVersion.VersionString)
if (-not (Get-Command go -ErrorAction SilentlyContinue)) {
    throw 'go not found'
}
& go version
if ($LASTEXITCODE -ne 0) { throw 'go version failed' }

Write-Host "==== 1. Fetch source ${Version} ===="
& git -c core.autocrlf=false clone --quiet --depth=1 --branch $Version `
    https://github.com/shadowsocks/v2ray-plugin.git $SrcDir
if ($LASTEXITCODE -ne 0) { throw 'git clone failed' }
Set-Location $SrcDir
$commit = (& git rev-parse --short HEAD).Trim()
$tag = (& git describe --tags --exact-match).Trim()
Write-Host "PASS: source ready commit=$commit tag=$tag"

Write-Host '==== 2. Native Windows build (no cross compile) ===='
Remove-Item Env:GOOS -ErrorAction SilentlyContinue
Remove-Item Env:GOARCH -ErrorAction SilentlyContinue
$hostOs = (& go env GOOS).Trim()
$hostArch = (& go env GOARCH).Trim()
if ($hostOs -ne 'windows') {
    throw "expected windows host, got $hostOs"
}
$binary = "v2ray-plugin_windows_${hostArch}.exe"
$out = Join-Path $ArtDir $binary
$log = Join-Path $LogDir "go-build-${binary}.log"

$env:CGO_ENABLED = '0'
& go build -v -ldflags "-X main.VERSION=$Version -s -w -buildid=" -o $out . *> $log
if ($LASTEXITCODE -ne 0) {
    Get-Content $log -Tail 120
    throw "go build failed for $binary"
}
if (-not (Test-Path $out) -or (Get-Item $out).Length -eq 0) {
    throw "empty output $binary"
}

$stream = [System.IO.File]::OpenRead($out)
try {
    $hdr = New-Object byte[] 2
    [void]$stream.Read($hdr, 0, 2)
} finally {
    $stream.Close()
}
if ($hdr[0] -ne [byte]0x4D -or $hdr[1] -ne [byte]0x5A) {
    throw "$binary is not a PE executable"
}

$meta = (& go version -m $out | Out-String)
$meta | Set-Content -Encoding utf8 (Join-Path $LogDir "version-windows-${hostArch}.txt")
Write-Host $meta
if ($meta -notmatch 'GOOS=windows') { throw 'GOOS check failed' }
if ($meta -notmatch "GOARCH=${hostArch}") { throw 'GOARCH check failed' }
if ($meta -notmatch 'main\.VERSION=v1\.5\.0') { throw 'VERSION check failed' }
Write-Host "PASS: $binary $((Get-Item $out).Length) bytes"

Write-Host '==== 3. Package artifacts ===='
Set-Location $ArtDir
$archive = "v2ray-plugin-windows-${hostArch}-${Version}.tar.gz"
& tar -czf $archive $binary
if ($LASTEXITCODE -ne 0) { throw 'tar failed' }

function Get-Sha1Hex([string]$Path) {
    return (Get-FileHash -Algorithm SHA1 -LiteralPath $Path).Hash.ToLower()
}

$lines = @(
    "$(Get-Sha1Hex (Join-Path $ArtDir $archive))  $archive",
    "$(Get-Sha1Hex (Join-Path $ArtDir $binary))  $binary"
)
Set-Content -Encoding ascii -LiteralPath (Join-Path $ArtDir 'SHA1SUMS') -Value $lines
@(
    'project=shadowsocks/v2ray-plugin',
    "version=$Version",
    "commit=$commit",
    "go=$(& go version)",
    "native=windows/${hostArch}"
) | Set-Content -Encoding utf8 (Join-Path $ArtDir 'build-info.txt')

Get-ChildItem -Force | Format-Table Name, Length
Get-Content (Join-Path $ArtDir 'SHA1SUMS')
Write-Host "PASS: v2ray-plugin native windows/${hostArch} build complete"