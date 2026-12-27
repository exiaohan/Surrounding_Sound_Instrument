# Dot-source this script in the project terminal: . .\activate-idf.ps1
# Activates the ESP-IDF installation configured on this machine. IDF_PATH and
# IDF_TOOLS_PATH are taken from the environment (ESP-IDF installer or VS Code
# extension settings); this script stores no machine-specific paths.
$taskToolsRoot = $env:IDF_TOOLS_PATH
if (-not $env:IDF_PATH -or -not $taskToolsRoot) {
    throw 'IDF_PATH and IDF_TOOLS_PATH must be set before activating ESP-IDF'
}
$taskIdfProfile = Get-ChildItem -LiteralPath $taskToolsRoot -Filter 'Microsoft.*.PowerShell_profile.ps1' -File |
    Select-Object -First 1
if (-not $taskIdfProfile) {
    throw "ESP-IDF activation script not found under IDF_TOOLS_PATH: $taskToolsRoot"
}
$taskPython = Get-ChildItem -Path (Join-Path $taskToolsRoot 'python') -Recurse -Filter 'python.exe' -File -ErrorAction SilentlyContinue |
    Where-Object { $_.FullName -match '[\\/]venv[\\/]Scripts[\\/]python\.exe$' } |
    Select-Object -First 1
if ($taskPython) {
    $env:PYTHON = $taskPython.FullName
}
$env:PYTHONUTF8 = '1'
. $taskIdfProfile.FullName
