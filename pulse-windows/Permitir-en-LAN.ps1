#Requires -RunAsAdministrator
[CmdletBinding()]
param([string]$Programa = (Join-Path $env:LOCALAPPDATA 'Programs\Pulse-Native\Pulse.exe'))

$ErrorActionPreference = 'Stop'
$exe = (Get-Item -LiteralPath $Programa).FullName
if (-not (Test-Path -LiteralPath $exe -PathType Leaf) -or [IO.Path]::GetFileName($exe) -ne 'Pulse.exe') {
    throw 'Indica el Pulse.exe instalado con -Programa.'
}
$name = 'PulseEcho-LAN-TCP-48770'
$rule = Get-NetFirewallRule -PolicyStore PersistentStore -Name $name -ErrorAction SilentlyContinue
$settings = @{
    PolicyStore = 'PersistentStore'
    Name = $name
    Program = $exe
    Direction = 'Inbound'
    Action = 'Allow'
    Profile = @('Private','Domain')
    RemoteAddress = 'LocalSubnet'
    Protocol = 'TCP'
    LocalPort = 48770
    Enabled = 'True'
}
if ($rule) {
    if (($rule | Get-NetFirewallApplicationFilter).Program -ne $exe) {
        throw "La regla $name ya corresponde a otra instalacion."
    }
    Set-NetFirewallRule @settings
} else {
    New-NetFirewallRule @settings -DisplayName 'Pulse para Windows (Echo en la red local)' | Out-Null
}
Write-Output "Regla $name configurada para $exe."
