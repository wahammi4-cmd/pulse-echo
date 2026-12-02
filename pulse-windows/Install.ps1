[CmdletBinding()]
param(
    [Alias('Destino')]
    [string]$Destination = (Join-Path $env:LOCALAPPDATA 'Programs\Pulse-Native'),
    [Alias('SinAccesoDirecto')]
    [switch]$NoShortcut
)

$ErrorActionPreference = 'Stop'
$source = Join-Path $PSScriptRoot 'dist\Pulse.exe'
if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw 'Run Build.ps1 first.' }
$directory = (New-Item -ItemType Directory -Force -Path $Destination).FullName
$exe = Join-Path $directory 'Pulse.exe'
if ($exe -eq $source) { throw 'Choose an installation directory outside dist.' }
if (Get-Process -Name Pulse -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe }) {
    throw 'Pulse is running from this directory. Finish the session and exit Pulse before updating.'
}
$staged = Join-Path $directory ([Guid]::NewGuid().ToString('N') + '.tmp')
try {
    [IO.File]::Copy($source, $staged)
    if (Test-Path -LiteralPath $exe) { [IO.File]::Replace($staged, $exe, [NullString]::Value) }
    else { [IO.File]::Move($staged, $exe) }
} finally {
    if (Test-Path -LiteralPath $staged) { Remove-Item -LiteralPath $staged }
}
if (-not $NoShortcut) {
    $menu = [Environment]::GetFolderPath([Environment+SpecialFolder]::Programs)
    $group = New-Item -ItemType Directory -Force -Path (Join-Path $menu 'Pulse and Echo')
    $shell = New-Object -ComObject WScript.Shell
    $link = $shell.CreateShortcut((Join-Path $group.FullName 'Pulse.lnk'))
    $link.TargetPath = $exe
    $link.WorkingDirectory = $directory
    $link.Description = 'Pulse for Windows'
    $link.Save()

    $oldGroup = Join-Path $menu 'Pulse y Echo'
    $oldLink = Join-Path $oldGroup 'Pulse.lnk'
    if (Test-Path -LiteralPath $oldLink -PathType Leaf) {
        $previous = $shell.CreateShortcut($oldLink)
        if ($previous.TargetPath -eq $exe -and !$previous.Arguments) {
            Remove-Item -LiteralPath $oldLink
            if (@(Get-ChildItem -LiteralPath $oldGroup -Force).Count -eq 0) {
                [IO.Directory]::Delete($oldGroup)
            }
        }
    }
}
Write-Output "Installed Pulse at $exe"
