param(
    [Parameter(Mandatory=$true)][string]$TracePath,
    [string]$OutputDirectory = (Join-Path $PSScriptRoot '..\build\pcm_jitter_trace')
)
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$trace = (Resolve-Path -LiteralPath $TracePath).Path
$outRoot = $OutputDirectory
if (-not [System.IO.Path]::IsPathRooted($outRoot)) { $outRoot = Join-Path $projectRoot $outRoot }
$outRoot = [System.IO.Path]::GetFullPath($outRoot)
$logPath = Join-Path $outRoot 'validation_pcm_jitter_trace.log'
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('sim_pcm_jitter_' + [guid]::NewGuid().ToString('N'))
$simRoot = 'D:\modelsim\win64'
$sources = @(
    (Join-Path $projectRoot 'src\ethernet\stream_async_fifo.v'),
    (Join-Path $projectRoot 'src\ethernet\pcm_playout.v'),
    (Join-Path $projectRoot 'sim\tb_pcm_jitter_trace.sv')
)
New-Item -ItemType Directory -Path $outRoot -Force | Out-Null
New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
$failed = $false
try {
    $template = Join-Path (Split-Path -Parent $simRoot) 'modelsim.ini'
    if (-not (Test-Path -LiteralPath $template -PathType Leaf)) { throw "Missing ModelSim configuration: $template" }
    Copy-Item -LiteralPath $template -Destination (Join-Path $tempRoot 'modelsim.ini')
    Push-Location -LiteralPath $tempRoot
    $header = [System.Collections.Generic.List[string]]::new()
    $header.Add('100M full-song host-timestamp replay: baseline vs jitter-guarded PCM playout')
    $header.Add(('Trace: {0}' -f $trace))
    $header.Add(('Trace SHA256: {0}' -f (Get-FileHash -LiteralPath $trace -Algorithm SHA256).Hash.ToLowerInvariant()))
    foreach ($source in $sources) {
        $header.Add(('{0}  {1}' -f (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash.ToLowerInvariant(), $source))
    }
    Set-Content -LiteralPath $logPath -Value $header -Encoding utf8
    foreach ($tool in @('vlib.exe','vmap.exe','vlog.exe','vsim.exe')) {
        if (-not (Test-Path -LiteralPath (Join-Path $simRoot $tool) -PathType Leaf)) { throw "Missing simulator tool: $tool" }
    }
    & (Join-Path $simRoot 'vlib.exe') work 2>&1 | Tee-Object -FilePath $logPath -Append
    if ($LASTEXITCODE -ne 0) { throw 'vlib failed' }
    & (Join-Path $simRoot 'vmap.exe') work work 2>&1 | Tee-Object -FilePath $logPath -Append
    if ($LASTEXITCODE -ne 0) { throw 'vmap failed' }
    & (Join-Path $simRoot 'vlog.exe') -work work -sv @sources 2>&1 | Tee-Object -FilePath $logPath -Append
    if ($LASTEXITCODE -ne 0) { throw 'vlog failed' }
    $simArgs = @('-c','-quiet','-lib','work','tb_pcm_jitter_trace',("+TRACE=$trace"),'-do','run -all; quit -f')
    & (Join-Path $simRoot 'vsim.exe') @simArgs 2>&1 | Tee-Object -FilePath $logPath -Append
    if ($LASTEXITCODE -ne 0) { throw 'vsim failed' }
    $log = Get-Content -LiteralPath $logPath -Raw -Encoding UTF8
    if ($log -notmatch 'CASE_RESULT,baseline,' -or $log -notmatch 'CASE_RESULT,guarded,' -or
        $log -notmatch 'TRACE_REPLAY_PASS packets=79140 baseline_dropped=37' -or
        $log -notmatch 'guarded_packets=79140 guarded_dropped=0 guarded_frames=10129816 guarded_order_errors=0') {
        throw 'Simulation did not prove the expected baseline failure and guarded full-frame integrity'
    }
    Add-Content -LiteralPath $logPath -Value "`nResult: PASS (baseline failure reproduced; guarded actual playout RTL and production async FIFO preserve every captured frame/order; single in-flight parser model)." -Encoding utf8
} catch {
    $failed = $true
    Add-Content -LiteralPath $logPath -Value ("`nResult: FAIL. {0}" -f $_.Exception.Message) -Encoding utf8
    Write-Error $_
} finally {
    if ((Get-Location).Path -eq $tempRoot) { Pop-Location }
    if (Test-Path -LiteralPath $tempRoot) {
        try { Remove-Item -LiteralPath $tempRoot -Recurse -Force }
        catch { $failed = $true; Add-Content -LiteralPath $logPath -Value ("`nTEMP cleanup failed: {0}" -f $tempRoot) -Encoding utf8 }
    }
}
if ($failed) { exit 1 }
Write-Output "Full-song jitter trace replay passed; report: $logPath"
