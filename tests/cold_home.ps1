param(
  [Parameter(Mandatory)][string]$Pragtical,
  [Parameter(Mandatory)][string]$Sample,
  [ValidateRange(0,50)][int]$WarmRuns=10,
  [ValidateRange(0,50)][int]$ColdRuns=8,
  [ValidateRange(0,50)][int]$CacheRuns=3,
  [ValidateRange(0,50)][int]$ReadingBaselineRuns=3,
  [switch]$Lifecycle,
  [switch]$ReportOnly
)
$ErrorActionPreference = 'Stop'
$Pragtical = (Resolve-Path -LiteralPath $Pragtical).Path
$Sample = (Resolve-Path -LiteralPath $Sample).Path
$portable = Join-Path ([IO.Path]::GetTempPath()) ('doclens-home-test-' + [guid]::NewGuid().ToString('N'))
$user = Join-Path $portable 'user'
$project = Join-Path $portable 'project'
$exe = Join-Path $portable 'pragtical.exe'
$keys = 'PRAGTICAL_USERDIR','DOCLENS_TEST_USERDIR','DOCLENS_HOME_DOCX','DOCLENS_HOME_GROUP'
$envBefore = @{}
foreach ($key in $keys) { $envBefore[$key] = [Environment]::GetEnvironmentVariable($key) }
function Get-Identity {
  Get-Process WINWORD,wps,pragtical,soffice,soffice.bin -ErrorAction SilentlyContinue | ForEach-Object {
    '{0}:{1}:{2}' -f $_.Name, $_.Id, $_.StartTime.ToUniversalTime().Ticks
  } | Sort-Object
}
$protected = @(Get-Identity)
$records = [Collections.Generic.List[object]]::new()
function Run-Gui([string]$doc, [string]$group) {
  $env:DOCLENS_HOME_DOCX = $doc
  $env:DOCLENS_HOME_GROUP = $group
  $log = Join-Path $user 'home.log'
  Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
  $proc = Start-Process -FilePath $exe -ArgumentList ('"' + $project + '"') -WorkingDirectory $project -PassThru
  try {
    if (!$proc.WaitForExit(120000)) { throw "GUI cold home timed out ($group)" }
    if (!(Test-Path -LiteralPath $log)) { throw "GUI produced no result ($group)" }
    $lines = @(Get-Content -LiteralPath $log)
    $lines | Write-Host
    if ($proc.ExitCode -ne 0 -or 'PASS' -notin $lines) { throw "GUI cold home failed ($group)" }
    $line = $lines | Where-Object { $_ -like 'SAMPLE *' }
    if ($group -notin 'SEED','LIFECYCLE') {
      $values = @($line.Split(' ',[StringSplitOptions]::RemoveEmptyEntries) | Select-Object -Skip 2 | ForEach-Object {
        [double]::Parse($_,[Globalization.CultureInfo]::InvariantCulture)
      })
      if ($values.Count -ne $(if ($group -in 'A','B') { 7 } else { 1 })) { throw "Incomplete timings: $line" }
      $records.Add(@{group=$group; values=$values})
    }
  } finally {
    if (!$proc.HasExited -and $proc.Path -eq $exe) { $proc.Kill(); $proc.WaitForExit() }
    if (Compare-Object $protected @(Get-Identity)) { throw "Unexpected process identity set: $(Get-Identity)" }
  }
}
function Percentile([double[]]$values,[double]$p) {
  $sorted = @($values | Sort-Object)
  if ($p -eq .5 -and $sorted.Count % 2 -eq 0) {
    return ($sorted[$sorted.Count / 2 - 1] + $sorted[$sorted.Count / 2]) / 2
  }
  return $sorted[[int][Math]::Ceiling($p*$sorted.Count)-1]
}
try {
  $null = New-Item -ItemType Directory -Path $portable, $user, $project, (Join-Path $user 'plugins')
  foreach ($item in 'pragtical.com','pragtical.exe','data','share') {
    Copy-Item -LiteralPath (Join-Path $Pragtical $item) -Destination $portable -Recurse
  }
  $repo = Split-Path -Parent $PSScriptRoot
  Copy-Item -LiteralPath (Join-Path $repo 'plugins/doclens') -Destination (Join-Path $user 'plugins') -Recurse
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'cold_home.lua') -Destination (Join-Path $user 'init.lua')
  $env:PRAGTICAL_USERDIR = $user
  $env:DOCLENS_TEST_USERDIR = $user
  foreach ($batch in @(@('A',$WarmRuns),@('B',$ColdRuns),@('C',$CacheRuns))) {
    for ($i=1; $i -le $batch[1]; $i++) {
      $doc = Join-Path $project ('{0}-{1}.docx' -f $batch[0],$i)
      Copy-Item -LiteralPath $Sample -Destination $doc
      if ($batch[0] -eq 'C') { foreach ($group in 'SEED','HOME','FULL') { Run-Gui $doc $group } }
      else { Run-Gui $doc $batch[0] }
    }
  }
  for ($i=1; $i -le $ReadingBaselineRuns; $i++) {
    $order = if ($i % 2) { 'READING_BASE','READING_ON' } else { 'READING_ON','READING_BASE' }
    foreach ($group in $order) {
      $doc = Join-Path $project ('{0}-{1}.docx' -f $group,$i)
      Copy-Item -LiteralPath $Sample -Destination $doc
      Run-Gui $doc $group
    }
  }
  if ($Lifecycle) {
    $doc = Join-Path $project 'lifecycle.docx'
    Copy-Item -LiteralPath $Sample -Destination $doc
    Run-Gui $doc 'LIFECYCLE'
  }
  $missed = @()
  '[DocLens Cold Start] ms; P50=median, P95=nearest rank'
  foreach ($group in 'A','B','HOME','FULL','READING_BASE','READING_ON') {
    $rows = @($records | Where-Object { $_.group -eq $group })
    if (!$rows.Count) { continue }
    $totals = @($rows | ForEach-Object { $_.values[0] })
    $p50 = Percentile $totals .5
    $p95 = Percentile $totals .95
    '{0,-5} N={1,2} P50={2,7:F1} P95={3,7:F1}' -f $group,$rows.Count,$p50,$p95
    if ($group -in 'A','B' -and ($p50 -gt 4500 -or $p95 -gt 5000)) { $missed += $group }
    for ($i=1; $i -lt $rows[0].values.Count; $i++) {
      $values = @($rows | ForEach-Object { $_.values[$i] })
      '  T{0}->T{1}: mean={2,7:F1}, median={3,7:F1}' -f ($i-1),$i,($values | Measure-Object -Average).Average,(Percentile $values .5)
    }
  }
  if ($missed.Count) {
    $msg = 'Latency target missed: ' + ($missed -join ', ')
    if ($ReportOnly) { Write-Warning $msg } else { throw $msg }
  }
} finally {
  foreach ($key in $keys) { [Environment]::SetEnvironmentVariable($key, $envBefore[$key]) }
  if (Test-Path -LiteralPath $portable) { Remove-Item -LiteralPath $portable -Recurse -Force }
}
