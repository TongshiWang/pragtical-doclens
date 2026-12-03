<#
.SYNOPSIS
Removes the DocLens plugin from your Pragtical USERDIR.
#>
[CmdletBinding()]
param(
  [string]$UserDir,
  [switch]$PurgeCache
)

$ErrorActionPreference = 'Stop'

if (-not $UserDir) {
  $portable = Join-Path $env:LOCALAPPDATA 'Programs\Pragtical\user'
  if (Test-Path -LiteralPath $portable) {
    $UserDir = $portable
  } else {
    $UserDir = Join-Path $env:USERPROFILE '.config\pragtical'
  }
}

$destPlugin = Join-Path $UserDir 'plugins\doclens'
if (Test-Path -LiteralPath $destPlugin) {
  Remove-Item -LiteralPath $destPlugin -Recurse -Force
  Write-Host "Removed $destPlugin"
} else {
  Write-Host "Not found: $destPlugin"
}

$cacheDir = Join-Path $UserDir 'cache\doclens'
if ($PurgeCache) {
  if (Test-Path -LiteralPath $cacheDir) {
    Remove-Item -LiteralPath $cacheDir -Recurse -Force
    Write-Host "Removed cache $cacheDir"
  }
} elseif (Test-Path -LiteralPath $cacheDir) {
  Write-Host "Note: cached documents remain at $cacheDir (pass -PurgeCache to delete them)."
}

Write-Host "Restart Pragtical to finish uninstalling."
