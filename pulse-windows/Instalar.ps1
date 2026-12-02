[CmdletBinding()]
param(
    [string]$Destino = (Join-Path $env:LOCALAPPDATA 'Programs\Pulse-Native'),
    [switch]$SinAccesoDirecto
)

$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot 'dist\Pulse.exe'
if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw 'Primero ejecuta Compilar.ps1.' }
$directory = (New-Item -ItemType Directory -Force -Path $Destino).FullName
$exe = Join-Path $directory 'Pulse.exe'
if ($exe -eq $source) { throw 'Elige un destino de instalacion distinto de dist.' }
if (Get-Process -Name Pulse -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe }) {
    throw 'Pulse esta en uso en ese destino. Conserva la sesion y actualizalo al terminar.'
}
$staged = Join-Path $directory ([Guid]::NewGuid().ToString('N') + '.tmp')
try {
    [IO.File]::Copy($source, $staged)
    if (Test-Path -LiteralPath $exe) { [IO.File]::Replace($staged, $exe, [NullString]::Value) }
    else { [IO.File]::Move($staged, $exe) }
} finally {
    if (Test-Path -LiteralPath $staged) { Remove-Item -LiteralPath $staged }
}
if (-not $SinAccesoDirecto) {
    $menu = [Environment]::GetFolderPath([Environment+SpecialFolder]::Programs)
    $group = New-Item -ItemType Directory -Force -Path (Join-Path $menu 'Pulse y Echo')
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut((Join-Path $group.FullName 'Pulse.lnk'))
    $link.TargetPath = $exe
    $link.WorkingDirectory = $directory
    $link.Description = 'Pulse para Windows'
    $link.Save()
}
Write-Output "Pulse instalado en $exe"
