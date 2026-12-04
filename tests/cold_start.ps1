# Windows GUI integration. Sample is the 26-anchor Word TOC fixture used by test_toc.py.
param(
  [Parameter(Mandatory)][string]$Pragtical,
  [Parameter(Mandatory)][string]$IsolationRoot,
  [Parameter(Mandatory)][string]$Sample,
  [string[]]$Cases = @('focus','home','short','find','cancel','warm','warm_join',
    'warm_late','disabled','inactive','warm_failure','warm_close','warm_revision','warm_refresh')
)
$ErrorActionPreference = 'Stop'
$Pragtical = (Resolve-Path -LiteralPath $Pragtical).Path
$IsolationRoot = (Resolve-Path -LiteralPath $IsolationRoot).Path
$Sample = (Resolve-Path -LiteralPath $Sample).Path
$portable = Join-Path $IsolationRoot ('doclens-cold-' + [guid]::NewGuid().ToString('N'))
$user = Join-Path $portable 'user'
$project = Join-Path $portable 'project'
$exe = Join-Path $portable 'pragtical.exe'
$envKeys = 'PRAGTICAL_USERDIR','DOCLENS_TEST_USERDIR','DOCLENS_TEST_COLD_DOCX','DOCLENS_TEST_COLD_CASE'
$savedEnv = @{}
foreach ($key in $envKeys) { $savedEnv[$key] = [Environment]::GetEnvironmentVariable($key) }
try {
  $null = New-Item -ItemType Directory -Path $portable, $user, $project, (Join-Path $user 'plugins')
  foreach ($item in 'pragtical.com','pragtical.exe','data','share') {
    Copy-Item -LiteralPath (Join-Path $Pragtical $item) -Destination $portable -Recurse
  }
  $repo = Split-Path -Parent $PSScriptRoot
  Copy-Item -LiteralPath (Join-Path $repo 'plugins/doclens') -Destination (Join-Path $user 'plugins') -Recurse
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'cold_start.lua') -Destination $user
  $env:PRAGTICAL_USERDIR = $user
  $env:DOCLENS_TEST_USERDIR = $user
  'dofile(USERDIR .. "/cold_start.lua")' | Set-Content -LiteralPath (Join-Path $user 'init.lua') -Encoding ASCII
  foreach ($case in $Cases) {
    $env:DOCLENS_TEST_COLD_CASE = $case
    $doc = Join-Path $project ($case + '.docx')
    if ($case -eq 'short') {
      $doc = Join-Path $project 'short.rtf'
      '{\rtf1\ansi Short document.\page Second page.\page Final page.}' | Set-Content -LiteralPath $doc -Encoding ASCII
    } else {
      Copy-Item -LiteralPath $Sample -Destination $doc
    }
    $env:DOCLENS_TEST_COLD_DOCX = $doc
    $helper = Join-Path $user 'plugins/doclens/helpers/win_render.ps1'
    if ($case -eq 'warm_failure') {
      # Exercise the production backend's error path without disabling Office
      # on this machine or touching a registered COM server.
      'param([string]$JobFile); [Console]::WriteLine(''{"event":"done","ok":false,"error":"Office unavailable (test)"}'')' |
        Set-Content -LiteralPath $helper -Encoding ASCII
    } else {
      Copy-Item -LiteralPath (Join-Path $repo 'plugins/doclens/helpers/win_render.ps1') -Destination $helper -Force
    }
    $proc = Start-Process -FilePath $exe -ArgumentList ('"' + $project + '"') -WorkingDirectory $project -PassThru
    try {
      if (!$proc.WaitForExit(120000)) { throw "GUI cold start test timed out ($case)" }
      $log = Join-Path $user "cold-$case.log"
      if (!(Test-Path -LiteralPath $log)) { throw "GUI produced no result ($case)" }
      Get-Content -LiteralPath $log | Write-Host
      if ($proc.ExitCode -ne 0 -or !(Select-String -LiteralPath $log -Pattern '^PASS' -Quiet)) {
        throw "GUI cold start test failed ($case, exit $($proc.ExitCode))"
      }
    } finally {
      if (!$proc.HasExited -and $proc.Path -eq $exe) { $proc.Kill(); $proc.WaitForExit() }
    }
  }
} finally {
  foreach ($key in $envKeys) { [Environment]::SetEnvironmentVariable($key, $savedEnv[$key]) }
  if (Test-Path -LiteralPath $portable) { Remove-Item -LiteralPath $portable -Recurse -Force }
}
