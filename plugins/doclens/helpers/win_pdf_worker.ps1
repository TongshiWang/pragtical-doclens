function Get-PdfProfileClock {
  [long]([Diagnostics.Stopwatch]::GetTimestamp() * 1000.0 / [Diagnostics.Stopwatch]::Frequency)
}
$workerEntry = Get-PdfProfileClock
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[Console]::InputEncoding = $utf8NoBom
[Console]::OutputEncoding = $utf8NoBom

Add-Type -AssemblyName System.Runtime.WindowsRuntime

$script:AsTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
  $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
})[0]
$script:AsTaskAction = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
  $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncAction'
})[0]

$null = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
$null = [Windows.Storage.StorageFolder, Windows.Storage, ContentType = WindowsRuntime]
$null = [Windows.Storage.CreationCollisionOption, Windows.Storage, ContentType = WindowsRuntime]
$null = [Windows.Storage.FileAccessMode, Windows.Storage, ContentType = WindowsRuntime]
$null = [Windows.Data.Pdf.PdfDocument, Windows.Data.Pdf, ContentType = WindowsRuntime]
$null = [Windows.Data.Pdf.PdfPageRenderOptions, Windows.Data.Pdf, ContentType = WindowsRuntime]
$null = [Windows.Storage.Streams.InMemoryRandomAccessStream, Windows.Storage.Streams, ContentType = WindowsRuntime]
$null = [Windows.Storage.Streams.DataReader, Windows.Storage.Streams, ContentType = WindowsRuntime]
$null = [Windows.Storage.Streams.IRandomAccessStream, Windows.Storage.Streams, ContentType = WindowsRuntime]

function Await-WinRT {
  param($Op, [Type]$ResultType)
  if ($null -eq $ResultType) {
    $t = $script:AsTaskAction.Invoke($null, @($Op))
    $t.Wait()
  } else {
    $t = $script:AsTaskGeneric.MakeGenericMethod($ResultType).Invoke($null, @($Op))
    $t.Wait()
    return $t.Result
  }
}

function Emit-Event {
  param($Obj)
  $line = $Obj | ConvertTo-Json -Depth 6 -Compress
  [Console]::Out.WriteLine($line)
  [Console]::Out.Flush()
}

function Atomic-MoveFile {
  param([string]$TempPath, [string]$DestPath)
  if (-not (Test-Path -LiteralPath $TempPath)) {
    throw "Temp output file missing: $TempPath"
  }
  $item = Get-Item -LiteralPath $TempPath
  if ($item.Length -le 0) {
    Remove-Item -LiteralPath $TempPath -Force -ErrorAction SilentlyContinue
    throw "Generated empty PNG file: $DestPath"
  }
  if (Test-Path -LiteralPath $DestPath) {
    [System.IO.File]::Delete($DestPath)
  }
  [System.IO.File]::Move($TempPath, $DestPath)
}

# LRU cache of up to 4 open PdfDocument instances keyed by lowercase resolved path + mtime + size
$script:DocCache = New-Object System.Collections.ArrayList
$script:MaxCachedDocs = 4

function Release-CachedEntry {
  param($Entry)
  if ($null -ne $Entry -and $null -ne $Entry.Doc) {
    if ($Entry.Doc -is [System.IDisposable]) {
      try { $Entry.Doc.Dispose() } catch {}
    }
    $Entry.Doc = $null
  }
}

function Close-CachedPdf {
  param([string]$PdfPath)
  if (-not $PdfPath) { return }
  $key = $PdfPath
  try {
    if (Test-Path -LiteralPath $PdfPath) {
      $key = (Resolve-Path -LiteralPath $PdfPath).Path
    }
  } catch {}
  $lowKey = $key.ToLowerInvariant()
  $removed = $false
  for ($i = $script:DocCache.Count - 1; $i -ge 0; $i--) {
    if ($script:DocCache[$i].Key -eq $lowKey) {
      Release-CachedEntry $script:DocCache[$i]
      $script:DocCache.RemoveAt($i)
      $removed = $true
    }
  }
  if ($removed) {
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
  }
}

