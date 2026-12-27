$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$toolRoot = 'D:\modelsim\win64'
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('sim_playout_quality_' + [guid]::NewGuid().ToString('N'))
$reportPath = Join-Path $projectRoot 'build/pcm_playout_quality_validation.log'
$report = [System.Collections.Generic.List[string]]::new()
$failed = $false
$caseFailures = [System.Collections.Generic.List[string]]::new()

function Invoke-Logged {
    param([string]$Label, [string]$Executable, [string[]]$Arguments, [string]$Marker)
    $report.Add('')
    $report.Add("[$Label]")
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = & $Executable @Arguments 2>&1; $code = $LASTEXITCODE }
    finally { $ErrorActionPreference = $saved }
    $lines = @($output | ForEach-Object { $_.ToString() })
    foreach ($line in $lines) { $report.Add($line) }
    if ($code -ne 0) { throw "$Label exit code $code" }
    $text = $lines -join "`n"
    if ($Marker -and $text -notmatch [regex]::Escape($Marker)) { throw "$Label missing marker $Marker" }
    if ($text -match '(?im)^\s*\*\*\s*Fatal:') { throw "$Label reported a fatal simulation error" }
}

try {
    foreach ($name in @('vlib.exe','vmap.exe','vlog.exe','vsim.exe')) {
        if (-not (Test-Path -LiteralPath (Join-Path $toolRoot $name) -PathType Leaf)) { throw "Missing ModelSim tool $name" }
    }
    $modelsimIni = Join-Path (Split-Path -Parent $toolRoot) 'modelsim.ini'
    if (-not (Test-Path -LiteralPath $modelsimIni -PathType Leaf)) { throw "Missing ModelSim ini $modelsimIni" }
    New-Item -ItemType Directory -Path $tempRoot | Out-Null
    Copy-Item -LiteralPath $modelsimIni -Destination (Join-Path $tempRoot 'modelsim.ini')
    $report.Add('PCM playout quality validation')
    $report.Add(('Run time: {0:yyyy-MM-dd HH:mm:ss zzz}' -f (Get-Date)))
    $report.Add("Project: $projectRoot")
    $report.Add("Simulator: ModelSim SE-64 at $toolRoot")
    $report.Add('Scope: 270 simulated seconds at +/-100 ppm with 15 ms bounded packet-arrival excursion for legacy and candidate watermarks; then a distinct 32 ms ingress gap followed by 2x-rate replenishment, checking FIFO occupancy and exact sample order.')
    Push-Location -LiteralPath $tempRoot
    Invoke-Logged 'Create isolated simulation library' (Join-Path $toolRoot 'vlib.exe') @('work') ''
    Invoke-Logged 'Map isolated simulation library' (Join-Path $toolRoot 'vmap.exe') @('work','work') ''
    $sources = @(
        (Join-Path $projectRoot 'src/ethernet/pcm_playout.v'),
        (Join-Path $projectRoot 'sim/tb_pcm_playout_jitter.sv')
    )
    Invoke-Logged 'Compile PCM playout and quality testbenches' (Join-Path $toolRoot 'vlog.exe') (@('-work','work','-sv') + $sources) 'Errors: 0'
    foreach ($test in @(
        @{ Label = 'Legacy 768/512/1024, both +/-100 ppm, 270 seconds'; Top = 'tb_pcm_playout_jitter'; Marker = 'PASS tb_pcm_playout_jitter both' },
        @{ Label = 'Candidate FIFO4096/PREFILL1664/LOW1280/HIGH2048, both +/-100 ppm, 270 seconds'; Top = 'tb_pcm_playout_jitter_quality'; Marker = 'PASS tb_pcm_playout_jitter_quality' },
        @{ Label = '32 ms gap and 2x recovery sample-order case'; Top = 'tb_pcm_playout_gap_recovery'; Marker = 'PASS tb_pcm_playout_gap_recovery' }
    )) {
        try {
            Invoke-Logged $test.Label (Join-Path $toolRoot 'vsim.exe') @('-c','-quiet','-lib','work',$test.Top,'-do','run -all; quit -f') $test.Marker
        } catch {
            $caseFailures.Add(('{0}: {1}' -f $test.Label, $_.Exception.Message))
            $report.Add(('CASE FAILURE: {0}' -f $caseFailures[$caseFailures.Count-1]))
        }
    }
    $report.Add('')
    if ($caseFailures.Count -eq 0) {
        $report.Add('Result: PASS. Legacy and candidate watermark configurations passed both ppm directions without unintended underrun/overflow; the 32 ms gap retained FIFO headroom and the accelerated source restored occupancy without sample loss or reordering.')
    } else {
        $failed = $true
        $report.Add('Result: FAIL. One or more runs failed; see individual case output above.')
    }
} catch {
    $failed = $true
    $report.Add('')
    $report.Add(('Result: FAIL. {0}' -f $_.Exception.Message))
} finally {
    if ((Get-Location).Path -eq $tempRoot) { Pop-Location }
    if (Test-Path -LiteralPath $tempRoot) {
        try { Remove-Item -LiteralPath $tempRoot -Recurse -Force; $report.Add('Cleanup: unique TEMP work library and transcript removed.') }
        catch { $failed = $true; $report.Add("Cleanup failure; retained TEMP path: $tempRoot"); $report.Add($_.Exception.Message) }
    }
    $reportDir = Split-Path -Parent $reportPath
    if (-not (Test-Path -LiteralPath $reportDir)) { New-Item -ItemType Directory -Path $reportDir -Force | Out-Null }
    try {
        $pendingReport = Join-Path ([System.IO.Path]::GetTempPath()) ('playout_quality_report_' + [guid]::NewGuid().ToString('N') + '.log')
        [System.IO.File]::WriteAllLines($pendingReport, $report, (New-Object System.Text.UTF8Encoding($true)))
        Copy-Item -LiteralPath $pendingReport -Destination $reportPath -Force
        Remove-Item -LiteralPath $pendingReport -Force
    }
    catch {
        Write-Warning "Could not persist quality report $reportPath : $($_.Exception.Message)"
    }
}
if ($failed) { $report | ForEach-Object { Write-Output $_ }; exit 1 }
Write-Output ($report -join [Environment]::NewLine)
Write-Output "PCM playout quality simulations passed; report: $reportPath"
