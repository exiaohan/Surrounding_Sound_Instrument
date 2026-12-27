[CmdletBinding()]
param([string]$LogPath)
$ErrorActionPreference = 'Stop'
$project = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$modelsim = 'D:\modelsim\win64'
$tables = Join-Path $project 'src\hdmi_spectrum\spectrum\spectrum_tables.v'
$engine = Join-Path $project 'src\hdmi_spectrum\spectrum\fft_engine.v'
$bench = Join-Path $project 'sim\tb_fft_gap_guard.sv'
$temp = Join-Path ([System.IO.Path]::GetTempPath()) ('fft_gap_guard_' + [guid]::NewGuid().ToString('N'))
foreach ($p in @((Join-Path $modelsim 'vlib.exe'),(Join-Path $modelsim 'vlog.exe'),(Join-Path $modelsim 'vsim.exe'),$tables,$engine,$bench)) {
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { throw "Missing input: $p" }
}
New-Item -ItemType Directory -Path $temp | Out-Null
$old = Get-Location
$failed = $false
try {
    Set-Location -LiteralPath $temp
    & (Join-Path $modelsim 'vlib.exe') work *> compile.log
    if ($LASTEXITCODE -ne 0) { throw 'vlib failed' }
    & (Join-Path $modelsim 'vlog.exe') -work work $tables $engine $bench *> compile.log
    if ($LASTEXITCODE -ne 0) { Get-Content compile.log | Select-Object -Last 30; throw 'vlog failed' }
    & (Join-Path $modelsim 'vsim.exe') -c -lib work tb_fft_gap_guard -do 'run -all; quit -f' *> run.log
    $simExit = $LASTEXITCODE
    $output = Get-Content -Raw run.log
    if ($simExit -ne 0 -or $output -notmatch 'PASS: late gap keeps completed snapshot' -or $output -notmatch 'RECOVERY\+TRANSIENT' -or $output -match '\*\* Fatal:') { $failed = $true }
    $model = 'Instrumented contract FFT: accepts 8192 xn handshakes, emits 8192 ordered bins; frames 1/4 are 440 Hz, frames 2/3 are broadband; frame 2 has a late gap, frame 3 an incomplete-load gap, frame 5 is untagged broadband.'
    $result = if ($failed) { 'FAIL' } else { 'PASS' }
    $report = @"
FFT gap-window isolation simulation
Date: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')
Result: $result
Scope: full fft_engine and spectrum tables with an instrumented FFT handshake/bin model.
Model: $model
Assertions: a gap after all N inputs are accepted does not invalidate that completed snapshot; a gap during incomplete input loading blocks commit; prior displayed heights are held; N post-gap samples are required before analysis restarts; clean 440 Hz recovery commits; an untagged broadband transient is accepted.

ModelSim output:
$output
"@
    if ($LogPath) { [System.IO.File]::WriteAllText($LogPath,$report,[System.Text.UTF8Encoding]::new($false)) }
    Write-Output $report
    if ($failed) { throw 'FFT gap guard simulation failed.' }
} finally {
    Set-Location -LiteralPath $old
    if (Test-Path -LiteralPath $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
