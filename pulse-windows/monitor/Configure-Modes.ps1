#Requires -Version 5.1
[CmdletBinding(DefaultParameterSetName = 'Configure')]
param(
    [Alias('Archivo')]
    [string]$FilePath,
    [Alias('Comprobar')]
    [switch]$Check,
    [Parameter(ParameterSetName = 'Configure')]
    [Alias('Modo')]
    [string[]]$Mode = @(),
    [Parameter(ParameterSetName = 'Configure')]
    [Alias('Ancho')]
    [int]$Width,
    [Parameter(ParameterSetName = 'Configure')]
    [Alias('Alto')]
    [int]$Height,
    [Parameter(Mandatory, ParameterSetName = 'Restore')]
    [ValidateNotNullOrEmpty()]
    [Alias('Restaurar')]
    [string]$Restore
)
$ErrorActionPreference = 'Stop'

# -File in Windows PowerShell 5.1 passes a comma-separated list as a single string.
$requestedModes = @('2560x1600', '2560x1664', '3840x2160', '1280x800', '1440x900', '1710x1074') + @($Mode -split ',')
if ($PSBoundParameters.ContainsKey('Width') -ne $PSBoundParameters.ContainsKey('Height')) {
    throw 'Specify both -Width and -Height.'
}
if ($PSBoundParameters.ContainsKey('Width')) { $requestedModes += "${Width}x$Height" }
$modes = [Collections.Generic.List[string]]::new()
foreach ($entry in $requestedModes) {
    $name = $entry.Trim()
    if ($name -notmatch '^([0-9]{1,4})x([0-9]{1,4})$') {
        throw "Invalid mode '$entry'. Use WIDTHxHEIGHT, for example 1710x1074."
    }
    $modeWidth, $modeHeight = [int]$Matches[1], [int]$Matches[2]
    if ($modeWidth -lt 320 -or $modeHeight -lt 200 -or $modeWidth -gt 4096 -or $modeHeight -gt 4096 -or
        $modeWidth % 2 -ne 0 -or $modeHeight % 2 -ne 0 -or $modeWidth * $modeHeight -gt 8294400) {
        throw "Pulse cannot use $name. Use even dimensions from 320x200 to 4096x4096, with at most 8294400 pixels."
    }
    $name = "${modeWidth}x$modeHeight"
    if (!$modes.Contains($name)) { $modes.Add($name) }
}

if (!$FilePath) {
    $reg = Get-ItemProperty 'HKLM:\SOFTWARE\MikeTheTech\VirtualDisplayDriver' -ErrorAction SilentlyContinue
    $directory = if ($reg.VDDPATH) { $reg.VDDPATH } else { 'C:\VirtualDisplayDriver' }
    $FilePath = Join-Path $directory 'vdd_settings.xml'
}
$path = (Get-Item -LiteralPath $FilePath -ErrorAction Stop).FullName
$original = [IO.File]::ReadAllBytes($path)
$isRestore = $PSCmdlet.ParameterSetName -eq 'Restore'
$content = $original
if ($isRestore) {
    $restorePath = (Get-Item -LiteralPath $Restore -ErrorAction Stop).FullName
    $content = [IO.File]::ReadAllBytes($restorePath)
}
$doc = [Xml.XmlDocument]::new()
$doc.PreserveWhitespace = $true
$doc.XmlResolver = $null
$settings = [Xml.XmlReaderSettings]::new()
$settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
$stream = [IO.MemoryStream]::new($content)
try {
    $reader = [Xml.XmlReader]::Create($stream, $settings)
    try { $doc.Load($reader) } finally { $reader.Dispose() }
} finally { $stream.Dispose() }

$resolutions = $doc.SelectSingleNode('/vdd_settings/resolutions')
$monitorCount = $doc.SelectSingleNode('/vdd_settings/monitors/count')
if (!$resolutions -or !$monitorCount -or [int]$monitorCount.InnerText -lt 1) {
    throw 'The VDD XML must contain at least one monitor and a resolution list. See monitor/README.md.'
}

function Save-Configuration([Xml.XmlDocument]$Document, [byte[]]$ExactBytes) {
    $tempPath = "$path.$([guid]::NewGuid().ToString('N')).tmp"
    $backup = "$path.pulse-$([guid]::NewGuid().ToString('N')).bak"
    try {
        if ($null -ne $ExactBytes) { [IO.File]::WriteAllBytes($tempPath, $ExactBytes) }
        else { $Document.Save($tempPath) }
        if ([Convert]::ToBase64String($original) -cne [Convert]::ToBase64String([IO.File]::ReadAllBytes($path))) {
            throw 'The XML changed during this operation. Check the current file and try again.'
        }
        [IO.File]::Replace($tempPath, $path, $backup)
    } finally {
        if ([IO.File]::Exists($tempPath)) { [IO.File]::Delete($tempPath) }
    }
    Write-Output "Backup: $backup"
    Write-Output 'To activate the settings, disconnect Echo and reload the virtual display driver from VDD Control.'
}

if ($isRestore) {
    if ([Convert]::ToBase64String($original) -ceq [Convert]::ToBase64String($content)) {
        Write-Output 'The XML matches the backup byte for byte.'
        exit 0
    }
    if ($Check) {
        Write-Output 'Restore pending: the XML differs from the backup.'
        exit 1
    }
    Save-Configuration -ExactBytes $content
    Write-Output "Restored XML from $restorePath"
    exit 0
}

$rate60 = '^60(\.0+)?$'
$global60 = @($doc.SelectNodes('/vdd_settings/global/g_refresh_rate') |
    Where-Object { $_.InnerText.Trim() -match $rate60 }).Count -gt 0
$pending = 0
foreach ($name in $modes) {
    $modeWidth, $modeHeight = $name -split 'x'
    $selector = "resolution[normalize-space(width)='$modeWidth' and normalize-space(height)='$modeHeight']"
    $resolution = $resolutions.SelectSingleNode($selector)
    $rates = $resolutions.SelectNodes("$selector/refresh_rate")
    $local60 = @($rates | Where-Object { $_.InnerText.Trim() -match $rate60 }).Count -gt 0
    if ($resolution -and ($global60 -or $local60)) {
        Write-Output "$name @ 60 Hz OK"
        continue
    }
    Write-Output "$name @ 60 Hz pending"
    $pending++
    if ($Check) { continue }
    if (!$resolution) {
        $resolution = $resolutions.AppendChild($doc.CreateElement('resolution'))
        $resolution.AppendChild($doc.CreateElement('width')).InnerText = $modeWidth
        $resolution.AppendChild($doc.CreateElement('height')).InnerText = $modeHeight
    }
    $resolution.AppendChild($doc.CreateElement('refresh_rate')).InnerText = '60'
}
if ($pending -eq 0) { exit 0 }
if ($Check) { exit 1 }

Save-Configuration -Document $doc
