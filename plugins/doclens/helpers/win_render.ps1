param(
  [string]$JobFile,
  [string]$ResultFile,
  [string]$Action = 'export_and_render',
  [string]$InputPath,
  [string]$OutPdf,
  [string]$OutDocx,
  [string]$OutPptx,
  [string]$PagesDir,
  [double]$Scale = 1.5,
  [int[]]$PageNumbers,
  [int]$TargetWidth = 0,
  [string]$Backend = 'auto',
  [bool]$IncludeMarkup = $false,
  [bool]$PreviewEarly = $false,
  [switch]$LibraryOnly
)

$script:WordConverterEntry = [long]([Diagnostics.Stopwatch]::GetTimestamp() * 1000.0 / [Diagnostics.Stopwatch]::Frequency)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

if ($JobFile) {
  $jobRaw = [System.IO.File]::ReadAllText($JobFile, [System.Text.Encoding]::UTF8)
  $job = $jobRaw | ConvertFrom-Json
  if ($job.action)                    { $Action = [string]$job.action }
  if ($job.input_path)                { $InputPath = [string]$job.input_path }
  if ($job.out_pdf)                   { $OutPdf = [string]$job.out_pdf }
  if ($job.out_docx)                  { $OutDocx = [string]$job.out_docx }
  if ($job.out_pptx)                  { $OutPptx = [string]$job.out_pptx }
  if ($job.pages_dir)                 { $PagesDir = [string]$job.pages_dir }
  if ($job.scale)                     { $Scale = [double]$job.scale }
  if ($job.pages)                     { $PageNumbers = @($job.pages | ForEach-Object { [int]$_ }) }
  if ($job.target_width)              { $TargetWidth = [int]$job.target_width }
  if ($job.backend)                   { $Backend = [string]$job.backend }
  if ($job.result_file)               { $ResultFile = [string]$job.result_file }
  if ($null -ne $job.include_markup)  { $IncludeMarkup = [bool]$job.include_markup }
  if ($null -ne $job.preview_early)   { $PreviewEarly = [bool]$job.preview_early }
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
    throw "Generated empty output file: $DestPath"
  }
  $destDir = Split-Path -Parent $DestPath
  if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
    $null = New-Item -ItemType Directory -Path $destDir -Force
  }
  if (Test-Path -LiteralPath $DestPath) {
    [System.IO.File]::Delete($DestPath)
  }
  [System.IO.File]::Move($TempPath, $DestPath)
}

