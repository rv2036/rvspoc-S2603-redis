[CmdletBinding()]
param(
    [string]$RunId = "qemu-full-$(Get-Date -Format 'yyyyMMdd-HHmmss')",
    [ValidateSet('runtest', 'runtest-cluster', 'runtest-sentinel')]
    [string[]]$Driver = @('runtest', 'runtest-cluster', 'runtest-sentinel'),
    [ValidateSet(128, 256, 512)]
    [int]$RvvVlen = 128,
    [string[]]$SkipUnit = @(),
    [switch]$ForceRebuild
)

$ErrorActionPreference = 'Stop'
$configDir = Split-Path -Parent $PSScriptRoot
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $configDir '../../..'))
$resultsDir = [System.IO.Path]::GetFullPath((Join-Path $configDir "../../../../../results/$RunId"))
$qemuCacheDir = [System.IO.Path]::GetFullPath((Join-Path $configDir '../../../../../results/.qemu-cache'))
$imageHashStamp = Join-Path $qemuCacheDir 'container-image.sha256'
$imageName = 's2603-redis-qemu:local'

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

function Get-ConfigRelativePath {
    param([string]$Path)

    $basePath = [System.IO.Path]::GetFullPath($configDir).TrimEnd('\') + '\'
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if (-not $fullPath.StartsWith($basePath, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Image input is outside the S2603 container config: $fullPath"
    }
    return $fullPath.Substring($basePath.Length).Replace('\', '/')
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

    @(
        "RUN_ID=$RunId"
        "REDIS_COMMIT=$(git -C $repoRoot rev-parse HEAD)"
        'SCALAR_CFLAGS=-O3 -march=rv64gc -mabi=lp64d'
        'RVV_CFLAGS=-O3 -march=rv64gc -mabi=lp64d S2603_RVV_OBJ_MARCH=1 (rvv_resp.o/rvv_mem.o/bitops.o/lzf_c.o/hyperloglog.o/hnsw_rvv.o/rvv_coverage.o use rv64gcv)'
        "QEMU_RVV_VLEN=$RvvVlen"
        'QEMU_CPU_TEMPLATE=rv64,v=true,vlen=<VLEN>,vext_spec=v1.0'
        'CONTAINER_CONFIG=docs/config/local-qemu'
        "QEMU_IMAGE=$imageName"
        "QEMU_IMAGE_ID=$imageId"
        "QEMU_IMAGE_INPUT_SHA256=$imageHash"
        "QEMU_IMAGE_ACTION=$(if ($reuseImage) { 'reuse' } else { 'rebuild' })"
        'QEMU_BUILD_CACHE=s2603-qemu-cache'
        "QEMU_BUILD_CACHE_INPUT_SHA256=$buildCacheHash"
        "QEMU_FORCE_REBUILD=$(if ($ForceRebuild) { '1' } else { '0' })"
        "QEMU_FULL_DRIVERS=$($Driver -join ',')"
        "QEMU_SKIP_UNITS=$($SkipUnit -join ',')"
    ) | Set-Content -Encoding ascii (Join-Path $resultsDir 'metadata.env')

    $env:S2603_FULL_DRIVERS = $Driver -join ','
    $env:S2603_FULL_RVV_VLEN = "$RvvVlen"
    $env:S2603_BUILD_JOBS = if ($env:S2603_BUILD_JOBS) { $env:S2603_BUILD_JOBS } else { '2' }
    $env:S2603_INCREMENTAL_BUILDS = '1'
    $env:S2603_BUILD_CACHE_TAG = $buildCacheHash
    $env:S2603_BUILD_CACHE_LEGACY_TAGS = $imageHash
    if ($ForceRebuild) { $env:S2603_FORCE_REBUILD = '1' } else { Remove-Item Env:S2603_FORCE_REBUILD -ErrorAction SilentlyContinue }
    if ($SkipUnit.Count -gt 0) {
        $env:S2603_TEST_ARGS = (($SkipUnit | ForEach-Object { "--skipunit $_" }) -join ' ')
    }
    else {
        Remove-Item Env:S2603_TEST_ARGS -ErrorAction SilentlyContinue
    }
    $suiteLog = Join-Path $resultsDir 'full-regression-suite.out'
    $suiteResult = Invoke-Docker -Arguments @('compose', 'run', '--rm', '--no-deps', '-T', 'qemu-rvv', '/bin/sh', '/source/docs/config/local-qemu/scripts/run-full-regression-suite.sh', '/source', "/results/$RunId") -OutputPath $suiteLog
    if ($suiteResult.ExitCode -ne 0) { throw "Failed: $suiteLog" }

    $driverList = $Driver -join ', '
    $skipUnitLine = if ($SkipUnit.Count -gt 0) {
        "- This run additionally applied `--skipunit` to `runtest`: $($SkipUnit -join ', ')."
    }
    else {
        '- No extra unit was skipped in this run.'
    }
    @(
        '# S2603 local full regression',
        '',
        '- Treat the raw `.out`, `.err`, `.exit`, and `artifacts-*` entries in this directory as the authoritative record for this run.',
        "- This script reuses the dual-build tree in `s2603-qemu-cache` by default. When source changes do not affect binaries, it records `S2603_BUILD_SCOPE=none` and then runs: $driverList.",
        '- Incremental runs write affected binaries to `build-scope-*.out` as `S2603_BUILD_TARGETS`: server-only objects rebuild only the server group, while shared-object hits additionally rebuild `redis-cli` or `redis-benchmark`; modules rebuild only when `S2603_BUILD_MODULES=1`.',
        '- A clean dual-variant rebuild happens only on the first run, on flags/Makefile changes, on dependency-graph invalidation, or when `-ForceRebuild` is set explicitly.',
        '- Full RVV regression currently uses a single VLEN. Cross-VLEN correctness still comes from the 128/256/512 target matrix in `run-required-checks.ps1`.',
        $skipUnitLine,
        '- The container image is reused by hashing the actual image build inputs (`Dockerfile`, `qemu-rvv.sh`, `redis-smoke.sh`); compose/runtime-script changes reuse the image and only affect the run phase.'
    ) | Set-Content -Encoding utf8 (Join-Path $resultsDir 'summary.md')
}
finally {
    Remove-Item Env:S2603_FULL_DRIVERS -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_FULL_RVV_VLEN -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_BUILD_JOBS -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_INCREMENTAL_BUILDS -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_BUILD_CACHE_TAG -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_BUILD_CACHE_LEGACY_TAGS -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_FORCE_REBUILD -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_TEST_ARGS -ErrorAction SilentlyContinue
    Pop-Location
}
