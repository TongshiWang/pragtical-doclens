<#
.SYNOPSIS
Registers .docx, .doc, and .pdf in Windows "Open with" / "Default Apps" for Pragtical
WITHOUT forcefully hijacking your existing Word / PDF defaults.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$exe = Join-Path $env:LOCALAPPDATA 'Programs\Pragtical\pragtical.exe'
if (-not (Test-Path -LiteralPath $exe)) {
  $cmd = Get-Command 'pragtical.exe' -ErrorAction SilentlyContinue
  if ($cmd) { $exe = $cmd.Source }
}
if (-not (Test-Path -LiteralPath $exe)) {
  throw "Could not find pragtical.exe at $exe"
}

$supported = 'HKCU:\Software\Classes\Applications\pragtical.exe\SupportedTypes'
if (-not (Test-Path $supported)) {
  New-Item -Path $supported -Force | Out-Null
}
foreach ($ext in @('.docx', '.doc', '.pdf')) {
  New-ItemProperty -Path $supported -Name $ext -Value '' -PropertyType String -Force | Out-Null
}

$capAssoc = 'HKCU:\Software\Clients\Pragtical\Capabilities\FileAssociations'
if (-not (Test-Path $capAssoc)) {
  New-Item -Path $capAssoc -Force | Out-Null
}
foreach ($ext in @('.docx', '.doc', '.pdf')) {
  New-ItemProperty -Path $capAssoc -Name $ext -Value 'Pragtical.File' -PropertyType String -Force | Out-Null
}

Write-Host "Registered .docx, .doc, and .pdf for Pragtical ($exe) in Windows Open With / Default Apps."
Write-Host "You can set Pragtical as default for any of them in Windows Settings -> Apps -> Default apps,"
Write-Host "or choose 'Always' via right-click -> Open with -> Choose another app."
