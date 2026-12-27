param(
    [double]$PixelMHz = 150.0,
    [double]$SerialMHz = 750.0,
    [switch]$StartupOnly,
    [string]$ProjectDirectory,
    [string]$SimDirectory,
    [string]$OutputDirectory
)
$ErrorActionPreference = 'Stop'
$defaultProjectRoot = Split-Path -Parent $PSScriptRoot
if ([string]::IsNullOrWhiteSpace($ProjectDirectory)) { $projectRoot = $defaultProjectRoot }
else { $projectRoot = (Resolve-Path -LiteralPath $ProjectDirectory).Path }
if ([string]::IsNullOrWhiteSpace($SimDirectory)) { $simRoot = Join-Path $defaultProjectRoot 'sim' }
else { $simRoot = (Resolve-Path -LiteralPath $SimDirectory).Path }
$customOutputDirectory = -not [string]::IsNullOrWhiteSpace($OutputDirectory)
if ($customOutputDirectory) {
    $outputRoot = $OutputDirectory
    if (-not [System.IO.Path]::IsPathRooted($outputRoot)) { $outputRoot = Join-Path $projectRoot $outputRoot }
    $reportName = if ($StartupOnly) { 'validation_hdmi_startup.log' } else { 'validation_hdmi_link.log' }
    $reportPath = Join-Path $outputRoot $reportName
} else {
    $outputRoot = Join-Path $projectRoot 'build'
    $reportPath = Join-Path $outputRoot 'validation_hdmi_link.log'
    if ($StartupOnly) { $reportPath = Join-Path $outputRoot 'validation_hdmi_startup_v23.log' }
}
$toolRoot = 'D:\modelsim\win64'
$gowinSh = $env:GOWIN_SH
if (-not [string]::IsNullOrWhiteSpace($gowinSh)) {
    if (-not (Test-Path -LiteralPath $gowinSh -PathType Leaf)) { throw "GOWIN_SH not found: $gowinSh" }
    $gowinRoot = Split-Path -Parent (Split-Path -Parent $gowinSh)
} elseif (-not [string]::IsNullOrWhiteSpace($env:GOWIN_HOME)) {
    $gowinRoot = $env:GOWIN_HOME
    if ((Split-Path -Leaf $gowinRoot) -ne 'IDE') { $gowinRoot = Join-Path $gowinRoot 'IDE' }
} else {
    $gowinCandidates = @(
        'D:\Gowin\Gowin_V1.9.12.04_x64\IDE',
        'D:\Gowin\compiler\Gowin\Gowin_V1.9.12.04_x64\IDE'
    )
    $gowinRoot = $gowinCandidates | Where-Object { Test-Path -LiteralPath (Join-Path $_ 'simlib\gw5a\prim_sim.v') -PathType Leaf } | Select-Object -First 1
    if ([string]::IsNullOrWhiteSpace($gowinRoot)) { throw 'Gowin GW5A primitive library not found; set GOWIN_HOME or GOWIN_SH.' }
}
$primitiveLib = Join-Path $gowinRoot 'simlib\gw5a\prim_sim.v'
if (-not (Test-Path -LiteralPath $primitiveLib -PathType Leaf)) { throw "Gowin primitive library not found: $primitiveLib" }
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('sim_60k_hdmi_' + [guid]::NewGuid().ToString('N'))
$report = [System.Collections.Generic.List[string]]::new()
$failed = $false
$pllFile = Join-Path $projectRoot 'src/hdmi_spectrum/gowin_pll/gowin_pll.v'
$pllText = [System.IO.File]::ReadAllText($pllFile)
$primitiveText = [System.IO.File]::ReadAllText($primitiveLib)
$pllaModelMatch = [regex]::Match($primitiveText, '(?s)module\s+PLLA\s*\(.*?endmodule')
$pllaModelSupportsMdrpReadback = $pllaModelMatch.Success -and ($pllaModelMatch.Value -match '(?im)(?:assign\s+MDRDO\b|MDRDO\s*<=)')
$report.Add('60K HDMI physical-link simulation')
$report.Add(('Run time: {0:yyyy-MM-dd HH:mm:ss zzz}' -f (Get-Date)))
$report.Add("Project/source root: $projectRoot")
$report.Add("Simulation directory: $simRoot")
$report.Add("Output directory: $outputRoot")
$report.Add("Simulator: ModelSim SE-64 at $toolRoot")
$report.Add("Vendor primitive model: $primitiveLib")
$report.Add(('PLLA MDRP readback model: {0}' -f $(if ($pllaModelSupportsMdrpReadback) { 'present' } else { 'not implemented (MDRDO has no driver in module)' })))
$report.Add('Coverage: DVI/TMDS encoder, full-frame timing, Gowin vendor OSER10 and TLVDS_OBUF use ideal pixel/serial clocks. A separate reset clock models physical PLLA CLKOUT2 duty trim: rising edge +100 ps, falling edge aligned to pixel clock (high pulse 3.233333 ns). It tests asynchronous OSER reset assertion, release on exactly three phase-clock rising edges, independent phase-clock gating, stopped-clock restart, and all three serialized control words. Top-level startup, HPD, lock qualification, and MAC reset edge sequencing use deterministic network/display and PLL clock stubs.')
$report.Add('PLL scope: current Gowin_PLL and vendor PLL_INIT sources are compiled, and their configured output rates are checked statically. The installed prim_sim.v declares MDCLK/MDOPC/MDAINC/MDWDI/MDRDO but has no MDRDO driver or MDRP register/readback behavior; hardware PLL initialization is not functionally validated by this test suite.')

