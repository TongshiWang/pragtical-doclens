function Import-DocLensWordRuntime {
  param([Parameter(Mandatory)][string]$Source, [Parameter(Mandatory)][string]$CacheDir)
  $clock = [Diagnostics.Stopwatch]::StartNew()
  $sourceBytes = [IO.File]::ReadAllBytes($Source)
  $hasher = [Security.Cryptography.SHA256]::Create()
  try {
    $hash = [BitConverter]::ToString($hasher.ComputeHash($sourceBytes)).Replace('-', '').ToLowerInvariant()
  } finally { $hasher.Dispose() }
  # Code and cache are both in this user's profile. Use only the exact key for
  # this source and CLR; stage compilation locally and publish atomically.
  $clr = [Environment]::Version.ToString()
  $dll = [IO.Path]::Combine($CacheDir, "word-runtime-$hash-$clr.dll")
  $load = [Diagnostics.Stopwatch]::StartNew()
  if ([IO.File]::Exists($dll)) {
    try {
      $assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($dll))
      $load.Stop()
      if (!$assembly.GetType('DocLensWordRuntime', $false)) { throw 'Invalid runtime type' }
      return @{ hit=$true; elapsed_ms=[Math]::Round($clock.Elapsed.TotalMilliseconds, 2); load_ms=[Math]::Round($load.Elapsed.TotalMilliseconds, 2) }
    } catch {
      if ($_.Exception.GetBaseException() -isnot [BadImageFormatException]) { throw }
      [IO.File]::Delete($dll)
    }
  }
  $null = [IO.Directory]::CreateDirectory($CacheDir)
  $stage = [IO.Path]::Combine($CacheDir, ('word-runtime-stage-' + [Guid]::NewGuid().ToString('N') + '.dll'))
  try {
    $code = [Text.Encoding]::UTF8.GetString($sourceBytes).TrimStart([char]0xFEFF)
    Add-Type -TypeDefinition $code -OutputAssembly $stage -ReferencedAssemblies @(
      'System.dll','System.Core.dll','System.Xml.dll','System.IO.Compression.dll','System.IO.Compression.FileSystem.dll')
    try { [IO.File]::Move($stage, $dll) }
    catch [IO.IOException] { if (![IO.File]::Exists($dll)) { throw } }
    $load.Restart()
    $assembly = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($dll))
    $load.Stop()
    if (!$assembly.GetType('DocLensWordRuntime', $false)) { throw 'Invalid runtime type' }
    return @{ hit=$false; elapsed_ms=[Math]::Round($clock.Elapsed.TotalMilliseconds, 2); load_ms=[Math]::Round($load.Elapsed.TotalMilliseconds, 2) }
  } finally { [IO.File]::Delete($stage) }
}
