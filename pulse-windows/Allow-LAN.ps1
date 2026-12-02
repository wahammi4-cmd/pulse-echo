#Requires -RunAsAdministrator
[CmdletBinding()]
param([Alias('Programa')][string]$Program = (Join-Path $env:LOCALAPPDATA 'Programs\Pulse-Native\Pulse.exe'))

$ErrorActionPreference = 'Stop'
$exe = (Get-Item -LiteralPath $Program).FullName
if (-not (Test-Path -LiteralPath $exe -PathType Leaf) -or [IO.Path]::GetFileName($exe) -ne 'Pulse.exe') {
    throw 'Specify the installed Pulse.exe with -Program.'
}
$name = 'PulseEcho-LAN-TCP-48770'
$displayName = 'Pulse for Windows (Echo on the local network)'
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
        throw "Rule $name already belongs to a different installation."
    }
    Set-NetFirewallRule @settings -NewDisplayName $displayName | Out-Null
} else {
    New-NetFirewallRule @settings -DisplayName $displayName | Out-Null
}
Write-Output "Configured firewall rule $name for $exe."
