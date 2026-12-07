$ErrorActionPreference = 'Stop'
Set-Location (Split-Path $PSScriptRoot -Parent)

function Run-Flutter {
    param([string[]]$FlutterArgs)
    & flutter @FlutterArgs
    if ($LASTEXITCODE -ne 0) { throw "flutter command failed: $FlutterArgs" }
}

Run-Flutter -FlutterArgs @('pub', 'get')
Run-Flutter -FlutterArgs @('analyze')
Run-Flutter -FlutterArgs @('build', 'windows', '--release')
Run-Flutter -FlutterArgs @('test')
$release = 'build/windows/x64/runner/Release'
if (-not (Test-Path $release)) { throw 'The x64 Release directory was not generated.' }
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
$crt = Get-ChildItem "$vs/VC/Redist/MSVC/*/x64/Microsoft.VC*.CRT" -Directory | Sort-Object FullName -Descending | Select-Object -First 1
if (!$crt) { throw 'The Visual C++ runtime was not found.' }
Copy-Item "$($crt.FullName)/*.dll" $release
Copy-Item LICENSE $release
New-Item -ItemType Directory -Force -Path 'dist' | Out-Null
Compress-Archive -Path "$release/*" -DestinationPath 'dist/ShiPian-Windows-x64.zip' -Force
Write-Host 'Created dist/ShiPian-Windows-x64.zip. Distribute the full bundle, not the EXE alone.'