function Get-CachedPdfDocument {
  param([string]$PdfPath)
  if (-not $PdfPath -or -not (Test-Path -LiteralPath $PdfPath)) {
    throw "PDF file not found: $PdfPath"
  }
  $resolved = (Resolve-Path -LiteralPath $PdfPath).Path
  $lowKey = $resolved.ToLowerInvariant()
  $fi = New-Object System.IO.FileInfo($resolved)
  $sig = "$($fi.LastWriteTimeUtc.Ticks):$($fi.Length)"

  for ($i = 0; $i -lt $script:DocCache.Count; $i++) {
    $entry = $script:DocCache[$i]
    if ($entry.Key -eq $lowKey) {
      if ($entry.Sig -eq $sig -and $null -ne $entry.Doc) {
        $script:DocCache.RemoveAt($i)
        $null = $script:DocCache.Add($entry)
        return @{ Doc = $entry.Doc; LoadMs = 0.0; CacheHit = $true }
      } else {
        Release-CachedEntry $entry
        $script:DocCache.RemoveAt($i)
        [GC]::Collect()
        [GC]::WaitForPendingFinalizers()
        break
      }
    }
  }

  while ($script:DocCache.Count -ge $script:MaxCachedDocs) {
    Release-CachedEntry $script:DocCache[0]
    $script:DocCache.RemoveAt(0)
  }

  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  $sfPdf = Await-WinRT ([Windows.Storage.StorageFile]::GetFileFromPathAsync($resolved)) ([Windows.Storage.StorageFile])
  $pdfDoc = Await-WinRT ([Windows.Data.Pdf.PdfDocument]::LoadFromFileAsync($sfPdf)) ([Windows.Data.Pdf.PdfDocument])
  $sw.Stop()

  $null = $script:DocCache.Add(@{ Key = $lowKey; Sig = $sig; Doc = $pdfDoc })
  return @{ Doc = $pdfDoc; LoadMs = [Math]::Round($sw.Elapsed.TotalMilliseconds, 1); CacheHit = $false }
}

function Get-PdfPageSizes($Pdf, [int]$Count) {
  for ($i = 0; $i -lt $Count; $i++) {
    $page = $Pdf.GetPage([uint32]$i)
    try {
      $size = $page.Size
      [PSCustomObject]@{
        page = $i + 1
        w = [Math]::Round([double]$size.Width, 2)
        h = [Math]::Round([double]$size.Height, 2)
      }
    } finally { $page.Dispose() }
  }
}

function Render-PdfPageToFile {
  param(
    $Page,
    [uint32]$Width,
    [uint32]$Height,
    [string]$PagesDir,
    [string]$PngPath,
    [int]$PageNum
  )
  $opts = New-Object Windows.Data.Pdf.PdfPageRenderOptions
  $opts.DestinationWidth = $Width
  $opts.DestinationHeight = $Height

  $tmpName = ".tmp_${PID}_${PageNum}_" + [Guid]::NewGuid().ToString('N').Substring(0, 6) + ".png"
  $tmpPath = Join-Path $PagesDir $tmpName

  try {
    # Fast path: render directly into InMemoryRandomAccessStream -> atomic disk write
    $memStream = New-Object Windows.Storage.Streams.InMemoryRandomAccessStream
    try {
      Await-WinRT ($Page.RenderToStreamAsync($memStream, $opts)) $null
      $null = Await-WinRT ($memStream.FlushAsync()) ([bool])
      $size = [uint32]$memStream.Size
      if ($size -le 0) { throw 'Empty stream from RenderToStreamAsync' }
      $inputStream = $memStream.GetInputStreamAt(0)
      $reader = New-Object Windows.Storage.Streams.DataReader($inputStream)
      try {
        $loaded = Await-WinRT ($reader.LoadAsync($size)) ([uint32])
        $bytes = New-Object byte[] $loaded
        $reader.ReadBytes($bytes)
        [System.IO.File]::WriteAllBytes($tmpPath, $bytes)
      } finally {
        $reader.Dispose()
        $inputStream.Dispose()
      }
    } finally {
      $memStream.Dispose()
    }
    Atomic-MoveFile -TempPath $tmpPath -DestPath $PngPath
    return
  } catch {
    if (Test-Path -LiteralPath $tmpPath) {
      Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
    }
  }

  # Fallback path: WinRT StorageFolder file write -> atomic move
  $pagesFolder = Await-WinRT ([Windows.Storage.StorageFolder]::GetFolderFromPathAsync($PagesDir)) ([Windows.Storage.StorageFolder])
  $sfPng = Await-WinRT ($pagesFolder.CreateFileAsync($tmpName, [Windows.Storage.CreationCollisionOption]::ReplaceExisting)) ([Windows.Storage.StorageFile])
  $stream = Await-WinRT ($sfPng.OpenAsync([Windows.Storage.FileAccessMode]::ReadWrite)) ([Windows.Storage.Streams.IRandomAccessStream])
  try {
    Await-WinRT ($Page.RenderToStreamAsync($stream, $opts)) $null
    $null = Await-WinRT ($stream.FlushAsync()) ([bool])
  } finally {
    $stream.Dispose()
  }
  Atomic-MoveFile -TempPath $tmpPath -DestPath $PngPath
}

