# Windows GUI regression; run from an interactive desktop. Only the four runtime
# items are copied from -Pragtical. The original USERDIR is never opened or copied.
param(
  [Parameter(Mandatory)][string]$Pragtical,
  [Parameter(Mandatory)][string]$IsolationRoot,
  [int[]]$WatchProcessId = @()
)
$ErrorActionPreference = 'Stop'
$Pragtical = (Resolve-Path -LiteralPath $Pragtical).Path
$IsolationRoot = (Resolve-Path -LiteralPath $IsolationRoot).Path
$repo = Split-Path -Parent $PSScriptRoot
$portable = Join-Path $IsolationRoot ('fullscreen-' + [guid]::NewGuid().ToString('N'))
$testUser = Join-Path $portable 'user'
$project = Join-Path $portable 'project'
$exe = Join-Path $portable 'pragtical.exe'
$proc = $null

function Get-WatchedProcesses {
  $watched = foreach ($id in $WatchProcessId) {
    $p = Get-Process -Id $id -ErrorAction SilentlyContinue
    if ($p) { "$id $($p.ProcessName) $($p.StartTime.ToFileTimeUtc())" } else { "$id absent" }
  }
  $live = Get-Process -Name pragtical -ErrorAction SilentlyContinue | Where-Object {
    $_.Path -and (Split-Path -Parent $_.Path) -eq $Pragtical
  } | ForEach-Object { "$($_.Id) live-pragtical $($_.StartTime.ToFileTimeUtc())" }
  $wps = Get-Process -Name wps -ErrorAction SilentlyContinue | ForEach-Object {
    "$($_.Id) wps $($_.StartTime.ToFileTimeUtc())"
  }
  return (@($watched) + @($live) + @($wps) | Sort-Object) -join '; '
}

$oldUser = $env:DOCLENS_TEST_USERDIR
$oldPragticalUser = $env:PRAGTICAL_USERDIR
$before = $null
try {
  $null = New-Item -ItemType Directory -Path $portable, $testUser, $project
  foreach ($item in 'pragtical.com', 'pragtical.exe', 'data', 'share') {
    Copy-Item -LiteralPath (Join-Path $Pragtical $item) -Destination $portable -Recurse
  }
  $null = New-Item -ItemType Directory -Path (Join-Path $testUser 'plugins')
  Copy-Item -LiteralPath (Join-Path $repo 'plugins/doclens') -Destination (Join-Path $testUser 'plugins') -Recurse
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fullscreen_gui.lua') -Destination (Join-Path $testUser 'fullscreen_gui.lua')
  @'
assert(os.getenv("DOCLENS_TEST_USERDIR") == USERDIR, "refusing non-test USERDIR")
local config = require "core.config"
config.plugins.ipc = false
config.plugins.workspace = false
config.plugins.plugin_manager = false
config.plugins.doclens = { auto_reload = false }
dofile(USERDIR .. "/fullscreen_gui.lua")
'@ | Set-Content -LiteralPath (Join-Path $testUser 'init.lua') -Encoding ASCII
  $env:DOCLENS_TEST_USERDIR = $testUser
  $env:PRAGTICAL_USERDIR = $testUser
  $before = Get-WatchedProcesses
  Write-Host "Watched before: $before"
  $proc = Start-Process -FilePath $exe -ArgumentList ('"' + $project + '"') -WorkingDirectory $project -PassThru
  Write-Host "Launched disposable GUI PID $($proc.Id)"
  if (!$proc.WaitForExit(30000)) { throw 'Disposable Pragtical GUI timed out' }
  $result = Join-Path $testUser 'fullscreen-result.txt'
  if (Test-Path -LiteralPath $result) {
    Get-Content -LiteralPath $result | Write-Host
  } else {
    throw 'GUI test exited without a result'
  }
  if ($proc.ExitCode -ne 0 -or !(Select-String -LiteralPath $result -Pattern '^PASS fullscreen GUI$' -Quiet)) {
    throw "GUI test failed (exit $($proc.ExitCode))"
  }
} finally {
  if ($proc -and !$proc.HasExited) {
    $proc.Refresh()
    if (!$proc.HasExited -and $proc.Path -eq $exe) {
      $proc.Kill()
      $proc.WaitForExit()
    }
  }
  $env:DOCLENS_TEST_USERDIR = $oldUser
  $env:PRAGTICAL_USERDIR = $oldPragticalUser
  if (Test-Path -LiteralPath $portable) { Remove-Item -LiteralPath $portable -Recurse -Force }
  if ($null -ne $before) {
    $after = Get-WatchedProcesses
    Write-Host "Watched after:  $after"
    if ($after -ne $before) { throw 'Watched processes changed during the test' }
  }
}