function Emit-Result {
  param($Obj)
  $jsonPretty = $Obj | ConvertTo-Json -Depth 6
  if ($ResultFile) {
    $rDir = Split-Path -Parent $ResultFile
    if ($rDir -and -not (Test-Path -LiteralPath $rDir)) {
      $null = New-Item -ItemType Directory -Path $rDir -Force
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    $tmpRes = $ResultFile + '.tmp_' + $PID + '_' + [Guid]::NewGuid().ToString('N').Substring(0, 6)
    [System.IO.File]::WriteAllText($tmpRes, $jsonPretty, $utf8NoBom)
    if (Test-Path -LiteralPath $ResultFile) {
      [System.IO.File]::Delete($ResultFile)
    }
    [System.IO.File]::Move($tmpRes, $ResultFile)
  }
  Emit-Event $Obj
}

function Fail-Result {
  param([string]$Code, [string]$Message, [string[]]$Details)
  Emit-Result ([PSCustomObject]@{
    event = 'done'
    ok = $false
    code = $Code
    error = $Message
    backend_errors = if ($Details) { $Details } else { @() }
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
  foreach ($cmdName in @('soffice.com', 'soffice')) {
    $cmd = Get-Command $cmdName -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source -and (Test-Path -LiteralPath $cmd.Source)) {
      if ($cmd.Source -match 'soffice\.com$') {
        $exeSibling = [System.IO.Path]::ChangeExtension($cmd.Source, '.exe')
        if (Test-Path -LiteralPath $exeSibling) { return $exeSibling }
      }
      return $cmd.Source
    }
  }

  # Registry App Paths & UNO InstallPath
  $regCandidates = @(
    @{ Key = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\soffice.exe'; Prop = '(default)'; AppendExe = $false },
    @{ Key = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\App Paths\soffice.exe'; Prop = '(default)'; AppendExe = $false },
    @{ Key = 'HKLM:\SOFTWARE\LibreOffice\UNO\InstallPath'; Prop = '(default)'; AppendExe = $true },
    @{ Key = 'HKLM:\SOFTWARE\WOW6432Node\LibreOffice\UNO\InstallPath'; Prop = '(default)'; AppendExe = $true }
  )
  foreach ($rc in $regCandidates) {
    try {
      if (Test-Path -LiteralPath $rc.Key) {
        $val = (Get-ItemProperty -LiteralPath $rc.Key -ErrorAction SilentlyContinue).($rc.Prop)
        if ($val) {
          $p = [string]$val
          if ($rc.AppendExe) { $p = Join-Path $p 'soffice.exe' }
          if (Test-Path -LiteralPath $p) { return $p }
        }
      }
    } catch {}
  }

  # Fresh User / Machine PATH from Registry (catches D:\LibreOffice\program before parent process restart)
  $envSources = @(
    @{ Root = [Microsoft.Win32.Registry]::CurrentUser; Sub = 'Environment' },
    @{ Root = [Microsoft.Win32.Registry]::LocalMachine; Sub = 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment' }
  )
  foreach ($es in $envSources) {
    try {
      $k = $es.Root.OpenSubKey($es.Sub, $false)
      if ($k) {
        try {
          $raw = [string]$k.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::None)
          foreach ($dir in ($raw -split ';')) {
            $d = $dir.Trim().Trim('"')
            if (-not $d) { continue }
            $cand = Join-Path $d 'soffice.exe'
            if (Test-Path -LiteralPath $cand) { return $cand }
          }
        } finally {
          $k.Close()
        }
      }
    } catch {}
  }

  foreach ($drv in @('C:', 'D:', 'E:', 'F:')) {
    foreach ($rel in @('Program Files\LibreOffice\program\soffice.exe', 'Program Files (x86)\LibreOffice\program\soffice.exe', 'LibreOffice\program\soffice.exe')) {
      $c = "$drv\$rel"
      if (Test-Path -LiteralPath $c) { return $c }
    }
  }
  return $null
}

function Format-WinProcessArg {
  param([string]$Arg)
  if ($null -eq $Arg) { return '""' }
  if ($Arg -eq '') { return '""' }
  if ($Arg -notmatch '[\s"\t]') { return $Arg }
  $escaped = [regex]::Replace($Arg, '(\\+)"', '$1$1\"')
  $escaped = [regex]::Replace($escaped, '(\\+)$', '$1$1')
  return '"' + $escaped + '"'
}

$script:ExportModeTag = 'unknown'
$script:OpenMs = 0.0
$script:ExportMs = 0.0
$script:AnchorsMs = 0.0
$script:TocRepairMs = 0.0
$script:DocAnchors = @()
$script:BackendErrors = @()

# Do not infer a heading from a chapter number alone. Keep the entire visible
# title, including punctuation, and require a unique main-story paragraph.
function Normalize-TocTitle {
  param([string]$Text)
  return ($Text.Normalize([Text.NormalizationForm]::FormKC) -replace '[\p{Cc}\p{Cf}\s]+', ' ').Trim()
}

# Read each TOC as a single snapshot rather than querying every nested field's
# Code, Paragraphs, Range and Style across the Word process boundary.
function Get-WordTocPageRefs {
  param($Doc, $Range)
  try { [xml]$xml = [string]$Range.WordOpenXML } catch { $xml = $null }
  if (-not $xml -or -not $xml.DocumentElement) {
    # Some Word-compatible COM servers do not expose WordOpenXML. Preserve
    # their field-based discovery, but still use the bulk target locator.
    $levels = @{}
    foreach ($level in 1..9) {
      try { $levels[[string]$Doc.Styles.Item(-19 - $level).NameLocal] = $level } catch {}
    }
    foreach ($field in $Range.Fields) {
      if ([int]$field.Type -ne 37 -or $field.Locked) { continue }
      $code = $field.Code
      if ([string]$code.Text -notmatch '^\s*PAGEREF\s+"?(_Toc[a-z0-9_]+)"?(?:\s|$)') { continue }
      $name = $Matches[1]
      $p = $code.Paragraphs.Item(1).Range
      $prefix = $Doc.Range([int]$p.Start, ([int]$code.Start - 1))
      $title = Normalize-TocTitle (([string]$prefix.Text -split '[\r\n]')[-1])
      if (-not $title) { continue }
      $level = 1
      try {
        $localName = [string]$field.Result.Style.NameLocal
        if ($levels.ContainsKey($localName)) { $level = $levels[$localName] }
      } catch {}
      [PSCustomObject]@{ Name=$name; Title=$title; Level=$level }
    }
    return
  }
  $ns = [Xml.XmlNamespaceManager]::new($xml.NameTable)
  $w = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main'
  $ns.AddNamespace('w', $w)
  foreach ($row in $xml.SelectNodes('//w:document/w:body//w:p', $ns)) {
    $level = 1
    $style = $row.SelectSingleNode('w:pPr/w:pStyle/@w:val', $ns)
    if ($style -and $style.Value -match '^TOC([1-9])$') { $level = [int]$Matches[1] }
    $visible = [Text.StringBuilder]::new()
    $fields = [System.Collections.Generic.Stack[object]]::new()
    foreach ($node in $row.SelectNodes('.//w:t|.//w:tab|.//w:br|.//w:instrText|.//w:fldChar', $ns)) {
      if ($node.LocalName -eq 'fldChar') {
        switch ($node.GetAttribute('fldCharType', $w)) {
          'begin' {
            $fields.Push(@{ Prefix = $visible.ToString(); Code = [Text.StringBuilder]::new()
                Locked = $node.GetAttribute('fldLock', $w) -in @('true', '1', 'on'); Result = $false })
          }
          'separate' { if ($fields.Count) { $fields.Peek().Result = $true } }
          'end' {
            if (-not $fields.Count) { continue }
            $field = $fields.Pop()
            if (-not $field.Locked -and $field.Code.ToString() -match '^\s*PAGEREF\s+"?(_Toc[a-z0-9_]+)"?(?:\s|$)') {
              $name = $Matches[1]
              $title = Normalize-TocTitle $field.Prefix
              if ($title) { [PSCustomObject]@{ Name = $name; Title = $title; Level = $level } }
            }
          }
        }
      } elseif ($node.LocalName -eq 'instrText') {
        if ($fields.Count -and -not $fields.Peek().Result) { [void]$fields.Peek().Code.Append($node.InnerText) }
      } elseif (-not $fields.Count -or $fields.Peek().Result) {
        if ($node.LocalName -eq 't') { [void]$visible.Append($node.InnerText) }
        else { [void]$visible.Append(' ') }
      }
    }
  }
}

# Range.Text reads the main story in bulk. A cell end is emitted as CR+BEL
# but occupies one Word character position. Check the resulting length against
# Word's coordinates, then ask COM to validate only actual title candidates.
function Get-WordTocPositions {
  param($Doc, $Range, [int]$DocEnd, $Tocs, $Titles, $Budget)
  $candidates = @{}
  $start = 0
  $intervals = @($Tocs | Sort-Object Start) + @([PSCustomObject]@{Start=$DocEnd; End=$DocEnd})
  foreach ($toc in $intervals) {
    if ($start -lt $toc.Start) {
      $Range.SetRange($start, $toc.Start)
      $snapshot = ([string]$Range.Text).Replace(([string][char]13 + [char]7), [string][char]13)
      if ($snapshot.Length -ne $toc.Start - $start) { return $null }
      $offset = $start
      foreach ($line in $snapshot.Split([char]13)) {
        $title = Normalize-TocTitle $line
        if ($title -and $Titles.ContainsKey($title)) {
          if (-not $candidates.ContainsKey($title)) { $candidates[$title] = [System.Collections.Generic.List[object]]::new() }
          $candidates[$title].Add(@{ Start=$offset; End=$offset+$line.Length; Edge=$offset -eq $start -or $offset+$line.Length -eq $toc.Start })
        }
        $offset += $line.Length + 1
      }
    }
    $start = [Math]::Max($start, $toc.End)
  }
  $positions = @{}
  if ($candidates.Count -eq 0) { return $positions }
  # Snapshot small table collections once. Range.Information(wdWithInTable)
  # can trigger layout, so reserve it for atypical documents with many tables.
  $tables = $Doc.Tables
  $tableRanges = $null
  if ($tables.Count -le 32) {
    $tableRanges = @(foreach ($table in $tables) {
      $r = $table.Range
      @{ Start=[int]$r.Start; End=[int]$r.End }
    })
  }
  foreach ($title in $candidates.Keys) {
    foreach ($hit in $candidates[$title]) {
      if ($Budget.ElapsedMilliseconds -gt 2500) { return $null }
      # Boundary ranges may contain only part of a paragraph. Verify those
      # with Find instead; never bookmark a substring or a misaligned range.
      if ($hit.Edge) { return $null }
      $inTable = $false
      if ($null -ne $tableRanges) {
        foreach ($r in $tableRanges) {
          if ($hit.Start -lt $r.End -and $hit.End -gt $r.Start) { $inTable = $true; break }
        }
      }
      if ($inTable) { continue }
      # Include both paragraph boundaries to catch unexpected differences
      # between the text snapshot and Word's character positions.
      $Range.SetRange($hit.Start - 1, $hit.End + 1)
      $full = [string]$Range.Text
      if ($full -notmatch '^\r\a?([^\r\a]+)\r\a?$') { return $null }
      $text = $Matches[1]
      if ((Normalize-TocTitle $text) -ne $title) { return $null }
      if ($null -eq $tableRanges) {
        $Range.SetRange($hit.Start, $hit.Start)
        if ($Range.Information(12)) { continue } # wdWithInTable
      }
      $positions[$title] = if ($positions.ContainsKey($title)) { $false } else {
        @{ Start=$hit.Start; Text=$text }
      }
    }
  }
  return $positions
}

function Find-WordTocPositions {
  param($Body, [int]$DocEnd, $Ranges, $Keys, $Budget)
  $positions = @{}
  $f = $body.Find
  $f.ClearFormatting()
  $f.Forward = $true
  $f.Wrap = 0 # wdFindStop
  $f.Format = $false
  $f.MatchCase = $true
  $f.MatchWholeWord = $false
  $f.MatchWildcards = $false
  $f.MatchSoundsLike = $false
  $f.MatchAllWordForms = $false
  foreach ($title in $keys.Keys) {
    if ($Budget.ElapsedMilliseconds -gt 2500) { return $null }
    $spellings = $keys[$title]
    if ($spellings.Count -eq 0 -or $spellings.Count -gt 8) { continue }
    $position = -1
    $matchedText = $null
    $ambiguous = $false
    foreach ($line in $spellings) {
      $needle = $line.Replace('^', '^^').Replace("`t", '^t').Replace("`v", '^l')
      if (-not $needle -or $needle.Length -gt 255 -or $needle -match '[\p{Cc}]') { $ambiguous = $true; break }
      $body.SetRange(0, $docEnd)
      $f.Text = $needle
      $prev = -1
      while ($f.Execute()) {
        if ($Budget.ElapsedMilliseconds -gt 2500) { return } # never repair a partially checked document
        $pos = [int]$body.Start
        if ($pos -le $prev) { $ambiguous = $true; break }
        $prev = $pos
        $next = $pos + 1
        $insideToc = $false
        foreach ($r in $ranges) {
          if ($pos -ge $r.Start -and $pos -lt $r.End) {
            $insideToc = $true
            $next = $r.End
            break
          }
        }
        if (-not $insideToc) {
          $p = $body.Paragraphs.Item(1).Range
          $text = [string]$p.Text
          if ((Normalize-TocTitle $text) -eq $title -and -not $p.Information(12)) {
            $start = [int]$p.Start
            $pEnd = [int]$p.End
            $overlap = $false
            foreach ($r in $ranges) {
              if ($start -lt $r.End -and $pEnd -gt $r.Start) { $overlap = $true; break }
            }
            if (-not $overlap) {
              if ($position -ge 0 -and $start -ne $position) { $ambiguous = $true; break }
              $position = $start
              $matchedText = $text
            }
          }
        }
        if ($next -ge $docEnd) { break }
        $body.SetRange($next, $docEnd)
      }
      if ($ambiguous) { break }
    }
    if (-not $ambiguous -and $position -ge 0) { $positions[$title] = @{ Start=$position; Text=$matchedText } }
  }
  return $positions
}

function Repair-WordTocPageRefs {
  param($Doc)
  $tocs = $Doc.TablesOfContents
  if ($tocs.Count -eq 0) { return }
  $tocRanges = [System.Collections.Generic.List[object]]::new()
  $entries = @{}
  $keys = @{}
  foreach ($toc in $tocs) {
    $range = $toc.Range
    $tocRanges.Add($range)
    foreach ($row in (Get-WordTocPageRefs -Doc $Doc -Range $range)) {
      if (-not $entries.ContainsKey($row.Name)) {
        $entries[$row.Name] = $row
      } elseif ($entries[$row.Name] -and $entries[$row.Name].Title -ne $row.Title) {
        $entries[$row.Name] = $false # conflicting TOC rows cannot identify a target
      }
    }
  }
  if ($entries.Count -eq 0) { return }
  $bookmarks = $Doc.Bookmarks
  $existing = $null
  if ($entries.Count -ge 12) {
    # Broken TOCs often have many references and almost no bookmarks. In that
    # case read the small name set once, including hidden _Toc bookmarks.
    try {
      $oldShowHidden = $bookmarks.ShowHidden
      try {
        $bookmarks.ShowHidden = $true
        if ($bookmarks.Count -le 8) {
          $existing = @{}
          foreach ($mark in $bookmarks) { $existing[[string]$mark.Name] = $true }
        }
      } finally { $bookmarks.ShowHidden = $oldShowHidden }
    } catch { $existing = $null }
  }
  foreach ($name in @($entries.Keys)) {
    $row = $entries[$name]
    if (-not $row -or ($null -ne $existing -and $existing.ContainsKey($name)) -or
        ($null -eq $existing -and $bookmarks.Exists($name))) {
      $entries.Remove($name)
    } elseif (-not $keys.ContainsKey($row.Title)) {
      $keys[$row.Title] = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    }
  }
  if ($keys.Count -eq 0) { return }

  $ranges = @(foreach ($r in $tocRanges) {
    [PSCustomObject]@{ Start = [int]$r.Start; End = [int]$r.End }
  })
  $body = $Doc.Content
  $docEnd = [int]$body.End
  if ($docEnd -gt 4MB) { return }
  $target = $body.Duplicate
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $positions = Get-WordTocPositions -Doc $Doc -Range $target -DocEnd $docEnd -Tocs $ranges -Titles $keys -Budget $sw
  if ($null -eq $positions) {
    # Some Word stories elide fields or hidden text. Fall back to native Find
    # only for the original spellings of whole paragraphs in the snapshot.
    foreach ($line in ([string]$body.Text -split '[\r\a]')) {
      $title = Normalize-TocTitle $line
      if ($title -and $keys.ContainsKey($title)) { [void]$keys[$title].Add($line.Trim()) }
    }
    $positions = Find-WordTocPositions -Body $body -DocEnd $docEnd -Ranges $ranges -Keys $keys -Budget $sw
    if ($null -eq $positions) { return }
  }

  $repairs = [System.Collections.Generic.List[object]]::new()
  foreach ($row in $entries.Values) {
    if (-not $row) { continue }
    $hit = $positions[$row.Title]
    if (-not $hit) { continue }
    try {
      $target.SetRange($hit.Start, $hit.Start)
      $null = $bookmarks.Add($row.Name, $target)
      $repairs.Add([PSCustomObject]@{ Start = $hit.Start; Text = $hit.Text; Level = $row.Level })
    } catch {}
  }
  # ExportAsFixedFormat paginates before resolving PAGEREF. Do not separately
  # repaginate or update a nested field (which can rebuild the whole TOC).
  return $repairs
}

# Locate only one paragraph; do not enumerate all headings or match a TOC row.
function Get-WordPreviewFocus {
  param($Doc, $TocRepairs, $Focus, [int]$TotalPages)
  $page = 1
  $yRatio = 0.0
  if ($null -ne $Focus.focus_page) {
    $page = [int]$Focus.focus_page
    $yRatio = [double]$Focus.focus_y_ratio
  } elseif ($null -ne $Focus.focus_ratio) {
    $ratio = [Math]::Min(1.0, [Math]::Max(0.0, [double]$Focus.focus_ratio))
    $page = [int][Math]::Floor(1.5 + $ratio * ($TotalPages - 1))
  }
  if ($Focus.focus_heading) {
    try {
      $title = Normalize-TocTitle ([string]$Focus.focus_heading)
      $range = $Doc.Content
      $docEnd = [int]$range.End
      $pos = -1
      foreach ($repair in $TocRepairs) {
        if ((Normalize-TocTitle $repair.Text) -eq $title) { $pos = [int]$repair.Start; break }
      }
      if ($pos -lt 0 -and $title -and $title.Length -le 250) {
        $tocRanges = @(foreach ($toc in $Doc.TablesOfContents) { $toc.Range })
        $find = $range.Find
        $find.ClearFormatting()
        $find.Text = $title.Replace('^', '^^')
        $find.Forward = $true
        $find.Wrap = 0 # wdFindStop
        $find.Format = $false
        $find.MatchWildcards = $false
        $find.MatchCase = $false
        $budget = [Diagnostics.Stopwatch]::StartNew()
        for ($i = 0; $i -lt 16 -and $budget.ElapsedMilliseconds -lt 250 -and $find.Execute(); $i++) {
          $start = [int]$range.Start
          $next = [Math]::Max($start + 1, [int]$range.End)
          $inToc = $false
          foreach ($tocRange in $tocRanges) {
            if ($start -ge $tocRange.Start -and $start -lt $tocRange.End) {
              $next = [int]$tocRange.End
              $inToc = $true
              break
            }
          }
          if (-not $inToc -and -not $range.Information(12)) {
            $para = $range.Paragraphs.Item(1).Range
            if ((Normalize-TocTitle ([string]$para.Text)) -eq $title) { $pos = [int]$para.Start; break }
          }
          if ($next -ge $docEnd) { break }
          $range.SetRange($next, $docEnd)
        }
      }
      if ($pos -ge 0) {
        $range.SetRange($pos, $pos)
        $hitPage = [int]$range.Information(3) # wdActiveEndPageNumber (physical page)
        if ($hitPage -ge 1 -and $hitPage -le $TotalPages) {
          $page = $hitPage
          $yRatio = 0.0
          $pageHeight = [double]$range.PageSetup.PageHeight
          if ($pageHeight -gt 1 -and $pageHeight -lt 9999999) { $yRatio = [double]$range.Information(6) / $pageHeight }
        }
      }
    } catch {} # Optional optimization; a failed lookup must not break export.
  }
  return @{ Page = [Math]::Min($TotalPages, [Math]::Max(1, $page)); Y = [Math]::Min(1.0, [Math]::Max(0.0, $yRatio)) }
}

function Assert-ExportNotCancelled {
  if (($job.cancel_file -and [IO.File]::Exists([string]$job.cancel_file)) -or
      ($job.worker_stop -and [IO.File]::Exists([string]$job.worker_stop))) { throw 'Export cancelled' }
}

# Prove a field-free cover before a real next-page section boundary in
# ordinary OOXML. Unknown structures (including header/footer references on
# the cover) keep repair-before-preview. Page numbers saved in XML are stale.
function Test-WordDetachedCover {
  param([string]$Path)
  try {
    if (!('DocLensWordCover' -as [type])) {
      if (!$job.runtime_cache_dir) { return $false }
      . (Join-Path $PSScriptRoot 'word_runtime_cache.ps1')
      $null = Import-DocLensWordRuntime -Source (Join-Path $PSScriptRoot 'word_runtime.cs') -CacheDir $job.runtime_cache_dir
    }
    return [DocLensWordCover]::IsDetached($Path)
  } catch { return $false }
}

function Get-WordSliceFocus {
  if (!$job.focus_file) { return $job }
  if ([IO.File]::Exists([string]$job.focus_file)) {
    try { return ([IO.File]::ReadAllText([string]$job.focus_file, [Text.Encoding]::UTF8) | ConvertFrom-Json) }
    catch { return $null }
  }
}

function Get-WordProfileClock {
  return [long]([Diagnostics.Stopwatch]::GetTimestamp() * 1000.0 / [Diagnostics.Stopwatch]::Frequency)
}

function Wait-WordPreviewDraw {
  if (!$job.draw_ack) { return }
  $wait = [Diagnostics.Stopwatch]::StartNew()
  while (![IO.File]::Exists([string]$job.draw_ack) -and $wait.ElapsedMilliseconds -lt 3000) {
    Assert-ExportNotCancelled
    Start-Sleep -Milliseconds 15
  }
}

function Publish-WordPreviewSlice {
  param($Doc, $TocRepairs, [int]$Item, [bool]$DetachedCover, $Profile)
  if (!$job.slice_pdf) { return $false }
  $path = [string]$job.slice_pdf
  $tmp = $path + '.part.pdf'
  try {
    $focus = Get-WordSliceFocus
    if (!$focus) { return $false }
    $isHomepage = $focus.home -eq $true
    $provisional = $isHomepage -and $DetachedCover
    $count = if ($provisional) { 1 } else { [int]$Doc.ComputeStatistics(2) }
    if (!$provisional -and $count -le 3) { return $false }
    if ($isHomepage) {
      $target = @{ Page=1; Y=0 }
      $from = $to = 1
    } else {
      $target = Get-WordPreviewFocus -Doc $Doc -TocRepairs $TocRepairs -Focus $focus -TotalPages $count
      $from = [int][Math]::Min($target.Page, $count - 1)
      $to = $from + 1
    }
    # P0 found no consistent OnScreen gain. Keep Print so the raster can be
    # reused without a quality shift when the authoritative PDF arrives.
    if ($Profile) { $Profile.t3 = Get-WordProfileClock }
    $Doc.ExportAsFixedFormat($tmp, 17, $false, 0, 3, $from, $to, $Item, $false, $false, 0, $false, $false, $false)
    Atomic-MoveFile -TempPath $tmp -DestPath $path
    if ($Profile) { $Profile.t4 = Get-WordProfileClock }
    Emit-Event @{
      event = 'stage'; stage = 'pdf_slice_published'; backend = 'word'; slice_pdf = $path
      slice_from = $from; slice_to = $to; total_pages = $count; provisional = $provisional
      target_page = $target.Page; target_y_ratio = $target.Y; home = $isHomepage; profile = $Profile
    }
    return $true
  } catch {
    # Full export is still useful even when slicing fails.
    return $false
  } finally {
    Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
  }
}

function Get-WordHeadingAnchors {
  param($Doc, $TocRepairs)
  $swA = [System.Diagnostics.Stopwatch]::StartNew()
  $raw = New-Object System.Collections.ArrayList
  $seenPos = @{}
  $maxAnchors = 200
  $docEnd = 0
  try { $docEnd = [int]$Doc.Content.End } catch { return ,@() }
  if ($docEnd -le 0) { return ,@() }

  $pageHeight = 0.0
  try { $pageHeight = [double]$Doc.PageSetup.PageHeight } catch {}
  $addAnchor = {
    param($RangeObj, [int]$Lvl, $Repair)
    if ($raw.Count -ge $maxAnchors) { return $false }
    try {
      $pos = if ($Repair) { [int]$Repair.Start } else { [int]$RangeObj.Start }
      if ($seenPos.ContainsKey($pos)) { return $true }
      $txt = if ($Repair) { [string]$Repair.Text } else { [string]$RangeObj.Text }
      $txt = ($txt -replace "[\r\n\a\v\x00-\x1F]+", " ").Trim()
      if (-not $txt) { return $true }
      if ($txt.Length -gt 120) { $txt = $txt.Substring(0, 120) }
      if ($Repair) {
        $ptRng = $RangeObj
        $ptRng.SetRange($pos, $pos)
      } else {
        $ptRng = $RangeObj.Duplicate
        $ptRng.Collapse(1) # wdCollapseStart
      }
      $pg = [int]$ptRng.Information(3) # wdActiveEndPageNumber
      $yPt = [double]$ptRng.Information(6) # wdVerticalPositionRelativeToPage
      $pgH = $pageHeight
      if ($pgH -le 1.0 -or $pgH -ge 9999999) { # wdUndefined for mixed page heights
        $pgH = 792.0
        try {
          $h = [double]$ptRng.PageSetup.PageHeight
          if ($h -gt 1.0 -and $h -lt 9999999) { $pgH = $h }
        } catch {}
      }
      $yRatio = [Math]::Round([Math]::Min(1.0, [Math]::Max(0.0, $yPt / $pgH)), 4)
      $seenPos[$pos] = $true
      [void]$raw.Add([PSCustomObject]@{
        char_pos = $pos
        level = $Lvl
        text = $txt
        page = [Math]::Max(1, $pg)
        y_ratio = $yRatio
      })
    } catch {}
    return ($raw.Count -lt $maxAnchors)
  }

  $styles = @(@(-2, 1), @(-3, 2), @(-4, 3), @(-5, 4))
  foreach ($pair in $styles) {
    if ($swA.ElapsedMilliseconds -ge 1500 -or $raw.Count -ge $maxAnchors) { break }
    $styleId = [int]$pair[0]
    $lvl = [int]$pair[1]
    try {
      $styleObj = $Doc.Styles.Item($styleId)
      if ($null -eq $styleObj) { continue }
      $rng = $Doc.Content
      $f = $rng.Find
      $f.ClearFormatting()
      $f.Style = $styleObj
      $f.Text = ""
      $f.Forward = $true
      $f.Wrap = 0 # wdFindStop
      $f.Format = $true
      $prevStart = -1
      while ($swA.ElapsedMilliseconds -lt 1500 -and $raw.Count -lt $maxAnchors -and $f.Execute()) {
        $s = [int]$rng.Start
        $e = [int]$rng.End
        if ($s -le $prevStart) { break }
        $prevStart = $s
        $cont = & $addAnchor $rng $lvl
        if (-not $cont) { break }
        $nextStart = [Math]::Max($s + 1, $e)
        if ($nextStart -ge $docEnd) { break }
        $rng.SetRange($nextStart, $docEnd)
      }
    } catch {}
  }

  if ($raw.Count -lt 2 -and $TocRepairs.Count -gt 0) {
    $target = $Doc.Content
    foreach ($repair in $TocRepairs) {
      try {
        if (-not (& $addAnchor $target ([int]$repair.Level) $repair)) { break }
      } catch {}
    }
  }
  elseif ($raw.Count -lt 2 -and $swA.ElapsedMilliseconds -lt 1200) {
    try {
      $pCount = [int]$Doc.Paragraphs.Count
      if ($pCount -le 400) {
        foreach ($p in $Doc.Paragraphs) {
          if ($swA.ElapsedMilliseconds -ge 1500 -or $raw.Count -ge $maxAnchors) { break }
          try {
            $ol = [int]$p.OutlineLevel
            if ($ol -ge 1 -and $ol -le 6) {
              $cont = & $addAnchor $p.Range $ol
              if (-not $cont) { break }
            }
          } catch {}
        }
      }
    } catch {}
  }

  $swA.Stop()
  $script:AnchorsMs = [Math]::Round($swA.Elapsed.TotalMilliseconds, 1)
  $sorted = @($raw | Sort-Object -Property char_pos)
  $out = New-Object System.Collections.ArrayList
  foreach ($a in $sorted) {
    [void]$out.Add([PSCustomObject]@{
      level = $a.level
      text = $a.text
      page = $a.page
      y_ratio = $a.y_ratio
    })
  }
  return ,$out.ToArray()
}

function Get-ComServerBinary {
  param([string]$ProgId)
  try {
    $progKey = [Microsoft.Win32.Registry]::ClassesRoot.OpenSubKey("$ProgId\CLSID")
    $clsid = $null
    if ($progKey) {
      $clsid = [string]$progKey.GetValue('')
      $progKey.Dispose()
    }
    $sub = if ($clsid) { "CLSID\$clsid\LocalServer32" } else { "$ProgId\LocalServer32" }
    foreach ($view in @('Registry64', 'Registry32')) {
      $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', $view)
      $k = $base.OpenSubKey("SOFTWARE\Classes\$sub")
      if ($k) { $v = [string]$k.GetValue(''); $k.Dispose(); $base.Dispose(); if ($v) { return $v } }
      $base.Dispose()
    }
    # HKEY_CLASSES_ROOT merges HKCU overrides over HKLM (where WPS often hijacks Word.Application)
    $merged = [Microsoft.Win32.Registry]::ClassesRoot.OpenSubKey("CLSID\$clsid\LocalServer32")
    if (-not $merged) { $merged = [Microsoft.Win32.Registry]::ClassesRoot.OpenSubKey("$ProgId\LocalServer32") }
    if ($merged) { $v = [string]$merged.GetValue(''); $merged.Dispose(); return $v }
  } catch {}
  return ''
}

function Test-IsWpsComTarget {
  param([string]$ProgId, [string]$AppPath)
  if ($ProgId -match '(?i)WPS') { return $true }
  $serverBin = Get-ComServerBinary $ProgId
  if ($serverBin -match '(?i)[\\/]wps\.exe|wpsoffice') { return $true }
  if ($AppPath -and $AppPath -match '(?i)wps') { return $true }
  return $false
}

function Enforce-MacroSecurity {
  param(
    $App,
    [string]$ProgId
  )
  [bool]$isMsOffice = ($ProgId -eq 'Word.Application' -or $ProgId -eq 'PowerPoint.Application') -and (-not (Test-IsWpsComTarget -ProgId $ProgId -AppPath ([string]$App.Path)))
  try {
    $App.AutomationSecurity = 3
    $actual = [string]$App.AutomationSecurity
    if ($isMsOffice -and $actual -ne '3' -and $actual -ne 'msoAutomationSecurityForceDisable') {
      throw "AutomationSecurity verification mismatch (expected 3/ForceDisable, got '$actual')"
    }
  } catch {
    if ($isMsOffice) {
      throw "Refusing to open document: failed to enforce AutomationSecurity=3 on $ProgId ($($_.Exception.Message))"
    }
  }
}

function Get-ComProcessNames {
  param(
    [string]$ProgId,
    [ValidateSet('word', 'powerpoint')]
    [string]$Family
  )
  if ($ProgId -like '*KWPS*' -or $ProgId -like '*Kwps*' -or $ProgId -like '*KWPP*' -or $ProgId -like '*Kwpp*') {
    # WPS 12 Prometheus mode runs KWPP under a wps.exe host + wpp.exe child worker (and KWPS under two wps.exe processes).
    return ,@('wps', 'wpp')
  }
  if ($Family -eq 'powerpoint') { return ,@('POWERPNT') }
  return ,@('WINWORD')
}

function Get-ComProcessSnapshot {
  param([string[]]$ProcessNames)
  return ,@((Get-Process -Name $ProcessNames -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id))
}

function Resolve-OwnedComPid {
  param([int[]]$SpawnedPids)
  if (-not $SpawnedPids -or $SpawnedPids.Count -eq 0) { return 0 }
  if ($SpawnedPids.Count -eq 1) { return [int]$SpawnedPids[0] }
  try {
    $idSet = @{}
    foreach ($spid in $SpawnedPids) { $idSet[[int]$spid] = $true }
    $procs = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue | Where-Object { $idSet.ContainsKey([int]$_.ProcessId) })
    $roots = @($procs | Where-Object { -not $idSet.ContainsKey([int]$_.ParentProcessId) })
    if ($roots.Count -eq 1) { return [int]$roots[0].ProcessId }
    $prom = @($procs | Where-Object { $_.CommandLine -match '/prometheus|/Automation|-Embedding' })
    if ($prom.Count -ge 1) { return [int]$prom[0].ProcessId }
  } catch {}
  return [int]$SpawnedPids[0]
}

function Wait-ComProcessesExit {
  param(
    [int[]]$SpawnedPids,
    [int]$TimeoutSeconds = 4
  )
  $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
  while ($SpawnedPids.Count -gt 0 -and [DateTime]::UtcNow -lt $deadline) {
    $alive = @((Get-Process -Id $SpawnedPids -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Id))
    if ($alive.Count -eq 0) { break }
    Start-Sleep -Milliseconds 120
  }
}

function New-DocLensWordMutex {
  $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  return [Threading.Mutex]::new($false, "Local\Pragtical.DocLens.Word.$sid")
}

function Invoke-OfficeComExport {
  param(
    [string]$ProgId,
    [string]$SrcPath,
    [string]$DestPath,
    [int]$Kind, # 1 = PDF, 2 = DOCX
    [bool]$WithMarkup = $false,
    $PrivateApp = $null,
    [int]$PrivatePid = 0,
    $PrivateStartup = $null
  )
  $script:DocAnchors = @()
  $script:AnchorsMs = 0.0
  $isWpsTarget = ($null -eq $PrivateApp) -and (Test-IsWpsComTarget -ProgId $ProgId -AppPath '')
  $trackProgId = if ($isWpsTarget) { 'KWPS.Application' } else { $ProgId }
  $procNames = Get-ComProcessNames -ProgId $trackProgId -Family 'word'
  $beforePids = if ($null -eq $PrivateApp) { Get-ComProcessSnapshot -ProcessNames $procNames } else { @() }
  if ($isWpsTarget -or $ProgId -like '*WPS*') {
    # Only an interactive desktop WPS window must never be automated. Headless
    # /Automation processes left by other tools or our own prior jobs do not block.
    $visibleWps = @(Get-Process -Name wps -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowHandle -ne 0 })
    if ($visibleWps.Count -gt 0) {
      throw 'Refusing to automate a running desktop WPS instance (visible window detected)'
    }
  }
  $app = $null
  $docs = $null
  $doc = $null
  $spawnedPids = @()
  $wordLease = $null
  $wordLocked = $false

  [string]$destDir = Split-Path -Parent $DestPath
  if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
    $null = New-Item -ItemType Directory -Path $destDir -Force
  }
  [string]$destExt = [System.IO.Path]::GetExtension($DestPath)
  [string]$tmpDest = [System.IO.Path]::Combine($destDir, ('doclens_tmp_' + [Guid]::NewGuid().ToString('N').Substring(0, 8) + $destExt))

  try {
    if ($null -ne $PrivateApp) {
      if ($ProgId -ne 'Word.Application' -or $PrivatePid -le 0) { throw 'Invalid private Word runtime' }
      $app = $PrivateApp
      $ownedPid = $PrivatePid
    } else {
      if ($ProgId -eq 'Word.Application') {
        $wordLease = New-DocLensWordMutex
        try { $wordLocked = $wordLease.WaitOne(0) } catch [Threading.AbandonedMutexException] { $wordLocked = $true }
        if (!$wordLocked) { throw 'A DocLens Word runtime is already active in this user session' }
        $beforePids = Get-ComProcessSnapshot -ProcessNames $procNames
      }
      $t = [Type]::GetTypeFromProgID($ProgId)
      if ($null -eq $t) { throw "ProgID not registered: $ProgId" }
      if ($job.profile) {
        $activate = @{ ps_entry=$script:WordConverterEntry; bind_start=(Get-WordProfileClock) }
        $wallAtActivation = [DateTime]::UtcNow
      }
      $app = [Activator]::CreateInstance($t)
      if ($activate) { $activate.bind_end = Get-WordProfileClock }
      $afterPids = Get-ComProcessSnapshot -ProcessNames $procNames
      $spawnedPids = @($afterPids | Where-Object { $_ -notin $beforePids })
      $ownedPid = Resolve-OwnedComPid -SpawnedPids $spawnedPids
      # Real Microsoft Word is a single-use COM server; WPS Prometheus spawns a host
      # plus helper worker processes, and Word.Application may itself point to WPS.
      if ($isWpsTarget -and $ProgId -eq 'Word.Application') {
        $procNames = Get-ComProcessNames -ProgId 'KWPS.Application' -Family 'word'
        $afterPids = Get-ComProcessSnapshot -ProcessNames $procNames
        $spawnedPids = @($afterPids | Where-Object { $_ -notin $beforePids })
        $ownedPid = Resolve-OwnedComPid -SpawnedPids $spawnedPids
      }
      if ($ownedPid -le 0 -or ($ProgId -eq 'Word.Application' -and -not $isWpsTarget -and $spawnedPids.Count -ne 1)) {
        $spawnedPids = @()
        throw 'Could not verify a private Office automation instance'
      }
      if ($activate) {
        try {
          $offset = ((Get-Process -Id $ownedPid).StartTime.ToUniversalTime() - $wallAtActivation).TotalMilliseconds
          if ($offset -ge -2 -and $offset -le $activate.bind_end - $activate.bind_start + 2) {
            $activate.spawn_end = $activate.bind_start + [long][Math]::Max(0, $offset)
          }
        } catch {}
      }
      $app.Visible = $false
      $app.DisplayAlerts = 0
      try { $app.ScreenUpdating = $false } catch {}
    }
    Assert-ExportNotCancelled
    Enforce-MacroSecurity -App $app -ProgId $ProgId
    $profile = if ($job.profile) {
      @{ t1=(Get-WordProfileClock); warm=($null -ne $PrivateApp); startup=$(if ($PrivateStartup) { $PrivateStartup } else { $activate }) }
    }

    Emit-Event ([PSCustomObject]@{
      event = 'stage'
      stage = 'exporting_pdf'
      indeterminate = $true
      owned_com_pid = $ownedPid
    })

    $docs = $app.Documents
    $swOpen = [System.Diagnostics.Stopwatch]::StartNew()
    $doc = $docs.Open([string]$SrcPath, $false, $true, $false)
    $swOpen.Stop()
    if ($profile) { $profile.t2 = Get-WordProfileClock }
    $script:OpenMs = [Math]::Round($swOpen.Elapsed.TotalMilliseconds, 1)
    Assert-ExportNotCancelled

    $swExp = [System.Diagnostics.Stopwatch]::StartNew()
    $script:TocRepairMs = 0.0
    if ($Kind -eq 1) {
      $tocRepairs = @()
      $ext = [IO.Path]::GetExtension($SrcPath).ToLowerInvariant()
      $canSlice = $PreviewEarly -and $Action -eq 'export_pdf' -and $ProgId -eq 'Word.Application' -and $job.slice_pdf
      $needsRepair = $ext -in '.doc','.docx'
      if ($job.wait_for_home_draw -and $ProgId -eq 'Word.Application') { Wait-WordPreviewDraw }
      [int]$itemVal = if ($WithMarkup) { 7 } else { 0 }
      $desiredTag = if ($WithMarkup) { 'print_markup' } else { 'print_fast' }
      $cover = $false
      if ($canSlice -and !$WithMarkup -and $ext -eq '.docx' -and (Get-WordSliceFocus).home -eq $true) {
        if ($profile) { $xmlClock = [Diagnostics.Stopwatch]::StartNew() }
        $proven = Test-WordDetachedCover -Path $SrcPath
        if ($profile) { $profile.cover_xml_ms = [Math]::Round($xmlClock.Elapsed.TotalMilliseconds, 1) }
        if ($proven) {
          if ($profile) { $comClock = [Diagnostics.Stopwatch]::StartNew() }
          # SectionStart 2 is a physical next-page boundary. Keep the Word
          # check even if the OOXML prefix by itself looks like a cover.
          try { $cover = $doc.Sections.Count -gt 1 -and [int]$doc.Sections.Item(2).PageSetup.SectionStart -eq 2 } catch {}
          if ($profile) { $profile.cover_com_ms = [Math]::Round($comClock.Elapsed.TotalMilliseconds, 1) }
        }
      }
      Assert-ExportNotCancelled
      if ($cover -and (Publish-WordPreviewSlice -Doc $doc -TocRepairs $tocRepairs -Item $itemVal -DetachedCover $true -Profile $profile)) {
        Wait-WordPreviewDraw
        $canSlice = $false
      }
      Assert-ExportNotCancelled
      if ($needsRepair) {
        # Read-only open: temporary repairs are never saved back.
        $swToc = [Diagnostics.Stopwatch]::StartNew()
        try { $tocRepairs = @(Repair-WordTocPageRefs -Doc $doc) } catch {}
        $script:TocRepairMs = [Math]::Round($swToc.Elapsed.TotalMilliseconds, 1)
      }
      Assert-ExportNotCancelled
      if ($canSlice -and (Publish-WordPreviewSlice -Doc $doc -TocRepairs $tocRepairs -Item $itemVal -Profile $profile)) {
        Wait-WordPreviewDraw
      }
      Assert-ExportNotCancelled
      try {
        # wdExportFormatPDF = 17, OptimizeFor = 0 (print), Item = 0 (content) or 7 (with markup)
        $doc.ExportAsFixedFormat([string]$tmpDest, 17, $false, 0, 0, 1, 1, [int]$itemVal, $false, $false, 0, $false, $false, $false)
        $script:ExportModeTag = $desiredTag
      } catch {
        try {
          $doc.ExportAsFixedFormat([string]$tmpDest, 17, $false, 0)
          $script:ExportModeTag = if ($WithMarkup) { 'print_short_nomarkup' } else { 'print_short' }
        } catch {
          $doc.SaveAs2([string]$tmpDest, 17)
          $script:ExportModeTag = 'save_as2'
        }
      }
    } else {
      try {
        $doc.SaveAs2([string]$tmpDest, 16)
      } catch {
        $doc.SaveAs([string]$tmpDest, 12)
      }
      $script:ExportModeTag = 'doc_to_docx'
    }
    $swExp.Stop()
    $script:ExportMs = [Math]::Round($swExp.Elapsed.TotalMilliseconds, 1)

    Assert-ExportNotCancelled
    $published = $false
    if ($PreviewEarly -and $Action -eq 'export_pdf' -and $Kind -eq 1 -and
        $ProgId -eq 'Word.Application' -and $script:ExportModeTag -ne 'save_as2') {
      # ExportAsFixedFormat has closed the PDF. Publish it before optional
      # anchor extraction and COM teardown; SaveAs2 still needs Doc.Close.
      Atomic-MoveFile -TempPath $tmpDest -DestPath $DestPath
      $published = $true
      Emit-Event ([PSCustomObject]@{ event = 'stage'; stage = 'pdf_published'; backend = 'word'; export_mode = $script:ExportModeTag })
    }

    if ($Kind -eq 1) {
      try {
        $script:DocAnchors = Get-WordHeadingAnchors -Doc $doc -TocRepairs $tocRepairs
      } catch {
        $script:DocAnchors = @()
      }
    }

    # Close before moving an unpublished file: SaveAs2 can keep it open.
    if ($null -ne $doc) {
      try { $doc.Close(0) } catch {}
      try { [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($doc) } catch {}
      $doc = $null
    }

    if (-not $published) { Atomic-MoveFile -TempPath $tmpDest -DestPath $DestPath }
  }
  finally {
    if ($null -ne $doc) {
      try { $doc.Close(0) } catch {}
      try { [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($doc) } catch {}
    }
    if ($null -ne $docs) {
      try { [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($docs) } catch {}
    }
    if ($null -ne $app -and $null -eq $PrivateApp) {
      # Only suppress NormalTemplate and quit when we confirmed a private COM instance
      if ($spawnedPids.Count -gt 0) {
        try {
          $nt = $app.NormalTemplate
          $nt.Saved = $true
          [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($nt)
        } catch {}
        try { $app.Quit(0) } catch {}
      }
      try { [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($app) } catch {}
    }
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    try {
      if (Test-Path -LiteralPath $tmpDest) {
        Remove-Item -LiteralPath $tmpDest -Force -ErrorAction SilentlyContinue
      }
      Wait-ComProcessesExit -SpawnedPids $spawnedPids
    } finally {
      if ($wordLocked) { $wordLease.ReleaseMutex() }
      if ($wordLease) { $wordLease.Dispose() }
    }
  }
}

function Invoke-PowerPointComExport {
  param(
    [string]$ProgId,
    [string]$SrcPath,
    [string]$DestPath,
    [int]$Kind # 1 = PDF, 3 = PPTX
  )
  $script:DocAnchors = @()
  $script:AnchorsMs = 0.0
  $procNames = Get-ComProcessNames -ProgId $ProgId -Family 'powerpoint'
  $beforePids = Get-ComProcessSnapshot -ProcessNames $procNames
  if ($ProgId -like '*WPP*' -and $beforePids.Count -gt 0) {
    throw 'Refusing to automate a running desktop WPS instance'
  }
  $app = $null
  $presentations = $null
  $pres = $null
  $spawnedPids = @()

  [string]$destDir = Split-Path -Parent $DestPath
  if ($destDir -and -not (Test-Path -LiteralPath $destDir)) {
    $null = New-Item -ItemType Directory -Path $destDir -Force
  }
  [string]$destExt = [System.IO.Path]::GetExtension($DestPath)
  [string]$tmpDest = [System.IO.Path]::Combine($destDir, ('doclens_tmp_' + [Guid]::NewGuid().ToString('N').Substring(0, 8) + $destExt))

  try {
    $t = [Type]::GetTypeFromProgID($ProgId)
    if ($null -eq $t) { throw "ProgID not registered: $ProgId" }
    $app = [Activator]::CreateInstance($t)
    $afterPids = Get-ComProcessSnapshot -ProcessNames $procNames
    $spawnedPids = @($afterPids | Where-Object { $_ -notin $beforePids })
    $ownedPid = Resolve-OwnedComPid -SpawnedPids $spawnedPids
    if ($ProgId -like '*WPP*' -and $ownedPid -le 0) {
      throw 'Could not verify a private WPS presentation instance'
    }

    # PowerPoint throws if Visible = $false; PpAlertLevel.ppAlertsNone = 1 (0 is invalid and leaves alerts enabled)
    try { $app.DisplayAlerts = 1 } catch {}
    Enforce-MacroSecurity -App $app -ProgId $ProgId

    Emit-Event ([PSCustomObject]@{
      event = 'stage'
      stage = 'exporting_pdf'
      indeterminate = $true
      owned_com_pid = $ownedPid
    })

    $presentations = $app.Presentations
    $swOpen = [System.Diagnostics.Stopwatch]::StartNew()
    $pres = $presentations.Open([string]$SrcPath, -1, 0, 0)
    $swOpen.Stop()
    $script:OpenMs = [Math]::Round($swOpen.Elapsed.TotalMilliseconds, 1)

    $swExp = [System.Diagnostics.Stopwatch]::StartNew()
    if ($Kind -eq 1) {
      try {
        # ppSaveAsPDF = 32 works cleanly via late-bound PowerShell COM (ExportAsFixedFormat can reject int boxing)
        $pres.SaveAs([string]$tmpDest, 32)
        $script:ExportModeTag = 'ppt_saveas_pdf'
      } catch {
        # ppFixedFormatTypePDF = 2
        $pres.ExportAsFixedFormat([string]$tmpDest, 2)
        $script:ExportModeTag = 'ppt_fixed_format'
      }
    } else {
      # ppSaveAsOpenXMLPresentation = 24
      $pres.SaveAs([string]$tmpDest, 24)
      $script:ExportModeTag = 'pres_to_pptx'
    }
    $swExp.Stop()
    $script:ExportMs = [Math]::Round($swExp.Elapsed.TotalMilliseconds, 1)

    # Close presentation BEFORE moving $tmpDest because SaveAs switches the active open handle onto $tmpDest
    if ($null -ne $pres) {
      try { $pres.Close() } catch {}
      try { [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($pres) } catch {}
      $pres = $null
    }

    Atomic-MoveFile -TempPath $tmpDest -DestPath $DestPath
  }
  finally {
    if ($null -ne $pres) {
      try { $pres.Close() } catch {}
      try { [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($pres) } catch {}
    }
    if ($null -ne $presentations) {
      try { [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($presentations) } catch {}
    }
    if ($null -ne $app) {
      if ($spawnedPids.Count -gt 0) {
        try { $app.Quit() } catch {}
      }
      try { [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($app) } catch {}
    }
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    [GC]::Collect()
    [GC]::WaitForPendingFinalizers()
    if (Test-Path -LiteralPath $tmpDest) {
      Remove-Item -LiteralPath $tmpDest -Force -ErrorAction SilentlyContinue
    }
  }

  Wait-ComProcessesExit -SpawnedPids $spawnedPids
}

function Stop-PrivateProcessTree {
  param([System.Diagnostics.Process]$Process)
  if (-not $Process.HasExited) {
    try { $null = & "$env:SystemRoot\System32\taskkill.exe" /PID $Process.Id /T /F 2>$null } catch {}
    $null = $Process.WaitForExit(3000)
  }
}

function Invoke-LibreOfficeTocExport {
  param($Soffice, $Source, $TempDir, $ProfileUri, $Destination)
  $program = Split-Path -Parent $Soffice
  $python = Join-Path $program 'python.exe'
  $helper = Join-Path $PSScriptRoot 'lo_toc_export.py'
  if (-not ((Test-Path -LiteralPath $python) -and (Test-Path -LiteralPath (Join-Path $program 'pyuno.pyd')) -and
      (Test-Path -LiteralPath $helper))) { return $false }
  $pdf = Join-Path $TempDir 'uno.pdf'
  $anchorFile = Join-Path $TempDir 'anchors.json'
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $python
  $items = @('-I', $helper, $Soffice, $Source, $pdf, $ProfileUri, $anchorFile)
  $psi.Arguments = (($items | ForEach-Object { Format-WinProcessArg $_ }) -join ' ')
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $p = [Diagnostics.Process]::Start($psi)
  try {
    # Report only this isolated child tree; cancellation must never kill a user's LO.
    Emit-Event ([PSCustomObject]@{ event = 'stage'; stage = 'exporting_pdf'; indeterminate = $true; owned_com_pid = $p.Id })
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(45000) -or $p.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $pdf)) { return $false }
    $docMeta = [IO.File]::ReadAllText($anchorFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
    Atomic-MoveFile -TempPath $pdf -DestPath $Destination
    $script:DocAnchors = @($docMeta.anchors)
    return $true
  } finally {
    Stop-PrivateProcessTree -Process $p
    $p.Dispose()
    if (Test-Path -LiteralPath $pdf) { Remove-Item -LiteralPath $pdf -Force -ErrorAction SilentlyContinue }
  }
}

function Convert-Document {
  param(
    [string]$SrcPath,
    [string]$DestPath,
    [int]$Kind,
    [string]$PrefBackend,
    [bool]$WithMarkup = $false
  )

  $srcExt = [System.IO.Path]::GetExtension($SrcPath).ToLowerInvariant()
  $isPres = ($Kind -eq 3) -or ($srcExt -in @('.pptx', '.ppt', '.ppsx', '.pps', '.odp'))
  $isWpsDoc = ($srcExt -in @('.wps', '.wpt'))

  if ($isPres) {
    $order = switch ($PrefBackend) {
      'word'        { @('powerpoint') }
      'powerpoint'  { @('powerpoint') }
      'wps'         { @('wps_pres') }
      'libreoffice' { @('libreoffice') }
      default       { if ($srcExt -eq '.odp') { @('powerpoint', 'libreoffice') } else { @('powerpoint', 'wps_pres', 'libreoffice') } }
    }
  } else {
    $order = switch ($PrefBackend) {
      'word'        { @('word') }
      'wps'         { @('wps') }
      'libreoffice' { @('libreoffice') }
      default       { if ($isWpsDoc) { @('wps', 'libreoffice', 'word') } elseif ($srcExt -eq '.odt') { @('word', 'libreoffice') } else { @('word', 'wps', 'libreoffice') } }
    }
  }

  $script:BackendErrors = @()
  foreach ($b in $order) {
    Assert-ExportNotCancelled
    if ($b -eq 'word') {
      if ($null -ne [Type]::GetTypeFromProgID('Word.Application')) {
        try {
          Invoke-OfficeComExport -ProgId 'Word.Application' -SrcPath $SrcPath -DestPath $DestPath -Kind $Kind -WithMarkup $WithMarkup
          if (Test-Path -LiteralPath $DestPath) { return 'word' }
          $script:BackendErrors += 'Word COM: output file missing after export'
        } catch {
          $script:BackendErrors += "Word COM: $($_.Exception.Message)"
        }
      } else {
        $script:BackendErrors += 'Word COM: not installed'
      }
    }
    elseif ($b -eq 'wps') {
      if ($srcExt -eq '.odt') {
        $script:BackendErrors += "WPS Writer COM: .odt hangs headlessly; use exact_backend='auto', 'libreoffice', or 'word'."
        continue
      }
      $prog = $null
      foreach ($p in @('KWPS.Application', 'Kwps.Application')) {
        if ($null -ne [Type]::GetTypeFromProgID($p)) { $prog = $p; break }
      }
      if ($prog) {
        try {
          Invoke-OfficeComExport -ProgId $prog -SrcPath $SrcPath -DestPath $DestPath -Kind $Kind -WithMarkup $WithMarkup
          if (Test-Path -LiteralPath $DestPath) { return 'wps' }
          $script:BackendErrors += 'WPS COM: output file missing after export'
        } catch {
          $script:BackendErrors += "WPS COM: $($_.Exception.Message)"
        }
      } else {
        $script:BackendErrors += 'WPS COM: not installed'
      }
    }
    elseif ($b -eq 'powerpoint') {
      if ($null -ne [Type]::GetTypeFromProgID('PowerPoint.Application')) {
        try {
          Invoke-PowerPointComExport -ProgId 'PowerPoint.Application' -SrcPath $SrcPath -DestPath $DestPath -Kind $Kind
          if (Test-Path -LiteralPath $DestPath) { return 'powerpoint' }
          $script:BackendErrors += 'PowerPoint COM: output file missing after export'
        } catch {
          $script:BackendErrors += "PowerPoint COM: $($_.Exception.Message)"
        }
      } else {
        $script:BackendErrors += 'PowerPoint COM: not installed'
      }
    }
    elseif ($b -eq 'wps_pres') {
      if ($srcExt -eq '.odp') {
        $script:BackendErrors += "WPS Presentation COM: .odp conversion is unsupported headlessly; use exact_backend='auto', 'libreoffice', or 'powerpoint'."
        continue
      }
      $prog = $null
      foreach ($p in @('KWPP.Application', 'Kwpp.Application')) {
        if ($null -ne [Type]::GetTypeFromProgID($p)) { $prog = $p; break }
      }
      if ($prog) {
        try {
          Invoke-PowerPointComExport -ProgId $prog -SrcPath $SrcPath -DestPath $DestPath -Kind $Kind
          if (Test-Path -LiteralPath $DestPath) { return 'wps' }
          $script:BackendErrors += 'WPS Presentation COM: output file missing after export'
        } catch {
          $script:BackendErrors += "WPS Presentation COM: $($_.Exception.Message)"
        }
      } else {
        $script:BackendErrors += 'WPS Presentation COM: not installed'
      }
    }
    elseif ($b -eq 'libreoffice') {
      $soffice = Find-LibreOffice
      if ($soffice) {
        try {
          Emit-Event ([PSCustomObject]@{ event = 'stage'; stage = 'exporting_pdf'; indeterminate = $true; owned_com_pid = 0 })
          $fmt = if ($Kind -eq 1) { 'pdf' } elseif ($Kind -eq 3) { 'pptx' } else { 'docx' }
          $outDir = Split-Path -Parent $DestPath
          $tag = [Guid]::NewGuid().ToString('N').Substring(0, 8)
          [string]$tmpOutDir = [System.IO.Path]::Combine($outDir, ('lo_' + $tag))
          # Keep LibreOffice UserInstallation short in TEMP; long cache paths exceed Windows MAX_PATH inside the profile.
          [string]$loProfileDir = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), ('dl_lo_' + $tag))
          $null = New-Item -ItemType Directory -Path $tmpOutDir -Force
          $null = New-Item -ItemType Directory -Path $loProfileDir -Force
          try {
            $loProfileUri = ([System.Uri]$loProfileDir).AbsoluteUri
            if ($Kind -eq 1 -and $srcExt -in @('.doc', '.docx')) {
              $swUno = [Diagnostics.Stopwatch]::StartNew()
              try {
                if (Invoke-LibreOfficeTocExport -Soffice $soffice -Source $SrcPath -TempDir $tmpOutDir -ProfileUri $loProfileUri -Destination $DestPath) {
                  $script:ExportMs = [Math]::Round($swUno.Elapsed.TotalMilliseconds, 1)
                  $script:ExportModeTag = 'libreoffice_uno'
                  return 'libreoffice'
                }
              } catch {}
            }
            $argItems = @(
              '--headless',
              '--norestore',
              '--nofirststartwizard',
              "-env:UserInstallation=$loProfileUri",
              '--convert-to', $fmt,
              '--outdir', $tmpOutDir,
              $SrcPath
            )
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $soffice
            $psi.Arguments = (($argItems | ForEach-Object { Format-WinProcessArg $_ }) -join ' ')
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true

            $swExp = [System.Diagnostics.Stopwatch]::StartNew()
            $p = New-Object System.Diagnostics.Process
            $p.StartInfo = $psi
            $null = $p.Start()
            Emit-Event ([PSCustomObject]@{ event = 'stage'; stage = 'exporting_pdf'; indeterminate = $true; owned_com_pid = $p.Id })
            $outTask = $p.StandardOutput.ReadToEndAsync()
            $errTask = $p.StandardError.ReadToEndAsync()
            if (-not $p.WaitForExit(120000)) {
              Stop-PrivateProcessTree -Process $p
              $p.Dispose()
              $swExp.Stop()
              $script:BackendErrors += 'LibreOffice timed out after 120s'
            } else {
              $swExp.Stop()
              $script:ExportMs = [Math]::Round($swExp.Elapsed.TotalMilliseconds, 1)
              try { $null = $outTask.Wait(2000); $null = $errTask.Wait(2000) } catch {}
              $exitCode = $p.ExitCode
              $p.Dispose()
              if ($exitCode -eq 0) {
                $produced = Get-ChildItem -LiteralPath $tmpOutDir -Filter "*.$fmt" | Select-Object -First 1
                if ($produced) {
                  Atomic-MoveFile -TempPath $produced.FullName -DestPath $DestPath
                  $script:ExportModeTag = 'libreoffice'
                  return 'libreoffice'
                }
              }
              $errSummary = if ($errTask.IsCompletedSuccessfully -and $errTask.Result) { ($errTask.Result.Trim() -replace '[\r\n]+', ' ') } else { '' }
              if ($errSummary.Length -gt 240) { $errSummary = $errSummary.Substring(0, 240) }
              $script:BackendErrors += ("LibreOffice exited $exitCode" + $(if ($errSummary) { ": $errSummary" } else { '' }))
            }
          } finally {
            Remove-Item -LiteralPath $tmpOutDir -Recurse -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $loProfileDir -Recurse -Force -ErrorAction SilentlyContinue
          }
        } catch {
          $script:BackendErrors += "LibreOffice: $($_.Exception.Message)"
        }
      } else {
        $script:BackendErrors += 'LibreOffice: not installed'
      }
    }
  }

  throw ("No exact-layout converter succeeded. " + ($script:BackendErrors -join '; '))
}

function Init-WinRTPdf {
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
}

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

function Get-ExportedPdfInfo {
  param([string]$Path)
  if (!$script:AsTaskGeneric) { Init-WinRTPdf }
  $swLoad = [Diagnostics.Stopwatch]::StartNew()
  $sf = Await-WinRT ([Windows.Storage.StorageFile]::GetFileFromPathAsync((Resolve-Path -LiteralPath $Path).Path)) ([Windows.Storage.StorageFile])
  $pdf = Await-WinRT ([Windows.Data.Pdf.PdfDocument]::LoadFromFileAsync($sf)) ([Windows.Data.Pdf.PdfDocument])
  $loadMs = [Math]::Round($swLoad.Elapsed.TotalMilliseconds, 1)
  $swInspect = [Diagnostics.Stopwatch]::StartNew()
  $sizes = @(for ($i=0; $i -lt $pdf.PageCount; $i++) {
    $page = $pdf.GetPage([uint32]$i)
    try {
      @{page=$i+1; w=[Math]::Round([double]$page.Size.Width,2); h=[Math]::Round([double]$page.Size.Height,2)}
    } finally { $page.Dispose() }
  })
  return @{page_count=$sizes.Count; page_sizes=$sizes; load_ms=$loadMs; inspect_ms=[Math]::Round($swInspect.Elapsed.TotalMilliseconds,1)}
}

if ($LibraryOnly) { return }

try {
  if (-not $InputPath -or -not (Test-Path -LiteralPath $InputPath)) {
    Fail-Result -Code 'not_found' -Message "Input file not found: $InputPath"
  }
  $resolvedInput = (Resolve-Path -LiteralPath $InputPath).Path
  $ext = [System.IO.Path]::GetExtension($resolvedInput).ToLowerInvariant()

  if ($ext -in @('.docx', '.docm', '.dotx', '.dotm', '.pptx', '.ppsx') -and (Test-DocxOleMagic -Path $resolvedInput)) {
    Fail-Result -Code 'encrypted' -Message ("This $ext file is encrypted / password-protected (OLE container) and cannot be opened without a password.")
  }

  if ($Action -eq 'export_and_render' -or $Action -eq 'export_pdf' -or $Action -eq 'doc_to_docx' -or $Action -eq 'pres_to_pptx') {
    Emit-Event ([PSCustomObject]@{ event = 'stage'; stage = 'starting'; indeterminate = $true })
  }

  if ($Action -eq 'doc_to_docx') {
    if (-not $OutDocx) { Fail-Result -Code 'bad_args' -Message 'Missing OutDocx' }
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $OutDocx) -Force
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $used = Convert-Document -SrcPath $resolvedInput -DestPath $OutDocx -Kind 2 -PrefBackend $Backend -WithMarkup $false
    $sw.Stop()
    Emit-Result ([PSCustomObject]@{
      event = 'done'
      ok = $true
      backend = $used
      docx_path = $OutDocx
      word_ms = [Math]::Round($sw.Elapsed.TotalMilliseconds, 1)
      open_ms = $script:OpenMs
      export_ms = $script:ExportMs
    })
    exit 0
  }

  if ($Action -eq 'pres_to_pptx') {
    if (-not $OutPptx) { Fail-Result -Code 'bad_args' -Message 'Missing OutPptx' }
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $OutPptx) -Force
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $used = Convert-Document -SrcPath $resolvedInput -DestPath $OutPptx -Kind 3 -PrefBackend $Backend -WithMarkup $false
    $sw.Stop()
    Emit-Result ([PSCustomObject]@{
      event = 'done'
      ok = $true
      backend = $used
      pptx_path = $OutPptx
      word_ms = [Math]::Round($sw.Elapsed.TotalMilliseconds, 1)
      open_ms = $script:OpenMs
      export_ms = $script:ExportMs
    })
    exit 0
  }

  $usedBackend = 'pdf_native'
  $wordMs = 0.0
  $pdfToRender = $resolvedInput

  if ($Action -eq 'export_and_render' -or $Action -eq 'export_pdf') {
    if (-not $OutPdf) { Fail-Result -Code 'bad_args' -Message 'Missing OutPdf' }
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $OutPdf) -Force
    $swW = [System.Diagnostics.Stopwatch]::StartNew()
    $usedBackend = Convert-Document -SrcPath $resolvedInput -DestPath $OutPdf -Kind 1 -PrefBackend $Backend -WithMarkup $IncludeMarkup
    $swW.Stop()
    $wordMs = [Math]::Round($swW.Elapsed.TotalMilliseconds, 1)
    $pdfToRender = $OutPdf
  }
  elseif ($Action -eq 'render_pdf_only' -or $Action -eq 'inspect_pdf') {
    $pdfToRender = if ($OutPdf -and (Test-Path -LiteralPath $OutPdf)) { $OutPdf } else { $resolvedInput }
  }
  elseif ($Action -eq 'render_pages') {
    $pdfToRender = $resolvedInput
  }
  else {
    Fail-Result -Code 'bad_args' -Message "Unknown action: $Action"
  }

  Init-WinRTPdf

  $swLoad = [System.Diagnostics.Stopwatch]::StartNew()
  $sfPdf = Await-WinRT ([Windows.Storage.StorageFile]::GetFileFromPathAsync((Resolve-Path -LiteralPath $pdfToRender).Path)) ([Windows.Storage.StorageFile])
  $pdfDoc = Await-WinRT ([Windows.Data.Pdf.PdfDocument]::LoadFromFileAsync($sfPdf)) ([Windows.Data.Pdf.PdfDocument])
  $swLoad.Stop()
  $loadMs = [Math]::Round($swLoad.Elapsed.TotalMilliseconds, 1)
  $totalPages = [int]$pdfDoc.PageCount

  if ($Action -eq 'export_pdf' -or $Action -eq 'inspect_pdf') {
    $swInsp = [System.Diagnostics.Stopwatch]::StartNew()
    $pageSizes = @()
    for ($pi = 0; $pi -lt $totalPages; $pi++) {
      $pg = $pdfDoc.GetPage([uint32]$pi)
      try {
        $sz = $pg.Size
        $pageSizes += [PSCustomObject]@{
          page = ($pi + 1)
          w = [Math]::Round([double]$sz.Width, 2)
          h = [Math]::Round([double]$sz.Height, 2)
        }
      } finally {
        $pg.Dispose()
      }
    }
    $swInsp.Stop()
    Emit-Result ([PSCustomObject]@{
      event = 'done'
      ok = $true
      backend = $usedBackend
      export_mode = $script:ExportModeTag
      include_markup = $IncludeMarkup
      pdf_path = $pdfToRender
      page_count = $totalPages
      page_sizes = $pageSizes
      word_ms = $wordMs
      open_ms = $script:OpenMs
      export_ms = $script:ExportMs
      toc_repair_ms = $script:TocRepairMs
      anchors_ms = $script:AnchorsMs
      anchors = $script:DocAnchors
      load_ms = $loadMs
      inspect_ms = [Math]::Round($swInsp.Elapsed.TotalMilliseconds, 1)
    })
    exit 0
  }

  if (-not $PagesDir) { Fail-Result -Code 'bad_args' -Message 'Missing PagesDir' }
  $null = New-Item -ItemType Directory -Path $PagesDir -Force
  $resolvedPagesDir = (Resolve-Path -LiteralPath $PagesDir).Path

  $swR = [System.Diagnostics.Stopwatch]::StartNew()
  $pagesFolder = Await-WinRT ([Windows.Storage.StorageFolder]::GetFolderFromPathAsync($resolvedPagesDir)) ([Windows.Storage.StorageFolder])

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
    [string]$pngPath = [System.IO.Path]::Combine($resolvedPagesDir, $pngName)
    [string]$tmpPngName = ".tmp_${PID}_${pnum}_" + [Guid]::NewGuid().ToString('N').Substring(0, 6) + ".png"
    [string]$tmpPngPath = [System.IO.Path]::Combine($resolvedPagesDir, $tmpPngName)

    $opts = New-Object Windows.Data.Pdf.PdfPageRenderOptions
    $opts.DestinationWidth = $outW
    $opts.DestinationHeight = $outH

    $sfPng = Await-WinRT ($pagesFolder.CreateFileAsync($tmpPngName, [Windows.Storage.CreationCollisionOption]::ReplaceExisting)) ([Windows.Storage.StorageFile])
    $stream = Await-WinRT ($sfPng.OpenAsync([Windows.Storage.FileAccessMode]::ReadWrite)) ([Windows.Storage.Streams.IRandomAccessStream])
    try {
      Await-WinRT ($page.RenderToStreamAsync($stream, $opts)) $null
      $null = Await-WinRT ($stream.FlushAsync()) ([bool])
    }
    finally {
      $stream.Dispose()
      $page.Dispose()
    }
    Atomic-MoveFile -TempPath $tmpPngPath -DestPath $pngPath

    $doneCount++
    $pageObj = [PSCustomObject]@{
      page = $pnum
      path = $pngPath
      width = [int]$outW
      height = [int]$outH
    }
    $pages += $pageObj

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
  $swR.Stop()

  Emit-Result ([PSCustomObject]@{
    event = 'done'
    ok = $true
    backend = $usedBackend
    export_mode = $script:ExportModeTag
    include_markup = $IncludeMarkup
    pdf_path = $pdfToRender
    page_count = $totalPages
    pages = $pages
    word_ms = $wordMs
    open_ms = $script:OpenMs
    export_ms = $script:ExportMs
    load_ms = $loadMs
    render_ms = [Math]::Round($swR.Elapsed.TotalMilliseconds, 1)
  })
}
catch {
  Fail-Result -Code 'convert_error' -Message $_.Exception.Message -Details $script:BackendErrors
}
