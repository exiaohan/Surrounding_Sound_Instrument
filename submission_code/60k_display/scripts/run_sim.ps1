$ErrorActionPreference = 'Stop'

$projectRoot = Split-Path -Parent $PSScriptRoot
$simRoot = Join-Path $projectRoot 'sim'
$reportDir = Join-Path $projectRoot 'build'
$reportPath = Join-Path $reportDir 'validation_network.log'
$toolRoot = 'D:\modelsim\win64'
$vlib = Join-Path $toolRoot 'vlib.exe'
$vmap = Join-Path $toolRoot 'vmap.exe'
$vlog = Join-Path $toolRoot 'vlog.exe'
$vsim = Join-Path $toolRoot 'vsim.exe'
$python = 'D:\deep\anaconda3\python.exe'
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('sim_60k_network_sim_' + [guid]::NewGuid().ToString('N'))
$report = [System.Collections.Generic.List[string]]::new()
$failed = $false

$report.Add('Tang Mega NEO Dock 60K 以太网验证记录')
$report.Add(('运行时间：{0:yyyy-MM-dd HH:mm:ss zzz}' -f (Get-Date)))
$report.Add("工程目录：$projectRoot")
$report.Add("仿真工具：$toolRoot (ModelSim SE-64)")
$report.Add('测试范围：网络/PCM链路、长期±100 ppm自适应播放与抖动、示波器PCM幅度、键盘欠载保持、MIDI解析及画面消隐写保护。')

function Invoke-LoggedCommand {
    param(
        [Parameter(Mandatory=$true)][string]$Label,
        [Parameter(Mandatory=$true)][string]$Executable,
        [Parameter(Mandatory=$true)][string[]]$Arguments,
        [switch]$Simulation
    )

    $report.Add('')
    $report.Add("[$Label]")
    $report.Add(('命令：{0} {1}' -f $Executable, ($Arguments -join ' ')))
    $savedErrorPreference = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $Executable @Arguments 2>&1
        $exitCode = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $savedErrorPreference
    }
    $lines = @($output | ForEach-Object { $_.ToString() })
    foreach ($line in $lines) { $report.Add($line) }
    if ($exitCode -ne 0) { throw "$Label 退出码为 $exitCode" }

    $joined = $lines -join "`n"
    if ($joined -match '(?im)^\s*(?:#\s*)?(?:\*\*\s*)?(?:FATAL|FAIL(?:URES)?)(?:\b|:)') {
        throw "$Label 输出包含 FATAL/FAIL"
    }
    if ($Simulation -and $joined -notmatch '(?i)\bPASS\b|ALL UDP MIDI RX TESTS PASSED') {
        throw "$Label 没有输出明确的 PASS 标记"
    }
}

