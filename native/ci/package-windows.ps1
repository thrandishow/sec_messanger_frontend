$ErrorActionPreference = 'Stop'
flutter build windows --release --no-pub
if ($LASTEXITCODE) { exit $LASTEXITCODE }
$bundle = (Resolve-Path 'build/windows/x64/runner/Release').Path
$vs = & "${env:ProgramFiles(x86)}/Microsoft Visual Studio/Installer/vswhere.exe" -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if ($LASTEXITCODE -or !$vs) { throw 'MSVC not found' }
$crt = Get-ChildItem "$vs/VC/Redist/MSVC/*/x64/Microsoft.VC*.CRT" -Directory | Sort-Object { [version]$_.Parent.Parent.Name } -Descending | Select-Object -First 1
if (!$crt) { throw 'Missing app-local VC++ runtime' }
Copy-Item "$($crt.FullName)/*.dll" $bundle -Force
New-Item -ItemType Directory dist | Out-Null
$zip = 'dist/shifr-windows-full-x64.zip'
Compress-Archive -Path "$bundle/*" -DestinationPath $zip
$unpack = Join-Path $env:RUNNER_TEMP 'shifr-windows-smoke'
Expand-Archive -LiteralPath $zip -DestinationPath $unpack
$exe = Join-Path $unpack 'shifr_client.exe'
$v = (Get-Item $exe).VersionInfo
$expected = (Select-String '^version:\s*(\d+)\.(\d+)\.(\d+)\+(\d+)\s*$' pubspec.yaml).Matches[0].Groups
if ("$($v.FileMajorPart).$($v.FileMinorPart).$($v.FileBuildPart).$($v.FilePrivatePart)" -ne "$($expected[1].Value).$($expected[2].Value).$($expected[3].Value).$($expected[4].Value)") { throw 'Wrong Windows file version' }
$p = Start-Process -FilePath $exe -WorkingDirectory $unpack -PassThru
try {
    foreach ($attempt in 1..45) {
        Start-Sleep -Seconds 1
        $p.Refresh()
        if ($p.HasExited) { throw "Client exited: $($p.ExitCode)" }
        if ($p.MainWindowHandle -ne 0) { Write-Output "Visible native window: $($p.MainWindowTitle)"; return }
    }
    throw 'Packaged client did not open a window'
} finally {
    if (!$p.HasExited) { Stop-Process -Id $p.Id }
}
