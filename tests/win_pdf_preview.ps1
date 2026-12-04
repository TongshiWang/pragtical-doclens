$ErrorActionPreference = 'Stop'
$helper = Join-Path (Split-Path -Parent $PSScriptRoot) 'plugins/doclens/helpers/win_pdf_worker.ps1'
$root = Join-Path ([IO.Path]::GetTempPath()) ('doclens-pdf-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path $root
$p = $null
try {
  $pdf = Join-Path $root 'single.pdf'
  $content = "%PDF-1.4"+[char]10
  $xref = @('0000000000 65535 f ')
  $i = 0
  foreach ($obj in @('<< /Type /Catalog /Pages 2 0 R >>','<< /Type /Pages /Kids [3 0 R] /Count 1 >>','<< /Type /Page /Parent 2 0 R /MediaBox [0 0 300 400] >>')) {
    $i++
    $xref += '{0:D10} 00000 n ' -f $content.Length
    $content += "$i 0 obj"+[char]10+$obj+[char]10+'endobj'+[char]10
  }
  $start = $content.Length
  $lf = [string][char]10
  $content += (@('xref','0 4') + $xref + @('trailer','<< /Size 4 /Root 1 0 R >>','startxref',$start,'%%EOF','') -join $lf)
  [IO.File]::WriteAllText($pdf, $content, [Text.Encoding]::ASCII)
  $psi = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'powershell.exe'), ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "'+$helper+'"'))
  $psi.UseShellExecute = $false
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.CreateNoWindow = $true
  $p = [Diagnostics.Process]::Start($psi)
  function Read-Event {
    $task = $p.StandardOutput.ReadLineAsync()
    if (!$task.Wait(5000) -or !$task.Result) { throw 'WinRT worker did not respond' }
    $task.Result | ConvertFrom-Json
  }
  if ((Read-Event).event -ne 'ready') { throw 'WinRT worker not ready' }
  $req = @{id='combined'; cmd='inspect_and_render'; pdf_path=$pdf; pages_dir=$root; pages=@(1); expected_page_count=1; scale=1.0}
  $p.StandardInput.WriteLine(($req | ConvertTo-Json -Compress))
  $res = Read-Event
  if (!$res.ok -or $res.event -ne 'done') { throw "Combined preview failed: $($res.error)" }
  if ($res.page_sizes.Count -ne 1 -or $res.page_sizes[0].w -le 0 -or $res.pages.Count -ne 1 -or $res.pages[0].page -ne 1) { throw 'Incorrect dimensions or target page' }
  $path = [string]$res.pages[0].path
  if ($path -ne (Join-Path $root 'page_1.png') -or [IO.File]::ReadAllBytes($path)[0] -ne 137) { throw 'Invalid preview PNG' }
  $req.id = 'invalid-slice'
  $req.expected_page_count = 2
  $p.StandardInput.WriteLine(($req | ConvertTo-Json -Compress))
  if ((Read-Event).ok) { throw 'Combined preview accepted unexpected page count' }
  'PASS combined WinRT preview protocol and PNG'
} finally {
  if ($p) {
    $p.StandardInput.Close()
    if (!$p.WaitForExit(2000)) { $p.Kill(); $p.WaitForExit() }
    $p.Dispose()
  }
  Remove-Item -LiteralPath $root -Recurse -Force
}
