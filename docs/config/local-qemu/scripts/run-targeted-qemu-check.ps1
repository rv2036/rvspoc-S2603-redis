[CmdletBinding()]
param(
    [string]$RunId = "qemu-targeted-$(Get-Date -Format 'yyyyMMdd-HHmmss')",
    [ValidateSet('rv64gc', 'rv64gcv')]
    [string]$March = 'rv64gcv',
    [ValidateSet('runtest', 'runtest-cluster', 'runtest-sentinel')]
    [string]$Driver = 'runtest',
    [ValidateSet('targeted', 'full')]
    [string]$Scope,
    [ValidateSet('required', 'full', 'unit')]
    [string]$CacheProfile,
    [string]$TestUnit = 'unit/protocol',
    [string]$ExtraArgs = '',
    [ValidateSet(128, 256, 512)]
    [int]$Vlen = 128,
    [switch]$ForceRebuild
)

$ErrorActionPreference = 'Stop'
$configDir = Split-Path -Parent $PSScriptRoot
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $configDir '../../..'))
$resultsDir = [System.IO.Path]::GetFullPath((Join-Path $configDir "../../../../../results/$RunId"))
$qemuCacheDir = [System.IO.Path]::GetFullPath((Join-Path $configDir '../../../../../results/.qemu-cache'))
$imageHashStamp = Join-Path $qemuCacheDir 'container-image.sha256'
$imageName = 's2603-redis-qemu:local'

