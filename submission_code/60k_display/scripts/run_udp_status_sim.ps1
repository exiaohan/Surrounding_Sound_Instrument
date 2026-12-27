$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$toolRoot = 'D:\modelsim\win64'
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('sim_udp_status_' + [guid]::NewGuid().ToString('N'))
$vlib = Join-Path $toolRoot 'vlib.exe'
$vmap = Join-Path $toolRoot 'vmap.exe'
$vlog = Join-Path $toolRoot 'vlog.exe'
$vsim = Join-Path $toolRoot 'vsim.exe'
try {
    foreach($tool in @($vlib,$vmap,$vlog,$vsim)) { if(!(Test-Path -LiteralPath $tool -PathType Leaf)) { throw "Tool missing: $tool" } }
    New-Item -ItemType Directory -Path $tempRoot | Out-Null
    $ini = Join-Path (Split-Path -Parent $toolRoot) 'modelsim.ini'
    Copy-Item -LiteralPath $ini -Destination (Join-Path $tempRoot 'modelsim.ini')
    Push-Location -LiteralPath $tempRoot
    & $vlib work
    if($LASTEXITCODE -ne 0) { throw 'vlib failed' }
    & $vmap work work
    if($LASTEXITCODE -ne 0) { throw 'vmap failed' }
    & $vlog -work work -sv (Join-Path $projectRoot 'src/ethernet/udp_status_tx.v') `
        (Join-Path $projectRoot 'src/ethernet/mac_tx_arbiter.v') `
        (Join-Path $projectRoot 'sim/tb_udp_status_tx.sv') `
        (Join-Path $projectRoot 'sim/tb_udp_status_tx_v2.sv') `
        (Join-Path $projectRoot 'sim/tb_udp_status_tx_v3.sv') `
        (Join-Path $projectRoot 'sim/tb_mac_tx_arbiter.sv')
    if($LASTEXITCODE -ne 0) { throw 'vlog failed' }
    $output = & $vsim -c -lib work tb_udp_status_tx -do 'run -all; quit -f' 2>&1
    $output | ForEach-Object { $_.ToString() }
    if($LASTEXITCODE -ne 0 -or (($output -join "`n") -notmatch 'PASS tb_udp_status_tx')) { throw 'Simulation failed or PASS marker missing' }
    $output = & $vsim -c -lib work tb_udp_status_tx_v2 -do 'run -all; quit -f' 2>&1
    $output | ForEach-Object { $_.ToString() }
    if($LASTEXITCODE -ne 0 -or (($output -join "`n") -notmatch 'PASS tb_udp_status_tx_v2')) { throw 'MON1 v2 simulation failed or PASS marker missing' }
    $output = & $vsim -c -lib work tb_udp_status_tx_v3 -do 'run -all; quit -f' 2>&1
    $output | ForEach-Object { $_.ToString() }
    if($LASTEXITCODE -ne 0 -or (($output -join "`n") -notmatch 'PASS tb_udp_status_tx_v3')) { throw 'MON1 v3 simulation failed or PASS marker missing' }
    $output = & $vsim -c -lib work tb_mac_tx_arbiter -do 'run -all; quit -f' 2>&1
    $output | ForEach-Object { $_.ToString() }
    if($LASTEXITCODE -ne 0 -or (($output -join "`n") -notmatch 'PASS continuous simultaneous sources')) { throw 'MAC TX arbiter fairness simulation failed or PASS marker missing' }
} finally {
    if((Get-Location).Path -eq $tempRoot) { Pop-Location }
    if(Test-Path -LiteralPath $tempRoot) { Remove-Item -LiteralPath $tempRoot -Recurse -Force }
}
