param(
    [string]$IdfPath = $env:IDF_PATH,
    [string]$ToolsRoot = $env:IDF_TOOLS_PATH
)
$ErrorActionPreference = 'Continue'
if (-not $IdfPath -or -not $ToolsRoot) {
    throw 'IDF_PATH and IDF_TOOLS_PATH must be set; pass -IdfPath/-ToolsRoot to override'
}
$taskProject = Split-Path -Parent $PSScriptRoot  # esp32_firmware 工程根
$taskCmake = Join-Path $ToolsRoot 'cmake/4.0.3/bin/cmake.exe'
$taskPython = Join-Path $ToolsRoot 'python/v6.1/venv/Scripts/python.exe'
$env:IDF_PATH = $IdfPath
$env:IDF_TOOLS_PATH = $ToolsRoot
$env:IDF_PYTHON_ENV_PATH = Join-Path $ToolsRoot 'python/v6.1/venv'
$env:IDF_COMPONENT_MANAGER = '0'
$env:ESP_ROM_ELF_DIR = Join-Path $ToolsRoot 'esp-rom-elfs/20241011'
$env:GIT_CONFIG_COUNT = '1'
$env:GIT_CONFIG_KEY_0 = 'safe.directory'
$env:GIT_CONFIG_VALUE_0 = $IdfPath
$env:PATH = "$ToolsRoot/xtensa-esp-elf/esp-15.2.0_20251204/xtensa-esp-elf/bin;$ToolsRoot/ninja/1.12.1;$ToolsRoot/cmake/4.0.3/bin;" + $env:PATH
& $taskCmake -S $taskProject -B "$taskProject/build" -G Ninja -DIDF_TARGET=esp32s3 "-DPYTHON=$taskPython" -DCCACHE_ENABLE=0
if ($LASTEXITCODE -ne 0) { throw 'ESP configure failed' }
& $taskCmake --build "$taskProject/build" -j 6
if ($LASTEXITCODE -ne 0) { throw 'ESP build failed' }
Write-Output "Firmware: $taskProject/build/FPGA2026.bin"
