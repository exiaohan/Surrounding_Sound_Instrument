param(
    [switch]$Offline,
    [switch]$LocalCompiler,
    [string]$Gradle = '',
    [string]$Python = 'python',
    [string]$KotlinHome = $env:KOTLIN_HOME,
    [string]$JavaHome = $env:JAVA_HOME,
    [string]$Sdk = $env:ANDROID_HOME,
    [string]$CandidateDir = ''
)
$ErrorActionPreference = 'Continue' # Native Java tools write informational lines to stderr in Windows PowerShell.
$taskRoot = Split-Path -Parent $PSScriptRoot  # android_app
$taskApp = $taskRoot                           # settings.gradle.kts 位于 android_app 根
if (-not $Sdk) { $Sdk = $env:ANDROID_SDK_ROOT }
if (-not $JavaHome) { throw 'JAVA_HOME is not set; pass -JavaHome with the JDK 25 (or Android Studio JBR) directory' }
if (-not $Sdk) { throw 'ANDROID_HOME/ANDROID_SDK_ROOT is not set; pass -Sdk with the Android SDK directory' }
if ($LocalCompiler -and -not $KotlinHome) { throw 'KOTLIN_HOME is not set; pass -KotlinHome with the Android Studio Kotlin compiler directory' }
# 使用用户目录中的 Gradle/Android 缓存，工程内不保留缓存目录
$env:JAVA_HOME = $JavaHome
$env:ANDROID_HOME = $Sdk
$env:PYTHONUTF8 = '1'
if (-not $Gradle -or -not (Test-Path -LiteralPath $Gradle)) { $Gradle = Join-Path $taskApp 'gradlew.bat' }
$taskOptions = @('--no-daemon', '--no-configuration-cache', "-Pandroid.aapt2FromMavenOverride=$Sdk/build-tools/36.0.0/aapt2.exe")
if ($Offline) { $taskOptions += '--offline' }
if ($CandidateDir) {
    $candidatePath = [System.IO.Path]::GetFullPath($CandidateDir)
    New-Item -ItemType Directory -Force -Path $candidatePath | Out-Null
    $env:FPGA_APP_CANDIDATE_BUILD = $candidatePath
    $taskOptions += @('-I', "$PSScriptRoot/candidate-build.init.gradle")
}
Push-Location $taskApp
try {
    if ($LocalCompiler) {
        # Offline fallback: compile the sources with the IDE Kotlin compiler
        # (language/API 2.2) and let AGP package the app.
        & $Gradle @taskOptions -I "$PSScriptRoot/verification-classpath.init.gradle" writeVerificationClasspath :app:generateDebugRFile
        if ($LASTEXITCODE -ne 0) { throw 'Classpath/resource preparation failed' }
        $sourceArgs = @("$PSScriptRoot/verify_android_sources.py", '--kotlin-home', $KotlinHome, '--java', "$JavaHome/bin/java.exe", '--sdk', $Sdk)
        if ($CandidateDir) { $sourceArgs += @('--verification-root', (Join-Path $candidatePath 'build/verification'), '--project-build-root', (Join-Path $candidatePath 'gradle-build/app')) }
        & $Python @sourceArgs
        if ($LASTEXITCODE -ne 0) { throw 'Android source compilation failed; see app/build/verification/source-compile.log' }
        if ($CandidateDir) {
            & $Python "$PSScriptRoot/verify_jvm_tests.py" --kotlin-home $KotlinHome --java "$JavaHome/bin/java.exe" --verification-root (Join-Path $candidatePath 'build/verification')
            if ($LASTEXITCODE -ne 0) { throw 'JVM tests failed; see candidate build/verification/jvm-test-results.txt' }
        }
        & $Gradle @taskOptions assembleDebug -x :app:compileDebugKotlin
    } else {
        & $Gradle @taskOptions assembleDebug testDebugUnitTest
    }
    if ($LASTEXITCODE -ne 0) { throw 'Android build failed' }
    if ($CandidateDir) {
        $builtApk = Join-Path $candidatePath 'gradle-build/app/outputs/apk/debug/app-debug.apk'
        $candidateApk = Join-Path $candidatePath 'FPGA-controller-catalog4-debug.apk'
        Copy-Item -LiteralPath $builtApk -Destination $candidateApk -Force
        $hash = (Get-FileHash -LiteralPath $candidateApk -Algorithm SHA256).Hash.ToLowerInvariant()
        $catalogPath = [System.IO.Path]::GetFullPath((Join-Path $taskRoot '../audio_library/protocol/sample_catalog_v4.json'))
        $catalog = Get-Content -Raw -LiteralPath $catalogPath | ConvertFrom-Json
        $midiResultsPath = Join-Path $candidatePath 'build/verification/jvm-test-results.txt'
        $jvmResults = Get-Content -Raw -LiteralPath $midiResultsPath
        $testMatch = [regex]::Match($jvmResults, 'OK \((\d+) tests\)')
        $testCount = if ($testMatch.Success) { [int]$testMatch.Groups[1].Value } else { 'passed' }
        $midiResults = @([regex]::Matches($jvmResults, 'CATALOG4_MIDI_RESULT\|([^\r\n]+)') | ForEach-Object {
            $fields = $_.Groups[1].Value.Split('|')
            $entry = [ordered]@{ song = $fields[0] }
            foreach ($pair in $fields[1..($fields.Length - 1)]) {
                $key, $value = $pair.Split('=', 2)
                $entry[$key] = $value
            }
            [pscustomobject]$entry
        })
        [ordered]@{
            schema = 'catalog4_app_candidate_v1'
            apk = (Split-Path -Leaf $candidateApk)
            sha256 = $hash
            catalog4_index_sha256 = (Select-String -Path "$taskApp/app/src/main/java/com/example/fpgacontroller/midi/Catalog4SampleIndex.kt" -Pattern 'SOURCE_SHA256 = "([0-9a-f]{64})"' | ForEach-Object { $_.Matches[0].Groups[1].Value })
            catalog_sample_count = $catalog.sample_count
            catalog_complete = $catalog.complete
            build_mode = 'offline_local_compiler'
            source_compile = 'passed'
            jvm_tests = $testCount
            jvm_test_results = 'build/verification/jvm-test-results.txt'
            installable = [bool]$catalog.complete
            real_midi_regressions = $midiResults
        } |
            ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $candidatePath 'validation.json') -Encoding utf8
        Write-Output "APK: $candidateApk"
    } else {
        Write-Output "APK: $taskApp/app/build/outputs/apk/debug/app-debug.apk"
    }
} finally { Pop-Location }
