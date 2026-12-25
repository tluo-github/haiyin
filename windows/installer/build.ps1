# 打海印 Windows 安装包：dotnet publish（x64 自带运行时）→ Inno Setup 编译 → 生成 SHA256SUMS.txt（发 Release 时一起上传）。
# 用法：pwsh windows/installer/build.ps1 [-OutputDir <目录>] [-Version 1.6.0]
# 默认输出到「文档\安装包\海印\<版本>\」。
param(
    [string]$OutputDir,
    [string]$Version
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent

if (-not $Version) {
    $Version = ([xml](Get-Content (Join-Path $root 'Directory.Build.props'))).Project.PropertyGroup.Version | Select-Object -First 1
}
if (-not $OutputDir) {
    $OutputDir = Join-Path ([Environment]::GetFolderPath('MyDocuments')) "安装包\海印\$Version"
}

$dotnetRoot = Join-Path $env:LOCALAPPDATA 'Microsoft\dotnet'
if (-not (Get-Command dotnet -ErrorAction SilentlyContinue) -and (Test-Path $dotnetRoot)) {
    $env:PATH = "$dotnetRoot;$env:PATH"; $env:DOTNET_ROOT = $dotnetRoot
}

$iscc = @(
    (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),
    (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
    (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe')
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $iscc) { throw '没找到 Inno Setup 6（ISCC.exe）' }

$publish = Join-Path $PSScriptRoot 'publish'
if (Test-Path $publish) { Remove-Item $publish -Recurse -Force }

dotnet publish (Join-Path $root 'src\Haiyin.App\Haiyin.App.csproj') -c Release -p:Platform=x64 -r win-x64 --self-contained true -o $publish
if ($LASTEXITCODE) { throw "dotnet publish 失败：$LASTEXITCODE" }
if (-not (Test-Path (Join-Path $publish 'cli\haiyin.exe'))) { throw '发布目录缺少 cli\haiyin.exe' }

New-Item -ItemType Directory -Force $OutputDir | Out-Null
& $iscc /Q "/DAppVersion=$Version" "/DSourceDir=$publish" "/DOutputDir=$OutputDir" (Join-Path $PSScriptRoot 'haiyin.iss')
if ($LASTEXITCODE) { throw "ISCC 失败：$LASTEXITCODE" }

# SHA256SUMS.txt：「<小写 sha256>  <文件名>」，与 Mac 端 Release 附件规范一致；同名条目替换，其他条目保留
$setup = Get-Item (Join-Path $OutputDir "haiyin-$Version-win-x64-setup.exe")
$sumsPath = Join-Path $OutputDir 'SHA256SUMS.txt'
$hash = (Get-FileHash -Algorithm SHA256 $setup.FullName).Hash.ToLowerInvariant()
$lines = @()
if (Test-Path $sumsPath) {
    $lines = @(Get-Content $sumsPath | Where-Object { $_ -match '^[0-9a-fA-F]{64}\s+' -and ($_ -split '\s+', 2)[1].TrimStart('*') -ne $setup.Name })
}
$lines += "$hash  $($setup.Name)"
[IO.File]::WriteAllText($sumsPath, (($lines | Sort-Object { ($_ -split '\s+', 2)[1] }) -join "`n") + "`n", (New-Object Text.UTF8Encoding $false))

Get-ChildItem $OutputDir -Filter "haiyin-$Version-win-x64-setup.exe" | Select-Object FullName, @{n='MB'; e={[math]::Round($_.Length / 1MB, 1)}}
Get-Content $sumsPath
