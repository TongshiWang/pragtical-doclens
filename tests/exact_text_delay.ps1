# Windows GUI integration. Sample is the 26-anchor Word TOC fixture used by test_toc.py.
param(
  [Parameter(Mandatory)][string]$Pragtical,
  [Parameter(Mandatory)][string]$IsolationRoot,
  [Parameter(Mandatory)][string]$Sample
)
$ErrorActionPreference = 'Stop'
$Pragtical = (Resolve-Path -LiteralPath $Pragtical).Path
$IsolationRoot = (Resolve-Path -LiteralPath $IsolationRoot).Path
$Sample = (Resolve-Path -LiteralPath $Sample).Path
$portable = Join-Path $IsolationRoot ('doclens-text-delay-' + [guid]::NewGuid().ToString('N'))
$user = Join-Path $portable 'user'
$project = Join-Path $portable 'project'
$exe = Join-Path $portable 'pragtical.exe'
$envKeys = 'PRAGTICAL_USERDIR','DOCLENS_TEST_USERDIR','DOCLENS_TEST_DELAY_DOCX','DOCLENS_TEST_DELAY_CASE','DOCLENS_TEST_DELAY_PROFILE_ONLY'
$savedEnv = @{}
foreach ($key in $envKeys) { $savedEnv[$key] = [Environment]::GetEnvironmentVariable($key) }
try {
  $null = New-Item -ItemType Directory -Path $portable, $user, $project, (Join-Path $user 'plugins')
  foreach ($item in 'pragtical.com','pragtical.exe','data','share') {
    Copy-Item -LiteralPath (Join-Path $Pragtical $item) -Destination $portable -Recurse
  }
  $repo = Split-Path -Parent $PSScriptRoot
  Copy-Item -LiteralPath (Join-Path $repo 'plugins/doclens') -Destination (Join-Path $user 'plugins') -Recurse
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'exact_text_delay.lua') -Destination $user
  $env:DOCLENS_TEST_DELAY_DOCX = Join-Path $project 'sample.docx'
  Copy-Item -LiteralPath $Sample -Destination $env:DOCLENS_TEST_DELAY_DOCX
  $env:PRAGTICAL_USERDIR = $user
  $env:DOCLENS_TEST_USERDIR = $user
  $env:DOCLENS_TEST_DELAY_PROFILE_ONLY = '0'
  'dofile(USERDIR .. "/exact_text_delay.lua")' | Set-Content -LiteralPath (Join-Path $user 'init.lua') -Encoding ASCII
  foreach ($case in 'cold','hot','motion','find','find_early','select') {
    $env:DOCLENS_TEST_DELAY_CASE = $case
    $proc = Start-Process -FilePath $exe -ArgumentList ('"' + $project + '"') -WorkingDirectory $project -PassThru
    try {
      if (!$proc.WaitForExit(120000)) { throw "GUI delay test timed out ($case)" }
      $log = Join-Path $user "text-delay-$case.log"
      if (!(Test-Path -LiteralPath $log)) { throw "GUI produced no result ($case)" }
      Get-Content -LiteralPath $log | Write-Host
      if ($proc.ExitCode -ne 0 -or !(Select-String -LiteralPath $log -Pattern '^PASS' -Quiet)) {
        throw "GUI delay test failed ($case, exit $($proc.ExitCode))"
      }
    } finally {
      if (!$proc.HasExited -and $proc.Path -eq $exe) { $proc.Kill(); $proc.WaitForExit() }
    }
  }
} finally {
  foreach ($key in $envKeys) { [Environment]::SetEnvironmentVariable($key, $savedEnv[$key]) }
  if (Test-Path -LiteralPath $portable) { Remove-Item -LiteralPath $portable -Recurse -Force }
}
