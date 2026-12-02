#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$Archivo,
    [switch]$Comprobar
)
$ErrorActionPreference = 'Stop'

if (!$Archivo) {
    $reg = Get-ItemProperty 'HKLM:\SOFTWARE\MikeTheTech\VirtualDisplayDriver' -ErrorAction SilentlyContinue
    $directorio = if ($reg.VDDPATH) { $reg.VDDPATH } else { 'C:\VirtualDisplayDriver' }
    $Archivo = Join-Path $directorio 'vdd_settings.xml'
}
$ruta = (Get-Item -LiteralPath $Archivo -ErrorAction Stop).FullName
$original = [IO.File]::ReadAllBytes($ruta)
$doc = [Xml.XmlDocument]::new()
$doc.PreserveWhitespace = $true
$doc.XmlResolver = $null
$opciones = [Xml.XmlReaderSettings]::new()
$opciones.DtdProcessing = [Xml.DtdProcessing]::Prohibit
$memoria = [IO.MemoryStream]::new($original)
try {
    $lector = [Xml.XmlReader]::Create($memoria, $opciones)
    try { $doc.Load($lector) } finally { $lector.Dispose() }
} finally { $memoria.Dispose() }

$lista = $doc.SelectSingleNode('/vdd_settings/resolutions')
$cantidad = $doc.SelectSingleNode('/vdd_settings/monitors/count')
if (!$lista -or !$cantidad -or [int]$cantidad.InnerText -lt 1) {
    throw 'Se requiere un XML de VDD con al menos un monitor y una lista de resoluciones. Consulta GUIA.md.'
}
$es60 = '^60(\.0+)?$'
$global60 = @($doc.SelectNodes('/vdd_settings/global/g_refresh_rate') |
    Where-Object { $_.InnerText.Trim() -match $es60 }).Count -gt 0
$pendientes = 0
foreach ($modo in @(@(2560, 1600), @(2560, 1664), @(3840, 2160))) {
    $ancho, $alto = $modo
    $selector = "resolution[normalize-space(width)='$ancho' and normalize-space(height)='$alto']"
    $resolucion = $lista.SelectSingleNode($selector)
    $tasas = $lista.SelectNodes("$selector/refresh_rate")
    $local60 = @($tasas | Where-Object { $_.InnerText.Trim() -match $es60 }).Count -gt 0
    if ($resolucion -and ($global60 -or $local60)) {
        Write-Output "$($ancho)x$alto @ 60 Hz OK"
        continue
    }
    Write-Output "$($ancho)x$alto @ 60 Hz pendiente"
    $pendientes++
    if ($Comprobar) { continue }
    if (!$resolucion) {
        $resolucion = $lista.AppendChild($doc.CreateElement('resolution'))
        $resolucion.AppendChild($doc.CreateElement('width')).InnerText = [string]$ancho
        $resolucion.AppendChild($doc.CreateElement('height')).InnerText = [string]$alto
    }
    $resolucion.AppendChild($doc.CreateElement('refresh_rate')).InnerText = '60'
}
if ($pendientes -eq 0) { exit 0 }
if ($Comprobar) { exit 1 }

$temporal = "$ruta.$([guid]::NewGuid().ToString('N')).tmp"
$copia = "$ruta.pulse-$([guid]::NewGuid().ToString('N')).bak"
try {
    $doc.Save($temporal)
    if ([Convert]::ToBase64String($original) -cne [Convert]::ToBase64String([IO.File]::ReadAllBytes($ruta))) {
        throw 'El XML ha cambiado. Vuelve a ejecutar el script para aplicar los modos sobre la nueva version.'
    }
    [IO.File]::Replace($temporal, $ruta, $copia)
} finally {
    if ([IO.File]::Exists($temporal)) { [IO.File]::Delete($temporal) }
}
Write-Output "XML preparado. Copia anterior: $copia"
Write-Output 'Para activar los cambios, termina la sesion de Echo y recarga el controlador desde VDD Control.'
