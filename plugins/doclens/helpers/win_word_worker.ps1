param([Parameter(Mandatory)][string]$StopFile, [ValidateRange(1,60)][int]$IdleSeconds = 60)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'win_render.ps1') -LibraryOnly

$lease = $null
$locked = $false
$runtime = $null
$app = $null
$reader = $null
$job = $null
$ready = $false
try {
  $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  $lease = [Threading.Mutex]::new($false, "Local\Pragtical.DocLens.Word.$sid")
  try { $locked = $lease.WaitOne(0) } catch [Threading.AbandonedMutexException] { $locked = $true }
  if (!$locked) { throw 'A DocLens Word runtime is already active in this user session' }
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
  Add-Type -Path (Join-Path $PSScriptRoot 'word_runtime.cs')
  if ([IO.File]::Exists($StopFile)) { return }
  $runtime = [DocLensWordRuntime]::new($exe)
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
  Enforce-MacroSecurity -App $app -ProgId 'Word.Application'
  $app.Visible = $false
  $app.DisplayAlerts = 0
  $app.ScreenUpdating = $false
  $blank = $app.ActiveDocument
  try { $blank.Close(0) } finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($blank) }
  $reader = [IO.StreamReader]::new([Console]::OpenStandardInput(), [Text.Encoding]::UTF8)
  Emit-Event @{event='ready'; worker_pid=$PID; owned_pid=$ownedPid}
  $ready = $true
  while (![IO.File]::Exists($StopFile)) {
    $pending = $reader.ReadLineAsync()
    if (!$pending.Wait($IdleSeconds * 1000)) { break }
    $line = $pending.Result
    if ($null -eq $line) { break }
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $job = $line | ConvertFrom-Json
    if ($job.cmd -eq 'shutdown') { break }
    if ($job.action -ne 'export_pdf' -or !$job.input_path -or !$job.out_pdf) { throw 'Invalid Word worker job' }
    $job | Add-Member -NotePropertyName worker_stop -NotePropertyValue $StopFile
    $Action = 'export_pdf'
    $PreviewEarly = $job.preview_early -eq $true
    $path = (Resolve-Path -LiteralPath ([string]$job.input_path)).Path
    $extension = [IO.Path]::GetExtension($path).ToLowerInvariant()
    if ($extension -in '.docx','.docm','.dotx','.dotm' -and (Test-DocxOleMagic -Path $path)) {
      throw "This $extension file is encrypted / password-protected."
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    Invoke-OfficeComExport -ProgId 'Word.Application' -SrcPath $path -DestPath $job.out_pdf -Kind 1 `
      -WithMarkup ($job.include_markup -eq $true) -PrivateApp $app -PrivatePid $ownedPid
    $sw.Stop()
    Assert-ExportNotCancelled
    $info = Get-ExportedPdfInfo -Path $job.out_pdf
    $docs = $app.Documents
    try { if ($docs.Count -ne 0) { throw 'Private Word did not close its document' } }
    finally { [void][Runtime.InteropServices.Marshal]::FinalReleaseComObject($docs) }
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