$workerReady = Get-PdfProfileClock
Emit-Event ([PSCustomObject]@{
  event = 'ready'
  worker_pid = $PID
})

while ($null -ne ($line = [Console]::In.ReadLine())) {
  if ([string]::IsNullOrWhiteSpace($line)) { continue }
  $reqId = ''
  try {
    $req = $line | ConvertFrom-Json
    $reqId = [string]$req.id
    $cmd = [string]$req.cmd

    if ($cmd -eq 'ping') {
      Emit-Event ([PSCustomObject]@{ id = $reqId; event = 'done'; ok = $true; worker_pid = $PID })
    }
    elseif ($cmd -eq 'shutdown') {
      Emit-Event ([PSCustomObject]@{ id = $reqId; event = 'done'; ok = $true; bye = $true; worker_pid = $PID })
      break
    }
    elseif ($cmd -eq 'close_pdf') {
      Close-CachedPdf -PdfPath ([string]$req.pdf_path)
      Emit-Event ([PSCustomObject]@{ id = $reqId; event = 'done'; ok = $true; worker_pid = $PID })
    }
    elseif ($cmd -eq 'inspect_pdf') {
      $pdfPath = [string]$req.pdf_path
      $loaded = Get-CachedPdfDocument -PdfPath $pdfPath
      $pdfDoc = $loaded.Doc
      $totalPages = [int]$pdfDoc.PageCount

      $swInsp = [System.Diagnostics.Stopwatch]::StartNew()
      $pageSizes = @(Get-PdfPageSizes $pdfDoc $totalPages)
      $swInsp.Stop()

      Emit-Event ([PSCustomObject]@{
        id = $reqId
        event = 'done'
        ok = $true
        backend = 'pdf_native'
        pdf_path = $pdfPath
        page_count = $totalPages
        page_sizes = $pageSizes
        load_ms = $loaded.LoadMs
        inspect_ms = [Math]::Round($swInsp.Elapsed.TotalMilliseconds, 1)
        worker_pid = $PID
      })
    }
    elseif ($cmd -in 'render_pages','inspect_and_render') {
      $combined = $cmd -eq 'inspect_and_render'
      $received = if ($combined) { Get-PdfProfileClock }
      $pdfPath = [string]$req.pdf_path
      $pagesDir = [string]$req.pages_dir
      $scale = if ($req.scale) { [double]$req.scale } else { 1.5 }
      $targetWidth = if ($req.target_width) { [int]$req.target_width } else { 0 }
      $reqPages = @($req.pages | ForEach-Object { [int]$_ })

      if (-not $pagesDir) { throw 'Missing pages_dir' }
      $null = New-Item -ItemType Directory -Path $pagesDir -Force
      $resolvedPagesDir = (Resolve-Path -LiteralPath $pagesDir).Path

      $loaded = Get-CachedPdfDocument -PdfPath $pdfPath
      $pdfDoc = $loaded.Doc
      $totalPages = [int]$pdfDoc.PageCount

      $pageSizes = $null
      $inspectMs = 0
      if ($combined) {
        if ($totalPages -ne [int]$req.expected_page_count -or $totalPages -lt 1 -or $totalPages -gt 2 -or
            $reqPages.Count -ne 1 -or $reqPages[0] -lt 1 -or $reqPages[0] -gt $totalPages) { throw 'Invalid preview slice' }
        $inspect = [Diagnostics.Stopwatch]::StartNew()
        $pageSizes = @(Get-PdfPageSizes $pdfDoc $totalPages)
        $inspectMs = [Math]::Round($inspect.Elapsed.TotalMilliseconds, 1)
      }
      $swR = [System.Diagnostics.Stopwatch]::StartNew()
      $outPages = @()
      foreach ($pnum in $reqPages) {
        if ($pnum -lt 1 -or $pnum -gt $totalPages) { continue }
        $swP = [System.Diagnostics.Stopwatch]::StartNew()
        $page = $pdfDoc.GetPage([uint32]($pnum - 1))
        try {
          if ($targetWidth -gt 0) {
            $outW = [uint32]([Math]::Min(3200, [Math]::Max(200, $targetWidth)))
            $outH = [uint32]([Math]::Max(1, [Math]::Round($outW * ($page.Size.Height / [Math]::Max(1.0, $page.Size.Width)))))
            $pngName = "zoom_p${pnum}_w${outW}.png"
          } else {
            $outW = [uint32]([Math]::Max(1, [Math]::Round($page.Size.Width * $scale)))
            $outH = [uint32]([Math]::Max(1, [Math]::Round($page.Size.Height * $scale)))
            $pngName = "page_${pnum}.png"
          }
          $pngPath = Join-Path $resolvedPagesDir $pngName
          Render-PdfPageToFile -Page $page -Width $outW -Height $outH -PagesDir $resolvedPagesDir -PngPath $pngPath -PageNum $pnum
          $swP.Stop()

          $pObj = [PSCustomObject]@{
            page = $pnum
            path = $pngPath
            width = [int]$outW
            height = [int]$outH
          }
          $outPages += $pObj

          if (!$combined) {
            Emit-Event ([PSCustomObject]@{
              id = $reqId
              event = 'page'
              page = $pnum
              page_count = $totalPages
              path = $pngPath
              width = [int]$outW
              height = [int]$outH
              render_ms = [Math]::Round($swP.Elapsed.TotalMilliseconds, 1)
            })
          }
        } finally {
          $page.Dispose()
        }
      }
      $swR.Stop()

      Emit-Event ([PSCustomObject]@{
        id = $reqId
        event = 'done'
        ok = $true
        pdf_path = $pdfPath
        page_count = $totalPages
        pages = $outPages
        page_sizes = $pageSizes
        inspect_ms = $inspectMs
        load_ms = $loaded.LoadMs
        profile = $(if ($combined) { @{ entry=$workerEntry; ready=$workerReady; received=$received } })
        render_ms = [Math]::Round($swR.Elapsed.TotalMilliseconds, 1)
        worker_pid = $PID
      })
    }
    else {
      Emit-Event ([PSCustomObject]@{ id = $reqId; event = 'done'; ok = $false; error = "Unknown worker command: $cmd"; worker_pid = $PID })
    }
  } catch {
    Emit-Event ([PSCustomObject]@{ id = $reqId; event = 'done'; ok = $false; error = $_.Exception.Message; worker_pid = $PID })
  }
}

for ($i = $script:DocCache.Count - 1; $i -ge 0; $i--) {
  Release-CachedEntry $script:DocCache[$i]
}
$script:DocCache.Clear()
[GC]::Collect()
[GC]::WaitForPendingFinalizers()
