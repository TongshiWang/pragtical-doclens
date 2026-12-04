param([Parameter(Mandatory)][string]$StopFile, [Parameter(Mandatory)][string]$RuntimeCacheDir, [ValidateRange(1,60)][int]$IdleSeconds = 60)
$psEntry = [long]([Diagnostics.Stopwatch]::GetTimestamp() * 1000.0 / [Diagnostics.Stopwatch]::Frequency)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'win_render.ps1') -LibraryOnly
$nativeStartup = @{ ps_entry=$psEntry; library_ready=(Get-WordProfileClock) }

$lease = $null
$locked = $false
$runtime = $null
$app = $null
$reader = $null
$job = $null
$ready = $false
try {
  $lease = New-DocLensWordMutex
  try { $locked = $lease.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
  if (!$locked) {
    Emit-Event @{event='leased'; error='A DocLens Word runtime is already active in this user session'}
    return
  }
  $registry = 'SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\WINWORD.EXE'
  $exe = $null
  foreach ($view in 'Registry64','Registry32') {
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', $view)
    try {
      $key = $base.OpenSubKey($registry)
      if ($key) {
        try { $exe = [string]$key.GetValue('') } finally { $key.Dispose() }
      }
    } finally { $base.Dispose() }
    if ($exe) { break }
  }
  if (!$exe -or [IO.Path]::GetFileName($exe) -ine 'WINWORD.EXE' -or ![IO.File]::Exists($exe)) {
    throw 'Word executable unavailable'
  }
  . (Join-Path $PSScriptRoot 'word_runtime_cache.ps1')
  $nativeStartup.assembly_start = Get-WordProfileClock
  $assemblyLoad = Import-DocLensWordRuntime -Source (Join-Path $PSScriptRoot 'word_runtime.cs') -CacheDir $RuntimeCacheDir
  $nativeStartup.assembly_end = Get-WordProfileClock
  $nativeStartup.assembly = $assemblyLoad
  if ([IO.File]::Exists($StopFile)) { return }
  $nativeStartup.spawn_start = Get-WordProfileClock
  $runtime = [DocLensWordRuntime]::new($exe)
  $nativeStartup.spawn_end = Get-WordProfileClock
  $ownedPid = $runtime.Process.Id
  if ($ownedPid -le 0) { throw 'Unable to verify private Word PID' }
  $window = $null
  $startup = [Diagnostics.Stopwatch]::StartNew()
  while ($startup.ElapsedMilliseconds -lt 12000 -and ![IO.File]::Exists($StopFile)) {
    $window = $runtime.FindWindow()
    if ($null -ne $window) { break }
    Start-Sleep -Milliseconds 25
  }
  if ($null -eq $window) { throw 'Private Word document window unavailable' }
  try { $app = $window.Application }
  finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($window) }
  $nativeStartup.bind_end = Get-WordProfileClock
  Enforce-MacroSecurity -App $app -ProgId 'Word.Application'
  $app.Visible = $false
  $app.DisplayAlerts = 0
  $app.ScreenUpdating = $false
  $blank = $app.ActiveDocument
  try { $blank.Close(0) } finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($blank) }
  $nativeStartup.init_end = Get-WordProfileClock
  $reader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.Encoding]::UTF8)
  Emit-Event @{event='ready'; worker_pid=$PID; owned_pid=$ownedPid; assembly=$assemblyLoad}
  $ready = $true
  while (![IO.File]::Exists($StopFile)) {
    $pending = $reader.ReadLineAsync()
    if (!$pending.Wait($IdleSeconds * 1000)) { break }
    $line = $pending.Result
    if ($null -eq $line) { break }
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $job = $line | ConvertFrom-Json
    if ($job.cmd -eq 'shutdown') { break }
    $Action = [string]$job.action
    $kind = if ($Action -eq 'export_pdf') { 1 } elseif ($Action -eq 'doc_to_docx') { 2 } else { 0 }
    $output = if ($kind -eq 1) { $job.out_pdf } elseif ($kind -eq 2) { $job.out_docx }
    if (!$kind -or !$job.input_path -or !$output) { throw 'Invalid Word worker job' }
    $job | Add-Member -NotePropertyName worker_stop -NotePropertyValue $StopFile
    $PreviewEarly = $kind -eq 1 -and $job.preview_early -eq $true
    $path = (Resolve-Path -LiteralPath ([string]$job.input_path)).Path
    $extension = [IO.Path]::GetExtension($path).ToLowerInvariant()
    if ($extension -in '.docx','.docm','.dotx','.dotm' -and (Test-DocxOleMagic -Path $path)) {
      throw "This $extension file is encrypted / password-protected."
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-OfficeComExport -ProgId 'Word.Application' -SrcPath $path -DestPath $output -Kind $kind `
      -WithMarkup ($job.include_markup -eq $true) -PrivateApp $app -PrivatePid $ownedPid -PrivateStartup $nativeStartup
    $sw.Stop()
    Assert-ExportNotCancelled
    $docs = $app.Documents
    try { if ($docs.Count -ne 0) { throw 'Private Word did not close its document' } }
    finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($docs) }
    if ($kind -eq 2) {
      Emit-Event @{event='done'; ok=$true; backend='word'; docx_path=$output}
      continue
    }
    $info = Get-ExportedPdfInfo -Path $output
    Emit-Event @{event='done'; ok=$true; backend='word'; export_mode=$script:ExportModeTag;
      pdf_path=$job.out_pdf; page_count=$info.page_count; page_sizes=$info.page_sizes;
      load_ms=$info.load_ms; inspect_ms=$info.inspect_ms;
      word_ms=[Math]::Round($sw.Elapsed.TotalMilliseconds,1); open_ms=$script:OpenMs;
      export_ms=$script:ExportMs; toc_repair_ms=$script:TocRepairMs;
      anchors_ms=$script:AnchorsMs; anchors=$script:DocAnchors}
  }
} catch {
  Emit-Event @{event=$(if ($ready) { 'done' } else { 'failed' }); ok=$false; error=$_.Exception.Message}
} finally {
  if ($null -ne $app) {
    try {
      $nt = $app.NormalTemplate
      $nt.Saved = $true
      [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($nt)
    } catch {}
    try { $app.Quit(0) } catch {}
    try { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($app) } catch {}
  }
  if ($null -ne $runtime) {
    try { [void]$runtime.Process.WaitForExit(500) } catch {}
    $runtime.Dispose()
  }
  if ($locked) { $lease.ReleaseMutex() }
  if ($lease) { $lease.Dispose() }
}
