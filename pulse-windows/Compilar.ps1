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
$icon = Join-Path $src 'pulse.ico'
$entry = Join-Path $src 'pulse.py'
$requirements = Join-Path $PSScriptRoot 'requirements.txt'

$checkPython = "import sys, sysconfig; sys.exit(0 if sys.version_info[:2] == (3,13) and sysconfig.get_platform() == 'win-amd64' else 1)"
& $Python -c $checkPython
if ($LASTEXITCODE -ne 0) { throw 'Se necesita CPython 3.13 x64 para Windows. Indica su ruta con -Python.' }
New-Item -ItemType Directory -Force -Path $work, $native, $dist | Out-Null
if (-not (Test-Path -LiteralPath $py -PathType Leaf)) {
    & $Python -m venv $venv
    if ($LASTEXITCODE -ne 0) { throw 'No se pudo crear el entorno virtual de Python.' }
}
& $py -c $checkPython
if ($LASTEXITCODE -ne 0) { throw 'El entorno existente en .build\venv requiere CPython 3.13 x64.' }
& $py -m pip --disable-pip-version-check install -r $requirements
if ($LASTEXITCODE -ne 0) { throw 'No se pudieron instalar las dependencias indicadas en requirements.txt.' }

& (Join-Path $src 'Build-PulseDisplay.cmd') $native
if ($LASTEXITCODE -ne 0) { throw 'No se pudo compilar PulseDisplay.cpp con MSVC x64 y el Windows SDK.' }

$arguments = @(
    '--onefile', '--windowed', '--noconfirm', '--noupx', '--name', 'Pulse',
    '--icon', $icon, '--add-data', "$icon;.", '--add-binary', "$helper;.",
    '--collect-binaries', 'pyaudiowpatch', '--distpath', $dist,
    '--workpath', (Join-Path $work 'pyinstaller'), '--specpath', $work, $entry
)
& $py -m PyInstaller @arguments
if ($LASTEXITCODE -ne 0) { throw 'PyInstaller no pudo generar Pulse.exe.' }
Write-Output (Join-Path $dist 'Pulse.exe')
