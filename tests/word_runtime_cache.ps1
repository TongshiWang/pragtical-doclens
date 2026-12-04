param([string]$CacheDir, [switch]$Child)
$ErrorActionPreference = 'Stop'
$helpers = Join-Path (Split-Path -Parent $PSScriptRoot) 'plugins/doclens/helpers'
$source = Join-Path $helpers 'word_runtime.cs'
if ($Child) {
  . (Join-Path $helpers 'word_runtime_cache.ps1')
  $r = Import-DocLensWordRuntime -Source $source -CacheDir $CacheDir
  if (![DocLensWordRuntime]) { throw 'Runtime type unavailable' }
  $r | ConvertTo-Json -Compress
  exit
}
$root = Join-Path ([IO.Path]::GetTempPath()) ('doclens-assembly-test-' + [guid]::NewGuid().ToString('N'))
try {
  $null = New-Item -ItemType Directory -Path $root
  $scriptPath = $PSCommandPath
  function Run-Load {
    $result = & (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -File $scriptPath -Child -CacheDir $root
    if ($LASTEXITCODE -ne 0) { throw "Child load failed: $LASTEXITCODE" }
    $result | ConvertFrom-Json
  }
  $first = Run-Load
  if ($first.hit) { throw 'Fresh cache unexpectedly hit' }
  $dll = @(Get-ChildItem -LiteralPath $root -File)
  $sha = [Security.Cryptography.SHA256]::Create()
  try { $hash = [BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes($source))).Replace('-', '') }
  finally { $sha.Dispose() }
  if ($dll.Count -ne 1 -or $dll[0].Extension -ne '.dll' -or !$dll[0].Name.Contains($hash.ToLowerInvariant())) {
    throw 'Cache must contain one source-hash-addressed DLL and no staging files'
  }
  $before = $dll[0].LastWriteTimeUtc
  $hits = @(1..5 | ForEach-Object { Run-Load })
  if (@($hits | Where-Object { !$_.hit }).Count -or (Get-Item -LiteralPath $dll[0].FullName).LastWriteTimeUtc -ne $before) {
    throw 'Fresh processes did not reuse the same immutable assembly'
  }
  [IO.File]::WriteAllText($dll[0].FullName, 'invalid assembly')
  if ((Run-Load).hit -or !(Run-Load).hit) { throw 'Corrupt assembly did not rebuild once and recover' }
  "PASS assembly cache compile=$($first.elapsed_ms)ms; load-and-key ms: $($hits.elapsed_ms -join ', '); DLL read/load ms: $($hits.load_ms -join ', ')"
} finally {
  if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force }
}
