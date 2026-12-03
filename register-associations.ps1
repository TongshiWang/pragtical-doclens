<#
.SYNOPSIS
Registers supported DocLens document, presentation, and PDF extensions in Windows "Open with" / "Default Apps"
for Pragtical WITHOUT forcefully hijacking your existing defaults.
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

$exts = @(
  '.docx', '.doc', '.docm', '.dot', '.dotx', '.dotm', '.rtf', '.odt', '.wps', '.wpt',
  '.pptx', '.ppt', '.ppsx', '.pps', '.odp',
  '.pdf'
)

$openCmd = "`"$exe`" `"%1`""

function Ensure-DefaultCommand {
  param([string]$KeyPath, [string]$CmdValue)
  if (-not (Test-Path -LiteralPath $KeyPath)) {
    New-Item -Path $KeyPath -Force | Out-Null
  }
  $cur = (Get-ItemProperty -LiteralPath $KeyPath -ErrorAction SilentlyContinue).'(default)'
  if (-not $cur) {
    Set-Item -LiteralPath $KeyPath -Value $CmdValue
  }
}

Ensure-DefaultCommand -KeyPath 'HKCU:\Software\Classes\Pragtical.File\shell\open\command' -CmdValue $openCmd
Ensure-DefaultCommand -KeyPath 'HKCU:\Software\Classes\Applications\pragtical.exe\shell\open\command' -CmdValue $openCmd

$supported = 'HKCU:\Software\Classes\Applications\pragtical.exe\SupportedTypes'
if (-not (Test-Path -LiteralPath $supported)) {
  New-Item -Path $supported -Force | Out-Null
}
foreach ($ext in $exts) {
  New-ItemProperty -Path $supported -Name $ext -Value '' -PropertyType String -Force | Out-Null
  $owp = "HKCU:\Software\Classes\$ext\OpenWithProgids"
  if (-not (Test-Path -LiteralPath $owp)) {
    New-Item -Path $owp -Force | Out-Null
  }
  New-ItemProperty -LiteralPath $owp -Name 'Pragtical.File' -Value '' -PropertyType String -Force | Out-Null
}

$regApps = 'HKCU:\Software\RegisteredApplications'
if (-not (Test-Path -LiteralPath $regApps)) {
  New-Item -Path $regApps -Force | Out-Null
}
$capRelPath = (Get-ItemProperty -LiteralPath $regApps -Name 'Pragtical' -ErrorAction SilentlyContinue).Pragtical
if (-not $capRelPath) {
  $capRelPath = 'Software\Pragtical\Capabilities'
  New-ItemProperty -Path $regApps -Name 'Pragtical' -Value $capRelPath -PropertyType String -Force | Out-Null
}

$capRoot = "HKCU:\$capRelPath"
if (-not (Test-Path -LiteralPath $capRoot)) {
  New-Item -Path $capRoot -Force | Out-Null
}
if (-not (Get-ItemProperty -LiteralPath $capRoot -Name 'ApplicationName' -ErrorAction SilentlyContinue).ApplicationName) {
  New-ItemProperty -Path $capRoot -Name 'ApplicationName' -Value 'Pragtical' -PropertyType String -Force | Out-Null
}
if (-not (Get-ItemProperty -LiteralPath $capRoot -Name 'ApplicationDescription' -ErrorAction SilentlyContinue).ApplicationDescription) {
  New-ItemProperty -Path $capRoot -Name 'ApplicationDescription' -Value 'Lightweight code and document editor' -PropertyType String -Force | Out-Null
}

$capAssoc = "$capRoot\FileAssociations"
if (-not (Test-Path -LiteralPath $capAssoc)) {
  New-Item -Path $capAssoc -Force | Out-Null
}
foreach ($ext in $exts) {
  New-ItemProperty -Path $capAssoc -Name $ext -Value 'Pragtical.File' -PropertyType String -Force | Out-Null
}

Write-Host ("Registered " + ($exts -join ', ') + " for Pragtical ($exe) in Windows Open With / Default Apps.")
Write-Host "You can set Pragtical as default for any of them in Windows Settings -> Apps -> Default apps,"
Write-Host "or choose 'Always' via right-click -> Open with -> Choose another app."
