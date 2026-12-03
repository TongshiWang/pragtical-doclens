param(
  [string]$JobFile,
  [string]$ResultFile,
  [string]$Action = 'export_and_render',
  [string]$InputPath,
  [string]$OutPdf,
  [string]$OutDocx,
  [string]$PagesDir,
  [double]$Scale = 1.5,
  [int[]]$PageNumbers,
  [int]$TargetWidth = 0,
  [string]$Backend = 'auto'
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

if ($JobFile) {
  $jobRaw = [System.IO.File]::ReadAllText($JobFile, [System.Text.Encoding]::UTF8)
  $job = $jobRaw | ConvertFrom-Json
  if ($job.action)       { $Action = [string]$job.action }
  if ($job.input_path)   { $InputPath = [string]$job.input_path }
  if ($job.out_pdf)      { $OutPdf = [string]$job.out_pdf }
  if ($job.out_docx)     { $OutDocx = [string]$job.out_docx }
  if ($job.pages_dir)    { $PagesDir = [string]$job.pages_dir }
  if ($job.scale)        { $Scale = [double]$job.scale }
  if ($job.pages)        { $PageNumbers = @($job.pages | ForEach-Object { [int]$_ }) }
  if ($job.target_width) { $TargetWidth = [int]$job.target_width }
  if ($job.backend)      { $Backend = [string]$job.backend }
  if ($job.result_file)  { $ResultFile = [string]$job.result_file }
}

function Emit-Event {
  param($Obj)
  $line = $Obj | ConvertTo-Json -Depth 5 -Compress
  [Console]::Out.WriteLine($line)
  [Console]::Out.Flush()
}

function Emit-Result {
  param($Obj)
  $jsonPretty = $Obj | ConvertTo-Json -Depth 5
  if ($ResultFile) {
    $rDir = Split-Path -Parent $ResultFile
    if ($rDir -and -not (Test-Path -LiteralPath $rDir)) {
      $null = New-Item -ItemType Directory -Path $rDir -Force
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($ResultFile, $jsonPretty, $utf8NoBom)
  }
  Emit-Event $Obj
}

function Fail-Result {
  param([string]$Code, [string]$Message)
  Emit-Result ([PSCustomObject]@{
    event = 'done'
    ok = $false
    code = $Code
    error = $Message
  })
  exit 0
}

function Test-DocxOleMagic {
  param([string]$Path)
  try {
    $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    try {
      $buf = New-Object byte[] 4
      $n = $fs.Read($buf, 0, 4)
      if ($n -eq 4 -and $buf[0] -eq 0xD0 -and $buf[1] -eq 0xCF -and $buf[2] -eq 0x11 -and $buf[3] -eq 0xE0) {
        return $true
      }
      return $false
    } finally {
      $fs.Dispose()
    }
  } catch {
    return $false
  }
}

function Find-LibreOffice {
  $cmd = Get-Command 'soffice' -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  $candidates = @(
    'C:\Program Files\LibreOffice\program\soffice.exe',
    'C:\Program Files (x86)\LibreOffice\program\soffice.exe'
  )
  foreach ($c in $candidates) {
    if (Test-Path -LiteralPath $c) { return $c }
  }
  return $null
}

$script:ExportModeTag = 'unknown'

function Invoke-OfficeComExport {
  param(
    [string]$ProgId,
    [string]$SrcPath,
    [string]$DestPath,
    [int]$Kind # 1 = PDF, 2 = DOCX
  )
  $procName = if ($ProgId -like '*KWPS*' -or $ProgId -like '*Kwps*') { 'wps' } else { 'WINWORD' }
  $beforePids = @((Get-Process -Name $procName -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id))
  $app = $null
  $docs = $null
  $doc = $null
  $spawnedPids = @()

  try {
    $t = [Type]::GetTypeFromProgID($ProgId)
    if ($null -eq $t) { throw "ProgID not registered: $ProgId" }
    $app = [Activator]::CreateInstance($t)
    $afterPids = @((Get-Process -Name $procName -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id))
    $spawnedPids = @($afterPids | Where-Object { $_ -notin $beforePids })

    $app.Visible = $false
    $app.DisplayAlerts = 0
    try { $app.ScreenUpdating = $false } catch {}
    try { $app.AutomationSecurity = 3 } catch {}

    Emit-Event ([PSCustomObject]@{ event = 'stage'; stage = 'exporting_pdf'; indeterminate = $true })

    $docs = $app.Documents
    $doc = $docs.Open($SrcPath, $false, $true, $false)
    if ($Kind -eq 1) {
      # High-fidelity print quality (wdExportOptimizeForPrint = 0), skipping heavy doc structure tags/properties
      try {
        $doc.ExportAsFixedFormat($DestPath, 17, $false, 0, 0, 1, 1, 0, $false, $false, 0, $false, $false, $false)
        $script:ExportModeTag = 'print_fast'
      } catch {
        try {
          $doc.ExportAsFixedFormat($DestPath, 17, $false, 0)
          $script:ExportModeTag = 'print_short'
        } catch {
          $doc.SaveAs2($DestPath, 17)
          $script:ExportModeTag = 'save_as2'
        }
      }
    } else {
      $doc.SaveAs2($DestPath, 16)
      $script:ExportModeTag = 'doc_to_docx'
    }
  }
  finally {
    if ($null -ne $doc) {
      try { $doc.Close(0) } catch {}
      try { [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($doc) } catch {}
    }
    if ($null -ne $docs) {
      try { [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($docs) } catch {}
    }
    if ($null -ne $app) {
      try {
        $nt = $app.NormalTemplate
        $nt.Saved = $true
        [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($nt)
      } catch {}
      try { $app.Quit(0) } catch {}
      try { [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($app) } catch {}
    }
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
  }

  $deadline = [DateTime]::UtcNow.AddSeconds(4)
  while ($spawnedPids.Count -gt 0 -and [DateTime]::UtcNow -lt $deadline) {
    $alive = @((Get-Process -Id $spawnedPids -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id))
    if ($alive.Count -eq 0) { break }
    Start-Sleep -Milliseconds 120
  }
}

function Convert-Document {
  param(
    [string]$SrcPath,
    [string]$DestPath,
    [int]$Kind,
    [string]$PrefBackend
  )

  $order = switch ($PrefBackend) {
    'word'        { @('word') }
    'wps'         { @('wps') }
    'libreoffice' { @('libreoffice') }
    default       { @('word', 'wps', 'libreoffice') }
  }

  $errors = @()
  foreach ($b in $order) {
    if ($b -eq 'word') {
      if ($null -ne [Type]::GetTypeFromProgID('Word.Application')) {
        try {
          Invoke-OfficeComExport -ProgId 'Word.Application' -SrcPath $SrcPath -DestPath $DestPath -Kind $Kind
          if (Test-Path -LiteralPath $DestPath) { return 'word' }
        } catch {
          $errors += "Word COM: $($_.Exception.Message)"
        }
      } else {
        $errors += 'Word COM: not installed'
      }
    }
    elseif ($b -eq 'wps') {
      $prog = $null
      foreach ($p in @('KWPS.Application', 'Kwps.Application')) {
        if ($null -ne [Type]::GetTypeFromProgID($p)) { $prog = $p; break }
      }
      if ($prog) {
        try {
          Invoke-OfficeComExport -ProgId $prog -SrcPath $SrcPath -DestPath $DestPath -Kind $Kind
          if (Test-Path -LiteralPath $DestPath) { return 'wps' }
        } catch {
          $errors += "WPS COM: $($_.Exception.Message)"
        }
      } else {
        $errors += 'WPS COM: not installed'
      }
    }
    elseif ($b -eq 'libreoffice') {
      $soffice = Find-LibreOffice
      if ($soffice) {
        try {
          Emit-Event ([PSCustomObject]@{ event = 'stage'; stage = 'exporting_pdf'; indeterminate = $true })
          $fmt = if ($Kind -eq 1) { 'pdf' } else { 'docx' }
          $outDir = Split-Path -Parent $DestPath
          $tmpOutDir = Join-Path $outDir ('lo_' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
          $null = New-Item -ItemType Directory -Path $tmpOutDir -Force
          try {
            $p = Start-Process -FilePath $soffice -ArgumentList @('--headless', '--norestore', '--convert-to', $fmt, '--outdir', $tmpOutDir, $SrcPath) -NoNewWindow -PassThru -Wait
            if ($p.ExitCode -eq 0) {
              $produced = Get-ChildItem -LiteralPath $tmpOutDir -Filter "*.$fmt" | Select-Object -First 1
              if ($produced) {
                Move-Item -LiteralPath $produced.FullName -Destination $DestPath -Force
                $script:ExportModeTag = 'libreoffice'
                return 'libreoffice'
              }
            }
            $errors += "LibreOffice exited $($p.ExitCode)"
          } finally {
            Remove-Item -LiteralPath $tmpOutDir -Recurse -Force -ErrorAction SilentlyContinue
          }
        } catch {
          $errors += "LibreOffice: $($_.Exception.Message)"
        }
      } else {
        $errors += 'LibreOffice: not installed'
      }
    }
  }

  throw ("No exact-layout converter succeeded. " + ($errors -join '; '))
}

try {
  if (-not $InputPath -or -not (Test-Path -LiteralPath $InputPath)) {
    Fail-Result -Code 'not_found' -Message "Input file not found: $InputPath"
  }
  $resolvedInput = (Resolve-Path -LiteralPath $InputPath).Path
  $ext = [System.IO.Path]::GetExtension($resolvedInput).ToLowerInvariant()

  if ($ext -eq '.docx' -and (Test-DocxOleMagic -Path $resolvedInput)) {
    Fail-Result -Code 'encrypted' -Message 'This .docx file is encrypted / password-protected (OLE container) and cannot be opened without a password.'
  }

  if ($Action -eq 'export_and_render' -or $Action -eq 'doc_to_docx') {
    Emit-Event ([PSCustomObject]@{ event = 'stage'; stage = 'starting'; indeterminate = $true })
  }

  if ($Action -eq 'doc_to_docx') {
    if (-not $OutDocx) { Fail-Result -Code 'bad_args' -Message 'Missing OutDocx' }
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $OutDocx) -Force
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $used = Convert-Document -SrcPath $resolvedInput -DestPath $OutDocx -Kind 2 -PrefBackend $Backend
    $sw.Stop()
    Emit-Result ([PSCustomObject]@{
      event = 'done'
      ok = $true
      backend = $used
      docx_path = $OutDocx
      word_ms = [Math]::Round($sw.Elapsed.TotalMilliseconds, 1)
    })
    exit 0
  }

  $usedBackend = 'pdf_native'
  $wordMs = 0.0
  $pdfToRender = $resolvedInput

  if ($Action -eq 'export_and_render') {
    if (-not $OutPdf) { Fail-Result -Code 'bad_args' -Message 'Missing OutPdf' }
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $OutPdf) -Force
    $swW = [System.Diagnostics.Stopwatch]::StartNew()
    $usedBackend = Convert-Document -SrcPath $resolvedInput -DestPath $OutPdf -Kind 1 -PrefBackend $Backend
    $swW.Stop()
    $wordMs = [Math]::Round($swW.Elapsed.TotalMilliseconds, 1)
    $pdfToRender = $OutPdf
  }
  elseif ($Action -eq 'render_pdf_only') {
    $pdfToRender = if ($OutPdf -and (Test-Path -LiteralPath $OutPdf)) { $OutPdf } else { $resolvedInput }
  }
  elseif ($Action -eq 'render_pages') {
    $pdfToRender = $resolvedInput
  }
  else {
    Fail-Result -Code 'bad_args' -Message "Unknown action: $Action"
  }

  if (-not $PagesDir) { Fail-Result -Code 'bad_args' -Message 'Missing PagesDir' }
  $null = New-Item -ItemType Directory -Path $PagesDir -Force

  Add-Type -AssemblyName System.Runtime.WindowsRuntime
  $asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
  })[0]
  $asTaskAction = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncAction'
  })[0]

  function Await-WinRT {
    param($Op, [Type]$ResultType)
    if ($null -eq $ResultType) {
      $t = $asTaskAction.Invoke($null, @($Op))
      $t.Wait()
    } else {
      $t = $asTaskGeneric.MakeGenericMethod($ResultType).Invoke($null, @($Op))
      $t.Wait()
      return $t.Result
    }
  }

  $null = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
  $null = [Windows.Storage.StorageFolder, Windows.Storage, ContentType = WindowsRuntime]
  $null = [Windows.Storage.CreationCollisionOption, Windows.Storage, ContentType = WindowsRuntime]
  $null = [Windows.Storage.FileAccessMode, Windows.Storage, ContentType = WindowsRuntime]
  $null = [Windows.Data.Pdf.PdfDocument, Windows.Data.Pdf, ContentType = WindowsRuntime]
  $null = [Windows.Data.Pdf.PdfPageRenderOptions, Windows.Data.Pdf, ContentType = WindowsRuntime]

  $swR = [System.Diagnostics.Stopwatch]::StartNew()
  $sfPdf = Await-WinRT ([Windows.Storage.StorageFile]::GetFileFromPathAsync((Resolve-Path -LiteralPath $pdfToRender).Path)) ([Windows.Storage.StorageFile])
  $pdfDoc = Await-WinRT ([Windows.Data.Pdf.PdfDocument]::LoadFromFileAsync($sfPdf)) ([Windows.Data.Pdf.PdfDocument])
  $pagesFolder = Await-WinRT ([Windows.Storage.StorageFolder]::GetFolderFromPathAsync((Resolve-Path -LiteralPath $PagesDir).Path)) ([Windows.Storage.StorageFolder])

  $totalPages = [int]$pdfDoc.PageCount
  $targetList = @()
  if ($Action -eq 'render_pages' -and $PageNumbers -and $PageNumbers.Count -gt 0) {
    foreach ($pn in $PageNumbers) {
      if ($pn -ge 1 -and $pn -le $totalPages) { $targetList += $pn }
    }
  } else {
    for ($p = 1; $p -le $totalPages; $p++) { $targetList += $p }
  }

  if ($Action -ne 'render_pages') {
    Emit-Event ([PSCustomObject]@{
      event = 'stage'
      stage = 'pdf_ready'
      indeterminate = $false
      percent = 0
      page_count = $totalPages
      backend = $usedBackend
      export_mode = $script:ExportModeTag
      pdf_path = $pdfToRender
    })
  }

  $pages = @()
  $doneCount = 0
  $renderCount = [Math]::Max(1, $targetList.Count)

  foreach ($pnum in $targetList) {
    $page = $pdfDoc.GetPage([uint32]($pnum - 1))
    if ($Action -eq 'render_pages' -and $TargetWidth -gt 0) {
      $outW = [uint32]([Math]::Min(3200, [Math]::Max(200, $TargetWidth)))
      $outH = [uint32]([Math]::Max(1, [Math]::Round($outW * ($page.Size.Height / [Math]::Max(1.0, $page.Size.Width)))))
      $pngName = "zoom_p${pnum}_w${outW}.png"
    } else {
      $outW = [uint32]([Math]::Max(1, [Math]::Round($page.Size.Width * $Scale)))
      $outH = [uint32]([Math]::Max(1, [Math]::Round($page.Size.Height * $Scale)))
      $pngName = "page_${pnum}.png"
    }
    $pngPath = Join-Path (Resolve-Path -LiteralPath $PagesDir).Path $pngName

    $opts = New-Object Windows.Data.Pdf.PdfPageRenderOptions
    $opts.DestinationWidth = $outW
    $opts.DestinationHeight = $outH

    $sfPng = Await-WinRT ($pagesFolder.CreateFileAsync($pngName, [Windows.Storage.CreationCollisionOption]::ReplaceExisting)) ([Windows.Storage.StorageFile])
    $stream = Await-WinRT ($sfPng.OpenAsync([Windows.Storage.FileAccessMode]::ReadWrite)) ([Windows.Storage.Streams.IRandomAccessStream])
    try {
      Await-WinRT ($page.RenderToStreamAsync($stream, $opts)) $null
      $null = Await-WinRT ($stream.FlushAsync()) ([bool])
    }
    finally {
      $stream.Dispose()
      $page.Dispose()
    }

    $doneCount++
    $pageObj = [PSCustomObject]@{
      page = $pnum
      path = $pngPath
      width = [int]$outW
      height = [int]$outH
    }
    $pages += $pageObj

    if ($Action -ne 'render_pages') {
      $pct = [int][Math]::Round(100.0 * $doneCount / $renderCount)
      Emit-Event ([PSCustomObject]@{
        event = 'page'
        stage = 'rendering_pages'
        indeterminate = $false
        page = $pnum
        page_count = $totalPages
        path = $pngPath
        width = [int]$outW
        height = [int]$outH
        percent = $pct
      })
    }
  }
  $swR.Stop()

  Emit-Result ([PSCustomObject]@{
    event = 'done'
    ok = $true
    backend = $usedBackend
    export_mode = $script:ExportModeTag
    pdf_path = $pdfToRender
    page_count = $totalPages
    pages = $pages
    word_ms = $wordMs
    render_ms = [Math]::Round($swR.Elapsed.TotalMilliseconds, 1)
  })
}
catch {
  Fail-Result -Code 'convert_error' -Message $_.Exception.Message
}
