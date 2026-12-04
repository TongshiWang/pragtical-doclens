param([string]$Sample, [switch]$MeasureOnly)
$ErrorActionPreference = 'Stop'
$helpers = Join-Path (Split-Path -Parent $PSScriptRoot) 'plugins/doclens/helpers'
. (Join-Path $helpers 'win_render.ps1') -LibraryOnly
. (Join-Path $helpers 'word_runtime_cache.ps1')
$cache = Join-Path ([IO.Path]::GetTempPath()) ('doclens-cover-cache-' + [guid]::NewGuid().ToString('N'))
try { $null = Import-DocLensWordRuntime -Source (Join-Path $helpers 'word_runtime.cs') -CacheDir $cache }
finally { if (Test-Path -LiteralPath $cache) { Remove-Item -LiteralPath $cache -Recurse -Force } }
if ($MeasureOnly) {
  if (!$Sample) { throw 'MeasureOnly needs the 19-page sample' }
  $clock = [Diagnostics.Stopwatch]::StartNew()
  if (!(Test-WordDetachedCover -Path $Sample)) { throw '19-page sample cover not proven' }
  'Cold XML proof ms: {0:F2}' -f $clock.Elapsed.TotalMilliseconds
  return
}
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem
$w = 'http://schemas.openxmlformats.org/wordprocessingml/2006/main'
$r = '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>'
$cover = '<w:p><w:pPr><w:sectPr><w:type w:val="nextPage"/></w:sectPr></w:pPr></w:p>'
$stem = '<w:document xmlns:w="'+$w+'"><w:body>'
$end = '</w:body></w:document>'
$root = Join-Path ([IO.Path]::GetTempPath()) ('doclens-cover-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $root
function Fit([string]$Name,[string]$Xml,[bool]$Expected,[string]$Rel=$r,[string]$Alias='') {
  $file = Join-Path $root ($Name+'.docx')
  $zip = [IO.Compression.ZipFile]::Open($file, [IO.Compression.ZipArchiveMode]::Create)
  try {
    foreach ($pair in @(@('_rels/.rels',$Rel), @('word/document.xml',$Xml), @($Alias,$Xml))) {
      if (!$pair[0]) { continue }
      $wr = [IO.StreamWriter]::new($zip.CreateEntry($pair[0]).Open())
      try { $wr.Write($pair[1]) } finally { $wr.Dispose() }
    }
  } finally { $zip.Dispose() }
  if ((Test-WordDetachedCover -Path $file) -ne $Expected) { throw "FAILED cover proof: $Name" }
}
try {
  Fit good ($stem+$cover+$end) $true
  Fit defaultType ($stem+'<w:p><w:pPr><w:sectPr/></w:pPr></w:p>'+$end) $true
  Fit afterSectionNotRead ($stem+$cover+(' '*65536)+'<broken') $true
  Fit fieldAfterSectInSameParagraph ($stem+$cover.Replace('</w:p>','<w:r><w:fldChar/></w:r></w:p>')+$end) $false
  Fit fields ($stem+'<w:p><w:r><w:instrText>TOC</w:instrText></w:r></w:p>'+$cover+$end) $false
  Fit firstIsToc ($stem+'<w:sdt><w:sdtContent><w:p/></w:sdtContent></w:sdt>'+$cover+$end) $false
  Fit revision ($stem+'<w:p><w:r><w:rPr><w:rPrChange/></w:rPr></w:r></w:p>'+$cover+$end) $false
  Fit comments ($stem+'<w:p><w:commentRangeStart/></w:p>'+$cover+$end) $false
  Fit continuous ($stem+$cover.Replace('nextPage','continuous')+$end) $false
  Fit duplicateType ($stem+$cover.Replace('</w:sectPr>','<w:type w:val="nextPage"/></w:sectPr>')+$end) $false
  Fit nestedSection ($stem+'<w:tbl><w:tr><w:tc>'+$cover+'</w:tc></w:tr></w:tbl>'+$end) $false
  Fit header ($stem+$cover.Replace('</w:sectPr>','<w:headerReference/></w:sectPr>')+$end) $false
  Fit detachedWithoutSection ($stem+'<w:p/>'+$end) $false
  Fit external ($stem+$cover+$end) $false ($r.Replace(' Target=', ' TargetMode="External" Target='))
  Fit duplicatePart ($stem+$cover+$end) $false $r 'Word/document.xml'
  Fit dtd ('<!DOCTYPE w:document [<!ENTITY x SYSTEM "file:///not-read">]>'+$stem+$cover+$end) $false
  Fit relDtd ($stem+$cover+$end) $false ('<!DOCTYPE Relationships>'+$r)
  'PASS 17 streaming cover cases'
  if ($Sample) {
    $timings = @(1..8 | ForEach-Object {
      $clock = [Diagnostics.Stopwatch]::StartNew()
      if (!(Test-WordDetachedCover -Path $Sample)) { throw '19-page sample cover not proven' }
      [Math]::Round($clock.Elapsed.TotalMilliseconds, 2)
    })
    "XML proof ms: $($timings -join ', ')"
  }
} finally { Remove-Item -LiteralPath $root -Recurse -Force }
