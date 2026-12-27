$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$toolRoot = 'D:\modelsim\win64'
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('sim_rx_frame_queue_' + [guid]::NewGuid().ToString('N'))
$vlib = Join-Path $toolRoot 'vlib.exe'
$vmap = Join-Path $toolRoot 'vmap.exe'
$vlog = Join-Path $toolRoot 'vlog.exe'
$vsim = Join-Path $toolRoot 'vsim.exe'
try {
    foreach($tool in @($vlib,$vmap,$vlog,$vsim)) { if(!(Test-Path -LiteralPath $tool -PathType Leaf)) { throw "Tool missing: $tool" } }
    New-Item -ItemType Directory -Path $tempRoot | Out-Null
    Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $toolRoot) 'modelsim.ini') -Destination (Join-Path $tempRoot 'modelsim.ini')
    Push-Location -LiteralPath $tempRoot
    & $vlib work; if($LASTEXITCODE -ne 0) { throw 'vlib failed' }
    & $vmap work work; if($LASTEXITCODE -ne 0) { throw 'vmap failed' }
    $sources = @(
        (Join-Path $projectRoot 'src/ethernet/rx_frame_queue.v'),
        (Join-Path $projectRoot 'src/ethernet/udp_payload_rx.v'),
        (Join-Path $projectRoot 'src/ethernet/pcm_udp_ingress.v'),
        (Join-Path $projectRoot 'sim/tb_rx_frame_queue.sv'),
        (Join-Path $projectRoot 'sim/tb_udp_payload_rx.sv'),
        (Join-Path $projectRoot 'sim/tb_rx_queue_udp_pcm.sv'))
    & $vlog -work work -sv $sources
    if($LASTEXITCODE -ne 0) { throw 'vlog failed' }
    foreach($test in @('tb_rx_frame_queue','tb_udp_payload_rx','tb_rx_queue_udp_pcm')) {
        $output = & $vsim -c -lib work $test -do 'run -all; quit -f' 2>&1
        $output | ForEach-Object { $_.ToString() }
        $marker = if($test -eq 'tb_udp_payload_rx') { 'ALL UDP PAYLOAD RX TESTS PASSED' } else { "PASS $test" }
        if($LASTEXITCODE -ne 0 -or (($output -join "`n") -notmatch [regex]::Escape($marker))) { throw "Simulation failed or PASS marker missing: $test" }
    }
} finally {
    if((Get-Location).Path -eq $tempRoot) { Pop-Location }
    if(Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force }
}
