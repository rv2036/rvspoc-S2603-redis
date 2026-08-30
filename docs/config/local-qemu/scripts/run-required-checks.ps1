[CmdletBinding()]
param(
    [string]$RunId = "qemu-required-$(Get-Date -Format 'yyyyMMdd-HHmmss')",
    [ValidateSet('protocol', 'bitops', 'hyperloglog')]
    [string[]]$Unit = @('protocol', 'bitops', 'hyperloglog'),
    [switch]$SkipScalar,
    [switch]$SkipLzf,
    [switch]$EnableRvvCoverage,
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
        'QEMU_VLENS=128,256,512'
        'QEMU_CPU_TEMPLATE=rv64,v=true,vlen=<VLEN>,vext_spec=v1.0'
        'CONTAINER_CONFIG=docs/config/local-qemu'
        "QEMU_IMAGE=$imageName"
        "QEMU_IMAGE_ID=$imageId"
        "QEMU_IMAGE_INPUT_SHA256=$imageHash"
        "QEMU_IMAGE_ACTION=$(if ($reuseImage) { 'reuse' } else { 'rebuild' })"
        'QEMU_BUILD_CACHE=s2603-qemu-cache'
        "QEMU_BUILD_CACHE_INPUT_SHA256=$buildCacheHash"
        "QEMU_FORCE_REBUILD=$(if ($ForceRebuild) { '1' } else { '0' })"
        "QEMU_RVV_COVERAGE=$(if ($EnableRvvCoverage) { '1' } else { '0' })"
        "QEMU_TEST_UNITS=$($Unit -join ',')"
    ) | Set-Content -Encoding ascii (Join-Path $resultsDir 'metadata.env')

    $env:S2603_TEST_UNITS = $Unit -join ','
    $env:S2603_BUILD_JOBS = if ($env:S2603_BUILD_JOBS) { $env:S2603_BUILD_JOBS } else { '2' }
    $env:S2603_INCREMENTAL_BUILDS = '1'
    $env:S2603_BUILD_CACHE_TAG = $buildCacheHash
    $env:S2603_BUILD_CACHE_LEGACY_TAGS = $imageHash
    $env:S2603_RVV_COVERAGE = if ($EnableRvvCoverage) { '1' } else { '0' }
    if ($SkipScalar) { $env:S2603_SKIP_SCALAR = '1' } else { Remove-Item Env:S2603_SKIP_SCALAR -ErrorAction SilentlyContinue }
    if ($SkipLzf) { $env:S2603_SKIP_LZF = '1' } else { Remove-Item Env:S2603_SKIP_LZF -ErrorAction SilentlyContinue }
    if ($ForceRebuild) { $env:S2603_FORCE_REBUILD = '1' } else { Remove-Item Env:S2603_FORCE_REBUILD -ErrorAction SilentlyContinue }
    $suiteLog = Join-Path $resultsDir 'required-check-suite.out'
    $suiteResult = Invoke-Docker -Arguments @('compose', 'run', '--rm', '--no-deps', '-T', 'qemu-rvv', '/bin/sh', '/source/docs/config/local-qemu/scripts/run-required-check-suite.sh', '/source', "/results/$RunId") -OutputPath $suiteLog
    if ($suiteResult.ExitCode -ne 0) { throw "Failed: $suiteLog" }

    @(
        '# S2603 required checks',
        '',
        '- Treat the raw `.out` files in this directory as the authoritative record for this run.',
        '- This script reuses the dual-build tree in `s2603-qemu-cache` by default. When source changes do not affect binaries, it records `S2603_BUILD_SCOPE=none` and reruns tests only.',
        '- Incremental runs write affected binaries to `build-scope-*.out` as `S2603_BUILD_TARGETS`: server-only objects rebuild `redis-server/redis-sentinel/redis-check-rdb/redis-check-aof`, while shared-object hits additionally rebuild `redis-cli` or `redis-benchmark`.',
        '- A clean dual-variant rebuild happens only on the first run, on flags/Makefile changes, on dependency-graph invalidation, or when `-ForceRebuild` is set explicitly.',
        '- The same RVV binary is reused across VLEN 128/256/512; only the tests are rerun for each VLEN.',
        '- The container image is reused by hashing the actual image build inputs (`Dockerfile`, `qemu-rvv.sh`, `redis-smoke.sh`); compose/runtime-script changes reuse the image and only affect the run phase.',
        '- Runs narrowed with `-SkipScalar`, `-SkipLzf`, or `-Unit` do not count as the full required matrix.',
        '- Raw outputs and environment metadata stay in this directory; this run contains correctness checks only.'
    ) | Set-Content -Encoding utf8 (Join-Path $resultsDir 'summary.md')
}
finally {
    Remove-Item Env:S2603_TEST_UNITS -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_BUILD_JOBS -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_INCREMENTAL_BUILDS -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_BUILD_CACHE_TAG -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_BUILD_CACHE_LEGACY_TAGS -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_RVV_COVERAGE -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_SKIP_SCALAR -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_SKIP_LZF -ErrorAction SilentlyContinue
    Remove-Item Env:S2603_FORCE_REBUILD -ErrorAction SilentlyContinue
    Pop-Location
}
