<#
.SYNOPSIS
Installs the DocLens dual-mode Word/PDF plugin into your Pragtical USERDIR.
#>
[CmdletBinding()]
param(
  [string]$UserDir,
  [switch]$RegisterAssociations
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $MyInvocation.MyCommand.Path

if (-not $UserDir) {
  $portable = Join-Path $env:LOCALAPPDATA 'Programs\Pragtical\user'
  if (Test-Path -LiteralPath $portable) {
    $UserDir = $portable
  } else {
    $UserDir = Join-Path $env:USERPROFILE '.config\pragtical'
  }
}

$destPlugin = Join-Path $UserDir 'plugins\doclens'
New-Item -ItemType Directory -Path $destPlugin -Force | Out-Null
Copy-Item -Path (Join-Path $RepoRoot 'plugins\doclens\*') -Destination $destPlugin -Recurse -Force

Write-Host "Installed doclens plugin to: $destPlugin"

if ($RegisterAssociations) {
  & (Join-Path $RepoRoot 'register-associations.ps1')
}

Write-Host "Restart Pragtical to enable DocLens."
