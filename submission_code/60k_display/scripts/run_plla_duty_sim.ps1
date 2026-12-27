param([string]$OutputDirectory = 'build/duty_hdmi_validation')
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$outputRoot = $OutputDirectory
if (-not [System.IO.Path]::IsPathRooted($outputRoot)) { $outputRoot = Join-Path $projectRoot $outputRoot }
$reportPath = Join-Path $outputRoot 'plla_static_duty_model.log'
$toolRoot = 'D:\modelsim\win64'
if (-not [string]::IsNullOrWhiteSpace($env:GOWIN_SH)) {
    $gowinIde = Split-Path -Parent (Split-Path -Parent $env:GOWIN_SH)
} elseif (-not [string]::IsNullOrWhiteSpace($env:GOWIN_HOME)) {
    $gowinIde = $env:GOWIN_HOME
    if ((Split-Path -Leaf $gowinIde) -ne 'IDE') { $gowinIde = Join-Path $gowinIde 'IDE' }
} else {
    $gowinIde = 'D:\Gowin\Gowin_V1.9.12.04_x64\IDE'
}
$primitiveLib = Join-Path $gowinIde 'simlib\gw5a\prim_sim.v'
$pllFile = Join-Path $projectRoot 'src/hdmi_spectrum/gowin_pll/gowin_pll.v'
$tbFile = Join-Path $projectRoot 'sim/tb_plla_static_duty.sv'
$tempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ('sim_plla_duty_' + [guid]::NewGuid().ToString('N'))
$report = [System.Collections.Generic.List[string]]::new()
$failed = $false

function Invoke-Logged([string]$Label, [string]$Exe, [string[]]$ToolArgs, [string]$RequiredMarker = '') {
    $report.Add('')
    $report.Add("[$Label]")
    $report.Add(('Command: {0} {1}' -f $Exe, ($ToolArgs -join ' ')))
    $saved = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { $output = & $Exe @ToolArgs 2>&1; $exitCode = $LASTEXITCODE }
    finally { $ErrorActionPreference = $saved }
    $lines = @($output | ForEach-Object { $_.ToString() })
    foreach ($line in $lines) { $report.Add($line) }
    $joined = $lines -join "`n"
    if ($exitCode -ne 0 -or $joined -match '(?im)^\s*(?:#\s*)?(?:\*\*\s*)?(?:FATAL|FAIL(?:URES)?)(?:\b|:)') { throw "$Label failed (exit $exitCode)" }
    if ($RequiredMarker -and $joined -notmatch [regex]::Escape($RequiredMarker)) { throw "$Label did not report $RequiredMarker" }
}

try {
    $pllText = [System.IO.File]::ReadAllText($pllFile)
    $expected = @{
        ODIV0_SEL='5'; ODIV1_SEL='1'; ODIV2_SEL='5'; ODIV3_SEL='6'; ODIV4_SEL='30'; ODIV5_SEL='10'; ODIV6_SEL='8';
        MDIV_SEL='15'; CLKOUT2_DT_DIR="1'b0"; CLKOUT2_DT_STEP='2'; CLKOUT2_PE_COARSE='0'; CLKOUT2_PE_FINE='0'
    }
    foreach ($name in $expected.Keys) {
        $m = [regex]::Match($pllText, '(?im)^\s*defparam\s+PLL_inst\.' + [regex]::Escape($name) + '\s*=\s*([^;]+);')
        if (-not $m.Success -or $m.Groups[1].Value.Trim().Replace(' ', '') -ne $expected[$name].Replace(' ', '')) { throw "Main PLL wrapper does not match isolated test parameter $name=$($expected[$name])." }
    }
    foreach ($pattern in @('\.CLKOUT2\s*\(\s*clkout5\s*\)', '\.CLKOUT5\s*\(\s*clkout2\s*\)')) {
        if ($pllText -notmatch $pattern) { throw 'Main wrapper physical CLKOUT2/5 mapping changed; refusing stale isolated model test.' }
    }
    $report.Add('PLLA static duty-adjustment model test; no PLL_INIT instance or MDRP readback is present.')
    $report.Add(('Run time: {0:yyyy-MM-dd HH:mm:ss zzz}' -f (Get-Date)))
    $report.Add("Project/source root: $projectRoot")
    $report.Add("PLLA primitive source: $primitiveLib")
    $report.Add('Mapping: physical CLKOUT2 -> semantic clkout5/reset at 150 MHz; physical CLKOUT5 -> semantic clkout2/DSP at 75 MHz.')
    $report.Add('Only static divider/duty controls are checked. This is not PLL_INIT or board-level evidence.')
    foreach ($path in @($pllFile,$tbFile,$primitiveLib)) {
        $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        $report.Add(('{0}  {1}' -f $hash,$path))
    }
    foreach ($tool in @('vlib.exe','vmap.exe','vlog.exe','vsim.exe')) {
        if (-not (Test-Path -LiteralPath (Join-Path $toolRoot $tool) -PathType Leaf)) { throw "Missing ModelSim tool: $tool" }
    }
    New-Item -ItemType Directory -Path $tempRoot -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $toolRoot) 'modelsim.ini') -Destination (Join-Path $tempRoot 'modelsim.ini')
    Push-Location -LiteralPath $tempRoot
    Invoke-Logged 'Create isolated PLLA simulation library' (Join-Path $toolRoot 'vlib.exe') @('plla')
    Invoke-Logged 'Map isolated PLLA library' (Join-Path $toolRoot 'vmap.exe') @('plla','plla')
    Invoke-Logged 'Compile Gowin primitives and direct-PLLA testbench' (Join-Path $toolRoot 'vlog.exe') @('-work','plla','-sv',$primitiveLib,$tbFile)
    Invoke-Logged 'Run direct static PLLA divider/duty test' (Join-Path $toolRoot 'vsim.exe') @('-c','-quiet','-lib','plla','tb_plla_static_duty','-do','run -all; quit -f') 'TB_PLLA_STATIC_DUTY_PASS'
    $report.Add('')
    $report.Add('Result: PASS (PLLA primitive model static outputs only; PLL_INIT/MDRP/startup/hardware behavior not validated).')
} catch {
    $failed = $true
    $report.Add('')
    $report.Add(('Result: FAIL. {0}' -f $_.Exception.Message))
} finally {
    if ((Get-Location).Path -eq $tempRoot) { Pop-Location }
    if (Test-Path -LiteralPath $tempRoot) {
        try { Remove-Item -LiteralPath $tempRoot -Recurse -Force; $report.Add('Cleanup: unique TEMP simulation library removed.') }
        catch { $failed = $true; $report.Add("Cleanup failed; retained TEMP path: $tempRoot") }
    }
    New-Item -ItemType Directory -Path $outputRoot -Force | Out-Null
    [System.IO.File]::WriteAllLines($reportPath,$report,(New-Object System.Text.UTF8Encoding($true)))
}
if ($failed) { exit 1 }
Write-Output "Static PLLA model duty test completed; report: $reportPath"