try {
    foreach ($tool in @($vlib, $vmap, $vlog, $vsim)) {
        if (-not (Test-Path -LiteralPath $tool -PathType Leaf)) { throw "找不到 ModelSim 工具：$tool" }
    }
    if (-not (Test-Path -LiteralPath $python -PathType Leaf)) { throw "找不到 Python：$python" }
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
    $installedIni = Join-Path (Split-Path -Parent $toolRoot) 'modelsim.ini'
    if (-not (Test-Path -LiteralPath $installedIni -PathType Leaf)) { throw "找不到 ModelSim 配置模板：$installedIni" }
    Copy-Item -LiteralPath $installedIni -Destination (Join-Path $tempRoot 'modelsim.ini')
    Push-Location -LiteralPath $tempRoot
    Invoke-LoggedCommand -Label '建立唯一临时仿真库' -Executable $vlib -Arguments @('work')
    Invoke-LoggedCommand -Label '映射 work 库' -Executable $vmap -Arguments @('work', 'work')

    $sources = @(
        'src/ethernet/stream_async_fifo.v', 'src/ethernet/arp_reply.v',
        'src/ethernet/mac_tx_frame.v', 'src/ethernet/rtl8211f_control.v',
        'src/ethernet/udp_payload_rx.v', 'src/ethernet/pcm_udp_ingress.v',
        'src/ethernet/pcm_playout.v',
        'src/hdmi_spectrum/spectrum/reset_sync.v',
        'src/hdmi_spectrum/spectrum/pcm_cdc.v',
        'src/ethernet/key_stream_guard.v',
        'src/ethernet/packet_counter.v',
        'src/hdmi_spectrum/spectrum/key_roll.v',
        'src/hdmi_spectrum/spectrum/scope_buffers.v',
        'sim/tb_stream_async_fifo.sv', 'sim/tb_pcm_elastic_fifo_boundary.sv',
        'sim/tb_arp_reply.sv', 'sim/tb_mac_tx_frame.sv',
        'sim/tb_rtl8211f_control.sv', 'sim/tb_udp_payload_rx.sv',
        'sim/tb_pcm_udp_ingress.sv', 'sim/tb_pcm_cdc_gap.sv', 'sim/tb_pcm_playout_gap.sv', 'sim/tb_pcm_playout.sv',
        'sim/tb_ethernet_pcm_pipeline.sv', 'sim/tb_pcm_cadence.sv',
        'sim/tb_key_roll_timing.sv', 'sim/tb_scope_blank.sv',
        'sim/tb_key_stream_guard.sv', 'sim/tb_scope_pcm_scale.sv',
        'sim/tb_pcm_playout_jitter.sv', 'sim/tb_packet_counter.sv'
    ) | ForEach-Object { Join-Path $projectRoot $_ }
    Invoke-LoggedCommand -Label '编译网络与PCM RTL及测试代码' -Executable $vlog -Arguments (@('-work', 'work', '-sv') + $sources)
    $tests = @('tb_stream_async_fifo', 'tb_stream_async_fifo_9bit',
        'tb_pcm_elastic_fifo_boundary',
        'tb_arp_reply', 'tb_mac_tx_frame', 'tb_rtl8211f_control',
        'tb_udp_payload_rx', 'tb_pcm_udp_ingress', 'tb_pcm_cdc_gap', 'tb_pcm_playout_gap', 'tb_pcm_playout',
        'tb_ethernet_pcm_pipeline', 'tb_pcm_cadence', 'tb_key_roll_timing',
        'tb_scope_blank', 'tb_key_stream_guard', 'tb_scope_pcm_scale',
        'tb_pcm_playout_jitter', 'tb_packet_counter')
    foreach ($test in $tests) {
        $simArguments = @('-c', '-lib', 'work', $test, '-do', 'run -all; quit -f')
        Invoke-LoggedCommand -Label "仿真 $test" -Executable $vsim `
            -Arguments $simArguments -Simulation
    }
    $midiTest = Join-Path $projectRoot 'sim/test_midi_udp.py'
    Invoke-LoggedCommand -Label 'MIDI UDP解析与按键映射单元测试' -Executable $python `
        -Arguments @($midiTest, '-v')
    $report.Add('')
    $report.Add('结果：全部ModelSim顶层及MIDI主机端单元测试通过。')
} catch {
    $failed = $true
    $report.Add('')
    $report.Add(('结果：失败。{0}' -f $_.Exception.Message))
} finally {
    if ((Get-Location).Path -eq $tempRoot) { Pop-Location }
    if (Test-Path -LiteralPath $tempRoot) {
        try {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force
            $report.Add('清理：唯一 TEMP 仿真库及 transcript 已删除。')
        } catch {
            $failed = $true
            $report.Add(('清理失败：TEMP 仿真目录仍存在：{0}' -f $tempRoot))
            $report.Add($_.Exception.Message)
        }
    }
    $report.Add('')
    New-Item -ItemType Directory -Path $reportDir -Force | Out-Null
    $pendingReport = $reportPath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [System.IO.File]::WriteAllLines($pendingReport, $report, (New-Object System.Text.UTF8Encoding($true)))
        Move-Item -LiteralPath $pendingReport -Destination $reportPath -Force
    } catch {
        if (Test-Path -LiteralPath $pendingReport) {
            Remove-Item -LiteralPath $pendingReport -Force -ErrorAction SilentlyContinue
        }
        $fallbackDir = Join-Path $projectRoot 'build/fallback'
        New-Item -ItemType Directory -Path $fallbackDir -Force | Out-Null
        $report.Add(('Primary report path unavailable ({0}); wrote fallback report.' -f $reportPath))
        $fallbackPath = Join-Path $fallbackDir 'validation_network_quality.log'
        [System.IO.File]::WriteAllLines($fallbackPath, $report, (New-Object System.Text.UTF8Encoding($true)))
        $reportPath = $fallbackPath
    }
}

if ($failed) { exit 1 }
Write-Output "验证通过；报告：$reportPath"
