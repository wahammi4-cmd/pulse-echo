[CmdletBinding()]
param([string]$Python = 'python.exe')

$ErrorActionPreference = 'Stop'
$src = Join-Path $PSScriptRoot 'src'
$work = Join-Path $PSScriptRoot '.build'
$dist = Join-Path $PSScriptRoot 'dist'
$venv = Join-Path $work 'venv'
$py = Join-Path $venv 'Scripts\python.exe'
$native = Join-Path $work 'native'
$helper = Join-Path $native 'PulseDisplay.exe'
$audioHelper = Join-Path $native 'PulseAudio.exe'
$icon = Join-Path $src 'pulse.ico'
$entry = Join-Path $src 'pulse.py'
$requirements = Join-Path $PSScriptRoot 'requirements.txt'

$checkPython = "import sys, sysconfig; sys.exit(0 if sys.version_info[:2] == (3,13) and sysconfig.get_platform() == 'win-amd64' else 1)"
& $Python -c $checkPython
if ($LASTEXITCODE -ne 0) { throw 'Pulse requires CPython 3.13 for Windows x64. Specify its path with -Python.' }
New-Item -ItemType Directory -Force -Path $work, $native, $dist | Out-Null
if (-not (Test-Path -LiteralPath $py -PathType Leaf)) {
    & $Python -m venv $venv
    if ($LASTEXITCODE -ne 0) { throw 'Could not create the Python virtual environment.' }
}
& $py -c $checkPython
if ($LASTEXITCODE -ne 0) { throw 'The existing .build\venv requires CPython 3.13 for Windows x64.' }
& $py -m pip --disable-pip-version-check install -r $requirements
if ($LASTEXITCODE -ne 0) { throw 'Could not install the dependencies listed in requirements.txt.' }

& (Join-Path $src 'Build-PulseDisplay.cmd') $native
if ($LASTEXITCODE -ne 0) { throw 'Could not build PulseDisplay.cpp with MSVC x64 and the Windows SDK.' }
& (Join-Path $src 'Build-PulseAudio.cmd') $native
if ($LASTEXITCODE -ne 0) { throw 'Could not build the Windows audio routing helper.' }

$arguments = @(
    '--onefile', '--windowed', '--noconfirm', '--noupx', '--name', 'Pulse',
    '--icon', $icon, '--add-data', "$icon;.", '--add-binary', "$helper;.", '--add-binary', "$audioHelper;.",
    '--collect-binaries', 'pyaudiowpatch', '--distpath', $dist,
    '--workpath', (Join-Path $work 'pyinstaller'), '--specpath', $work, $entry
)
& $py -m PyInstaller @arguments
if ($LASTEXITCODE -ne 0) { throw 'PyInstaller could not build Pulse.exe.' }
Write-Output (Join-Path $dist 'Pulse.exe')