function Get-ConfigRelativePath {
    param([string]$Path)

    $basePath = [System.IO.Path]::GetFullPath($configDir).TrimEnd('\') + '\'
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if (-not $fullPath.StartsWith($basePath, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Image input is outside the S2603 container config: $fullPath"
    }
    return $fullPath.Substring($basePath.Length).Replace('\', '/')
}

function Invoke-Docker {
    param(
        [string[]]$Arguments,
        [string]$OutputPath
    )

    $previousErrorActionPreference = $ErrorActionPreference
    $output = @()
    try {
        $ErrorActionPreference = 'Continue'
        if ($PSBoundParameters.ContainsKey('OutputPath')) {
            & docker @Arguments *> $OutputPath
        }
        else {
            $output = @(& docker @Arguments)
        }
        $exitCode = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }

    return [pscustomobject]@{
        ExitCode = $exitCode
        Output = @($output)
    }
}

if (-not $PSBoundParameters.ContainsKey('Scope')) {
    $Scope = if ($Driver -eq 'runtest') { 'targeted' } else { 'full' }
}
if (-not $PSBoundParameters.ContainsKey('CacheProfile')) {
    $CacheProfile = if ($Scope -eq 'full') { 'full' } else { 'required' }
}
if ($Driver -ne 'runtest' -and $Scope -ne 'full') {
    throw '-Driver runtest-cluster/runtest-sentinel requires -Scope full.'
}
if ($Driver -ne 'runtest' -and $PSBoundParameters.ContainsKey('TestUnit') -and $TestUnit -ne 'unit/protocol') {
    throw '-TestUnit is only valid for -Driver runtest.'
}

function Get-SanitizedLabel {
    param([string]$Value)

    $label = $Value.Replace('\', '-').Replace('/', '-').Replace(' ', '-')
    $label = [System.Text.RegularExpressions.Regex]::Replace($label, '[^A-Za-z0-9._-]+', '-')
    $label = [System.Text.RegularExpressions.Regex]::Replace($label, '-+', '-').Trim('-')
    if ([string]::IsNullOrWhiteSpace($label)) {
        return 'run'
    }
    return $label
}

New-Item -ItemType Directory -Force -Path $resultsDir | Out-Null
New-Item -ItemType Directory -Force -Path $qemuCacheDir | Out-Null
Push-Location $configDir
try {
    $configResult = Invoke-Docker -Arguments @('compose', 'config', '-q')
    if ($configResult.ExitCode -ne 0) { throw 'S2603 container configuration is invalid.' }

    $imageInputs = @(
        (Join-Path $configDir 'Dockerfile')
        (Join-Path $configDir 'scripts/qemu-rvv.sh')
        (Join-Path $configDir 'scripts/redis-smoke.sh')
    )
    $imageHashText = (($imageInputs | ForEach-Object {
                $relativePath = Get-ConfigRelativePath $_
                '{0}  {1}' -f (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash.ToLowerInvariant(), $relativePath
            }) -join "`n")
    $imageHash = [System.BitConverter]::ToString(
        [System.Security.Cryptography.SHA256]::Create().ComputeHash(
            [System.Text.Encoding]::UTF8.GetBytes($imageHashText)
        )
    ).Replace('-', '').ToLowerInvariant()
    $buildCacheInputs = @(
        (Join-Path $configDir 'Dockerfile')
        (Join-Path $configDir 'scripts/qemu-rvv.sh')
    )
    $buildCacheHashText = (($buildCacheInputs | ForEach-Object {
                $relativePath = Get-ConfigRelativePath $_
                '{0}  {1}' -f (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash.ToLowerInvariant(), $relativePath
            }) -join "`n")
    $buildCacheHash = [System.BitConverter]::ToString(
        [System.Security.Cryptography.SHA256]::Create().ComputeHash(
            [System.Text.Encoding]::UTF8.GetBytes($buildCacheHashText)
        )
    ).Replace('-', '').ToLowerInvariant()
    $legacyImageHashes = @()
    foreach ($legacyInputs in @(
            @($imageInputs + (Join-Path $configDir 'compose.yaml')),
            @($imageInputs + (Join-Path $configDir 'scripts/run-rvv-unit-test.sh')),
            @($imageInputs + (Join-Path $configDir 'compose.yaml') + (Join-Path $configDir 'scripts/run-rvv-unit-test.sh'))
        )) {
        $legacyImageHashText = (($legacyInputs | ForEach-Object {
                    $relativePath = Get-ConfigRelativePath $_
                    '{0}  {1}' -f (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash.ToLowerInvariant(), $relativePath
                }) -join "`n")
        $legacyImageHashes += [System.BitConverter]::ToString(
            [System.Security.Cryptography.SHA256]::Create().ComputeHash(
                [System.Text.Encoding]::UTF8.GetBytes($legacyImageHashText)
            )
        ).Replace('-', '').ToLowerInvariant()
    }
    $imageExists = $true
    $imageInspectResult = Invoke-Docker -Arguments @('image', 'inspect', $imageName) -OutputPath $null
    if ($imageInspectResult.ExitCode -ne 0) { $imageExists = $false }
    $stampValue = if (Test-Path -LiteralPath $imageHashStamp) { (Get-Content -LiteralPath $imageHashStamp -Raw).Trim() } else { '' }
    $reuseImage = $imageExists -and ($stampValue -in (@($imageHash) + $legacyImageHashes))
    $buildLog = Join-Path $resultsDir 'container-build.log'
    if ($reuseImage) {
        if ($stampValue -ne $imageHash) {
            $imageHash | Set-Content -Encoding ascii $imageHashStamp
        }
        @(
            "S2603_QEMU_IMAGE_ACTION=reuse"
            "S2603_QEMU_IMAGE=$imageName"
            "S2603_QEMU_IMAGE_INPUT_SHA256=$imageHash"
        ) | Set-Content -Encoding ascii $buildLog
    }
    else {
        $buildResult = Invoke-Docker -Arguments @('compose', 'build') -OutputPath $buildLog
        if ($buildResult.ExitCode -ne 0) { throw 'S2603 container build failed.' }
        $imageHash | Set-Content -Encoding ascii $imageHashStamp
    }
    $imageIdResult = Invoke-Docker -Arguments @('image', 'inspect', '--format', '{{.Id}}', $imageName)
    if ($imageIdResult.ExitCode -ne 0) { throw 'S2603 container inspect failed.' }
    $imageId = ($imageIdResult.Output | Select-Object -Last 1).ToString().Trim()

    $cpu = "rv64,v=true,vlen=$Vlen,vext_spec=v1.0"
    $variantKey = if ($March -eq 'rv64gc') { 'scalar' } else { 'rvv' }
    $workRoot = switch ($CacheProfile) {
        'required' { "/cache/required-checks/$variantKey" }
        'full' { "/cache/full-regressions/$variantKey" }
        'unit' { "/cache/unit-tests/$March" }
    }
    $testLabel = if ($Scope -eq 'targeted') { $TestUnit } else { $Driver }
    $captureLabel = "$(Get-SanitizedLabel $March)-$(Get-SanitizedLabel $Driver)-$(Get-SanitizedLabel $Scope)-$(Get-SanitizedLabel $testLabel)-vlen$Vlen"
    $artifactDir = "/results/$RunId/artifacts-$captureLabel"
    $buildScopeFile = "/results/$RunId/build-scope-$captureLabel.out"

    @(
        "RUN_ID=$RunId"
        "REDIS_COMMIT=$(git -C $repoRoot rev-parse HEAD)"
        "TARGET_MARCH=$March"
        "TARGET_GLOBAL_MARCH=$(if ($March -eq 'rv64gcv') { 'rv64gc' } else { $March })"
        "TARGET_RVV_OBJ_MARCH=$(if ($March -eq 'rv64gcv') { '1' } else { 'none' })"
        "TARGET_DRIVER=$Driver"
        "TARGET_SCOPE=$Scope"
        "TARGET_CACHE_PROFILE=$CacheProfile"
        "TARGET_UNIT=$TestUnit"
        "TARGET_EXTRA_ARGS=$ExtraArgs"
        "QEMU_RVV_VLEN=$Vlen"
        "QEMU_CPU=$cpu"
        "QEMU_WORK_ROOT=$workRoot"
        'CONTAINER_CONFIG=docs/config/local-qemu'
        "QEMU_IMAGE=$imageName"
        "QEMU_IMAGE_ID=$imageId"
        "QEMU_IMAGE_INPUT_SHA256=$imageHash"
        "QEMU_IMAGE_ACTION=$(if ($reuseImage) { 'reuse' } else { 'rebuild' })"
        'QEMU_BUILD_CACHE=s2603-qemu-cache'
        "QEMU_BUILD_CACHE_INPUT_SHA256=$buildCacheHash"
        "QEMU_FORCE_REBUILD=$(if ($ForceRebuild) { '1' } else { '0' })"
        "RESULT_CAPTURE_LABEL=$captureLabel"
    ) | Set-Content -Encoding ascii (Join-Path $resultsDir 'metadata.env')

    $env:QEMU_CPU = $cpu
    $env:S2603_MARCH = $March
    $env:S2603_TEST_DRIVER = $Driver
    $env:S2603_TEST_SCOPE = $Scope
    $env:S2603_TEST_UNIT = $TestUnit
    $env:S2603_TEST_ARGS = $ExtraArgs
    $env:S2603_WORK_ROOT = $workRoot
    $env:S2603_BUILD_JOBS = if ($env:S2603_BUILD_JOBS) { $env:S2603_BUILD_JOBS } else { '2' }
    $env:S2603_INCREMENTAL_BUILDS = '1'
    $env:S2603_BUILD_CACHE_TAG = $buildCacheHash
    $env:S2603_BUILD_CACHE_LEGACY_TAGS = $imageHash
    $env:S2603_ARTIFACT_DIR = $artifactDir
    $env:S2603_BUILD_SCOPE_FILE = $buildScopeFile
    if ($ForceRebuild) { $env:S2603_FORCE_REBUILD = '1' } else { Remove-Item Env:S2603_FORCE_REBUILD -ErrorAction SilentlyContinue }

    $stdout = Join-Path $resultsDir "$captureLabel.out"
    $stderr = Join-Path $resultsDir "$captureLabel.err"
    $statusFile = Join-Path $resultsDir "$captureLabel.exit"
    $previousErrorActionPreference = $ErrorActionPreference
    try {
        $ErrorActionPreference = 'Continue'
        docker compose run --rm --no-deps -T qemu-rvv /bin/sh /source/docs/config/local-qemu/scripts/run-rvv-unit-test.sh /source 1> $stdout 2> $stderr
        $status = $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previousErrorActionPreference
    }
    Set-Content -Encoding ascii $statusFile "$status"
    if ($status -ne 0) {
        throw "Failed: $stdout"
    }

    @(
        '# S2603 targeted local QEMU check',
        '',
        '- Treat the raw `.out`, `.err`, `.exit`, `build-scope-*.out`, and `artifacts-*` entries in this directory as the authoritative record for this run.',
        '- This helper reuses `s2603-qemu-cache` by default; when the source tree does not affect binaries, it writes `S2603_BUILD_SCOPE=none` and reruns only the requested driver or single test.',
        "- Default cache profile for this run: ``$CacheProfile`` -> ``$workRoot``.",
        '- Use this helper for suspected flaky full-regression cases or for fast retests of one specific unit before rerunning the wider matrix.',
        "- Current capture: ``$captureLabel``."
    ) | Set-Content -Encoding utf8 (Join-Path $resultsDir 'summary.md')
}
finally {
    Remove-Item Env:QEMU_CPU -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_MARCH -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_TEST_DRIVER -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_TEST_SCOPE -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_TEST_UNIT -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_TEST_ARGS -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_WORK_ROOT -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_BUILD_JOBS -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_INCREMENTAL_BUILDS -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_BUILD_CACHE_TAG -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_BUILD_CACHE_LEGACY_TAGS -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_ARTIFACT_DIR -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_BUILD_SCOPE_FILE -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_FORCE_REBUILD -ErrorAction SilentlyContinue
    Pop-Location
}