function Invoke-LoggedCommand {
    param([string]$Label, [string]$Executable, [string[]]$Arguments, [switch]$RequirePass, [string]$PassMarker = 'TB_HDMI_LINK_PASS')
    $report.Add('')
    $report.Add("[$Label]")
    $report.Add(('Command: {0} {1}' -f $Executable, ($Arguments -join ' ')))
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = & $Executable @Arguments 2>&1; $exitCode = $LASTEXITCODE }
    finally { $ErrorActionPreference = $saved }
    $lines = @($output | ForEach-Object { $_.ToString() })
    foreach ($line in $lines) { $report.Add($line) }
    if ($exitCode -ne 0) { throw "$Label exit code $exitCode" }
    $joined = $lines -join "`n"
    if ($joined -match '(?im)^\s*(?:#\s*)?(?:\*\*\s*)?(?:FATAL|FAIL(?:URES)?)(?:\b|:)') { throw "$Label output contains FATAL/FAIL" }
    if ($RequirePass -and $joined -notmatch [regex]::Escape($PassMarker)) { throw "$Label did not report $PassMarker" }
}

try {
    if ($PixelMHz -le 0 -or $SerialMHz -le 0) { throw 'PixelMHz and SerialMHz must be positive integers.' }
    $required = @('FCLKIN','IDIV_SEL','FBDIV_SEL','MDIV_SEL','MDIV_FRAC_SEL','ODIV0_SEL','ODIV0_FRAC_SEL','ODIV1_SEL','CLKOUT0_EN','CLKOUT1_EN')
    $pllParameters = @{}
    foreach ($name in $required) {
        $parameterMatch = [regex]::Match($pllText, '(?im)^\s*defparam\s+PLL_inst\.' + [regex]::Escape($name) + '\s*=\s*([^;]+);')
        if (-not $parameterMatch.Success) { throw "HDMI PLL configuration is incomplete: missing defparam PLL_inst.$name in $pllFile. No frequency assertion was run." }
        $pllParameters[$name] = $parameterMatch.Groups[1].Value.Trim()
        $report.Add(('PLL config {0} = {1}' -f $name, $pllParameters[$name]))
    }
    if ($pllParameters['CLKOUT0_EN'].Trim('"').ToUpperInvariant() -ne 'TRUE' -or $pllParameters['CLKOUT1_EN'].Trim('"').ToUpperInvariant() -ne 'TRUE') {
        throw 'The pixel/serializer PLL outputs are disabled in Gowin_PLL parameters.'
    }
    function Get-PLLNumber([string]$Name) {
        $raw = $pllParameters[$Name].Trim().Trim('"')
        $number = 0.0
        if (-not [double]::TryParse($raw, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$number)) {
            throw "PLL parameter $Name is not numeric: $raw"
        }
        return $number
    }
    $vcoMHz = (Get-PLLNumber 'FCLKIN') * (Get-PLLNumber 'FBDIV_SEL') / (Get-PLLNumber 'IDIV_SEL') * ((Get-PLLNumber 'MDIV_SEL') + (Get-PLLNumber 'MDIV_FRAC_SEL') / 8.0)
    $configuredPixelMHz = $vcoMHz / ((Get-PLLNumber 'ODIV0_SEL') + (Get-PLLNumber 'ODIV0_FRAC_SEL') / 8.0)
    $configuredSerialMHz = $vcoMHz / (Get-PLLNumber 'ODIV1_SEL')
    $report.Add(('Derived PLL rates: pixel={0:F6} MHz, serial={1:F6} MHz' -f $configuredPixelMHz, $configuredSerialMHz))
    if ([math]::Abs($configuredPixelMHz - $PixelMHz) -gt [math]::Max(0.1, $PixelMHz*0.005) -or [math]::Abs($configuredSerialMHz - $SerialMHz) -gt [math]::Max(0.1, $SerialMHz*0.005)) {
        throw ('Requested frequency expectations pixel={0:F3}/serial={1:F3} MHz disagree with wrapper parameters pixel={2:F3}/serial={3:F3} MHz. Pass matching -PixelMHz/-SerialMHz or correct the PLL.' -f $PixelMHz,$SerialMHz,$configuredPixelMHz,$configuredSerialMHz)
    }
    $phyFile = Join-Path $projectRoot 'src/hdmi_spectrum/dvi-tx/dvi_tx_tmds_phy.v'
    $topFile = Join-Path $projectRoot 'src/ethernet_hdmi_top.v'
    $hasResetPhasePort = (Test-Path -LiteralPath $phyFile -PathType Leaf) -and ([System.IO.File]::ReadAllText($phyFile) -match '(?im)\breset_phase_clock\b')
    if ($hasResetPhasePort) {
        foreach ($name in @('CLKOUT2_EN','ODIV2_SEL','CLKOUT2_PE_COARSE','CLKOUT2_PE_FINE','DYN_PE2_SEL','CLKOUT2_DT_DIR','CLKOUT2_DT_STEP',
                            'CLKOUT5_EN','ODIV5_SEL','CLKOUT5_PE_COARSE','CLKOUT5_PE_FINE','DYN_PE5_SEL')) {
            $parameterMatch = [regex]::Match($pllText, '(?im)^\s*defparam\s+PLL_inst\.' + [regex]::Escape($name) + '\s*=\s*([^;]+);')
            if (-not $parameterMatch.Success) { throw "Reset-phase PLL configuration is incomplete: missing defparam PLL_inst.$name in $pllFile." }
            $pllParameters[$name] = $parameterMatch.Groups[1].Value.Trim()
            $report.Add(('Phase PLL config {0} = {1}' -f $name, $pllParameters[$name]))
        }
        $dutyDirection = $pllParameters['CLKOUT2_DT_DIR'].Trim().ToLowerInvariant().Replace(' ', '')
        if ($pllParameters['CLKOUT2_EN'].Trim('"').ToUpperInvariant() -ne 'TRUE' -or
            (Get-PLLNumber 'ODIV2_SEL') -ne 5 -or
            (Get-PLLNumber 'CLKOUT2_PE_COARSE') -ne 0 -or
            (Get-PLLNumber 'CLKOUT2_PE_FINE') -ne 0 -or
            $pllParameters['DYN_PE2_SEL'].Trim('"').ToUpperInvariant() -ne 'FALSE' -or
            $dutyDirection -ne "1'b0" -or
            (Get-PLLNumber 'CLKOUT2_DT_STEP') -ne 2 -or
            $pllParameters['CLKOUT5_EN'].Trim('"').ToUpperInvariant() -ne 'TRUE' -or
            (Get-PLLNumber 'ODIV5_SEL') -ne 10 -or
            (Get-PLLNumber 'CLKOUT5_PE_COARSE') -ne 0 -or
            (Get-PLLNumber 'CLKOUT5_PE_FINE') -ne 0 -or
            $pllParameters['DYN_PE5_SEL'].Trim('"').ToUpperInvariant() -ne 'FALSE') {
            throw 'Physical CLKOUT2 reset output must be /5, PE=(0,0), DT_DIR=0/STEP=2, with dynamic phase disabled; physical CLKOUT5 DSP output must be /10, PE=(0,0), with dynamic phase disabled.'
        }
        $configuredPhaseMHz = $vcoMHz / (Get-PLLNumber 'ODIV2_SEL')
        $configuredDspMHz = $vcoMHz / (Get-PLLNumber 'ODIV5_SEL')
        if ([math]::Abs($configuredPhaseMHz - $configuredPixelMHz) -gt 0.001 -or [math]::Abs($configuredDspMHz - 75.0) -gt 0.001) {
            throw 'Physical CLKOUT2 reset frequency must match the pixel rate and physical CLKOUT5 DSP frequency must be 75 MHz.'
        }
        $pllWrapperFile = Join-Path $projectRoot 'src/hdmi_spectrum/gowin_pll/gowin_pll.v'
        $pllWrapperText = [System.IO.File]::ReadAllText($pllWrapperFile)
        if ($pllWrapperText -notmatch '(?im)\.CLKOUT2\s*\(\s*clkout5\s*\)' -or
            $pllWrapperText -notmatch '(?im)\.CLKOUT5\s*\(\s*clkout2\s*\)') {
            throw 'Gowin_PLL wrapper must map physical PLLA CLKOUT2 to semantic clkout5 (reset) and physical CLKOUT5 to semantic clkout2 (DSP).'
        }
        $topText = [System.IO.File]::ReadAllText($topFile)
        if ($topText -notmatch '(?im)\.clkout5\s*\(\s*clk_reset_phase\s*\)' -or
            $topText -notmatch '(?im)\.reset_phase_clock\s*\(\s*clk_reset_phase\s*\)') {
            throw 'Top-level wiring does not connect the semantic reset output to the DVI reset_phase_clock port.'
        }
        $report.Add(('Physical CLKOUT2 reset output maps through wrapper clkout5 at {0:F6} MHz, PE=(0,0), DT_DIR=0/STEP=2; rising edge +0.100 ns, falling edge aligned to pixel clock (3.233333 ns high pulse).' -f $configuredPhaseMHz))
        $report.Add(('Physical CLKOUT5 maps through wrapper clkout2 to DSP at {0:F6} MHz, ODIV5=10; wrapper and top-level reset/DSP pin mapping statically verified.' -f $configuredDspMHz))
    }
    foreach ($tool in @('vlib.exe','vmap.exe','vlog.exe','vsim.exe')) {
        if (-not (Test-Path -LiteralPath (Join-Path $toolRoot $tool) -PathType Leaf)) { throw "Missing ModelSim tool: $(Join-Path $toolRoot $tool)" }
    }
    if (-not (Test-Path -LiteralPath $primitiveLib -PathType Leaf)) { throw "Missing Gowin gw5a primitive simulation library: $primitiveLib" }
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
    $ini = Join-Path (Split-Path -Parent $toolRoot) 'modelsim.ini'
    if (-not (Test-Path -LiteralPath $ini -PathType Leaf)) { throw "Missing ModelSim template: $ini" }
    Copy-Item -LiteralPath $ini -Destination (Join-Path $tempRoot 'modelsim.ini')
    Push-Location -LiteralPath $tempRoot
    Invoke-LoggedCommand 'Create isolated DVI ModelSim library' (Join-Path $toolRoot 'vlib.exe') @('link')
    Invoke-LoggedCommand 'Map DVI work library' (Join-Path $toolRoot 'vmap.exe') @('link','link')
    $sources = @(
        $primitiveLib,
        (Join-Path $projectRoot 'src/hdmi_spectrum/gowin_pll/pll_init.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/gowin_pll/gowin_pll.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/spectrum/reset_sync.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/video-misc/video_timing_ctrl.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/dvi-tx/dvi_tx_tmds_enc.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/dvi-tx/dvi_tx_tmds_phy.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/dvi-tx/dvi_tx_clk_drv.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/dvi-tx/dvi_tx_top.v'),
        (Join-Path $simRoot 'tb_hdmi_link.sv'),
        (Join-Path $simRoot 'tb_hdmi_serializer_restart.sv')
    )
    Invoke-LoggedCommand 'Compile vendor primitives, PLL/PLL_INIT source, and HDMI RTL' (Join-Path $toolRoot 'vlog.exe') (@('-work','link','-sv') + $sources)
    if (-not $StartupOnly) {
        $simArgs = @('-c','-quiet','-lib','link','tb_hdmi_link',("+PIXEL_MHZ=$PixelMHz"),("+SERIAL_MHZ=$SerialMHz"),'-do','run -all; quit -f')
        Invoke-LoggedCommand 'Run HDMI link testbench' (Join-Path $toolRoot 'vsim.exe') $simArgs -RequirePass
        $restartArgs = @('-c','-quiet','-lib','link','tb_hdmi_serializer_restart','-do','run -all; quit -f')
        Invoke-LoggedCommand 'Run independently gated reset-phase clock serializer restart testbench' (Join-Path $toolRoot 'vsim.exe') $restartArgs -RequirePass -PassMarker 'TB_HDMI_SERIALIZER_RESTART_PASS'
    }
    Invoke-LoggedCommand 'Create isolated startup ModelSim library' (Join-Path $toolRoot 'vlib.exe') @('startup')
    Invoke-LoggedCommand 'Map startup work library' (Join-Path $toolRoot 'vmap.exe') @('startup','startup')
    $startupSources = @(
        $primitiveLib,
        (Join-Path $simRoot 'hdmi_startup_stubs.v'),
        (Join-Path $projectRoot 'src/ethernet/stream_async_fifo.v'),
        (Join-Path $projectRoot 'src/ethernet/rx_frame_queue.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/spectrum/key_state_cdc.v'),
        (Join-Path $projectRoot 'src/ethernet/key_stream_guard.v'),
        (Join-Path $projectRoot 'src/ethernet/packet_counter.v'),
        (Join-Path $projectRoot 'src/ethernet/udp_status_tx.v'),
        (Join-Path $projectRoot 'src/ethernet/mac_tx_arbiter.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/spectrum/reset_sync.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/video-misc/video_timing_ctrl.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/dvi-tx/dvi_tx_tmds_enc.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/dvi-tx/dvi_tx_tmds_phy.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/dvi-tx/dvi_tx_clk_drv.v'),
        (Join-Path $projectRoot 'src/hdmi_spectrum/dvi-tx/dvi_tx_top.v'),
        (Join-Path $projectRoot 'src/ethernet_hdmi_top.v'),
        (Join-Path $simRoot 'tb_key_state_cdc.sv'),
        (Join-Path $simRoot 'tb_hdmi_startup.sv')
    )
    $report.Add('')
    $report.Add('[SHA256 inputs: compiled project, testbench, stubs, and vendor primitive source]')
    foreach ($inputPath in @($sources + $startupSources | Select-Object -Unique)) {
        if (-not (Test-Path -LiteralPath $inputPath -PathType Leaf)) { throw "Simulation input is missing: $inputPath" }
        $inputHash = (Get-FileHash -LiteralPath $inputPath -Algorithm SHA256).Hash.ToLowerInvariant()
        $report.Add(('{0}  {1}' -f $inputHash, $inputPath))
    }
    Invoke-LoggedCommand 'Compile startup top with real CDC/guard/telemetry RTL and deterministic PHY/display/PLL stubs' (Join-Path $toolRoot 'vlog.exe') (@('-work','startup','-sv') + $startupSources)
    $cdcArgs = @('-c','-quiet','-lib','startup','tb_key_state_cdc','-do','run -all; quit -f')
    Invoke-LoggedCommand 'Run 88-bit keys and 96-bit telemetry CDC test' (Join-Path $toolRoot 'vsim.exe') $cdcArgs -RequirePass -PassMarker 'TB_KEY_STATE_CDC_PASS'
    $startupArgs = @('-c','-quiet','-lib','startup','tb_hdmi_startup','-do','run -all; quit -f')
    Invoke-LoggedCommand 'Run startup/HPD lock qualification testbench' (Join-Path $toolRoot 'vsim.exe') $startupArgs -RequirePass -PassMarker 'TB_HDMI_STARTUP_PASS'
    $report.Add('')
    if ($StartupOnly) {
        $report.Add('Result: PASS (startup-only mode). Top-level startup/HPD/MAC reset test passed with deterministic clock stub; no PLL or DVI serial-link claims are made.')
    } else {
        $report.Add("Result: PASS (scoped). DVI/OSER10/TLVDS link and complete frame passed with ideal pixel=$PixelMHz MHz and serial=$SerialMHz MHz testbench clocks; reset-phase restart passed with the idealized rising-edge-only +100 ps duty-trim waveform; startup/HPD/MAC reset test passed with deterministic PLL clock stubs. The duty-trim waveform is modeled, not produced by PLLA; hardware PLL_INIT behavior is unverified because the installed PLLA simulation model lacks MDRP readback.")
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
    if (-not (Test-Path -LiteralPath $outputRoot)) { New-Item -ItemType Directory -Path $outputRoot -Force | Out-Null }
    $pending = $reportPath + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [System.IO.File]::WriteAllLines($pending, $report, (New-Object System.Text.UTF8Encoding($true)))
        Move-Item -LiteralPath $pending -Destination $reportPath -Force
    } catch {
        $fallbackDir = Join-Path $projectRoot 'build/hdmi_sim_fallback'
        New-Item -ItemType Directory -Path $fallbackDir -Force | Out-Null
        $fallbackReport = Join-Path $fallbackDir 'validation_hdmi_sim.log'
        $report.Add(('Primary report path unavailable ({0}); wrote fallback report.' -f $reportPath))
        try {
            [System.IO.File]::WriteAllLines($fallbackReport, $report, (New-Object System.Text.UTF8Encoding($true)))
            $reportPath = $fallbackReport
        } catch {
            $failed = $true
            Write-Warning ('Could not write primary or fallback HDMI report: {0}' -f $_.Exception.Message)
        }
    }
}
if ($failed) { exit 1 }
if ($StartupOnly) { Write-Output "Startup/HPD/MAC reset simulation passed with deterministic clock stubs; report: $reportPath" }
else { Write-Output "HDMI simulation completed; DVI and startup tests passed within stated clock-model limits; report: $reportPath" }
