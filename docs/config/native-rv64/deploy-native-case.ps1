[CmdletBinding()]
param(
    [ValidateSet('s2603-active')]
    [string]$RunId = 's2603-active',

    [Parameter(Mandatory = $true)]
    [string]$SourcePackage,

    [Parameter(Mandatory = $true)]
    [string]$Manifest,

    [Parameter(Mandatory = $true)]
    [string]$ResultDir,

    [Parameter(Mandatory = $true)]
    [string]$TclSource,

    [ValidateSet('basic', 'full')]
    [string]$BenchmarkProfile = 'basic',

    [ValidateRange(0, 20)]
    [int]$BenchmarkRounds = 4,

    [ValidateRange(1000, 10000000)]
    [int]$BenchmarkRequests = 100000,

    [ValidateRange(1, 1000)]
    [int]$BenchmarkClients = 50,

    [ValidateRange(1, 1024)]
    [int]$BenchmarkPipeline = 16,

    [ValidateRange(1, 8)]
    [int]$BuildJobs = 2,

    [ValidatePattern('^(protocol|bitops|hyperloglog)(,(protocol|bitops|hyperloglog))*$')]
    [string]$UnitTests = 'protocol,bitops,hyperloglog',

    [ValidateRange(5, 120)]
    [int]$MemtierTestSeconds = 15,

    [string]$MemtierBinary,

    [string]$MemtierSourcePackage,

    [ValidatePattern('^(base|high|pipeline|large)(,(base|high|pipeline|large))*$')]
    [string]$MemtierScenarios = 'base,high,pipeline,large',

    [switch]$PrepareMemtierOnly,

    [switch]$SkipPersistence,

    [switch]$SkipTargetTests,

    [switch]$EnableRvvCoverage,

    [switch]$RunPersistence,

    [switch]$RunHllProfile,

    [switch]$RunPerfProfile,

    # Performance output is useful only when the shared board is genuinely
    # available. This switch checks that condition before it clears or uploads
    # anything in the one reusable active case.
    [switch]$RequireLowLoad,

    [ValidateRange(0.05, 1.00)]
    [double]$MaxLoadPerCpu = 0.50,

    [ValidateRange(5, 60)]
    [int]$PerfProfileSeconds = 15,

    [ValidateSet('scalar', 'rvv', 'both')]
    [string]$PerfProfileVariant = 'scalar',

    [ValidateSet('base', 'high', 'pipeline', 'large')]
    [string]$PerfProfileScenario = 'base',

    [ValidatePattern('^(count|merge)(,(count|merge))*$')]
    [string]$HllOperations = 'count',

    [ValidatePattern('^[0-9]+(,[0-9]+)*$')]
    [string]$HllKeyCounts = '8',

    [ValidateSet('scalar,rvv', 'rvv,scalar')]
    [string]$HllVariantOrder = 'scalar,rvv',

    [ValidatePattern('^(repeat|period|random)(,(repeat|period|random))*$')]
    [string]$PersistenceModes = 'repeat',

    [ValidateRange(1, 5)]
    [int]$PersistencePairs = 1,

    [ValidateSet('yes', 'no')]
    [string]$PersistenceChecksum = 'yes',

    [switch]$ReuseCase,

    [switch]$ReuseBuilds,

    [switch]$Resume,

    [ValidateRange(60, 7200)]
    [int]$RemoteTimeoutSeconds = 3600,

    [string]$RemoteDriver = 'D:\reasch_project\migration_Emprical_Study\.codex\skills\use-native-riscv-environment\scripts\riscv-remote.ps1'
)

$ErrorActionPreference = 'Stop'
$SourcePackage = (Resolve-Path -LiteralPath $SourcePackage).Path
$Manifest = (Resolve-Path -LiteralPath $Manifest).Path
$TclSource = (Resolve-Path -LiteralPath $TclSource).Path
$MemtierBinary = if ($MemtierBinary) { (Resolve-Path -LiteralPath $MemtierBinary).Path } else { $null }
$MemtierSourcePackage = if ($MemtierSourcePackage) { (Resolve-Path -LiteralPath $MemtierSourcePackage).Path } else { $null }
if ($MemtierBinary -and $MemtierSourcePackage) { throw 'Specify either -MemtierBinary or -MemtierSourcePackage, not both.' }
if ($BenchmarkProfile -eq 'full' -and -not $MemtierBinary -and -not $MemtierSourcePackage) { throw 'BenchmarkProfile full requires -MemtierBinary or -MemtierSourcePackage.' }
if ($PrepareMemtierOnly -and $BenchmarkProfile -ne 'full') { throw '-PrepareMemtierOnly requires -BenchmarkProfile full.' }
if ($RunPerfProfile -and $BenchmarkProfile -ne 'full') { throw '-RunPerfProfile requires -BenchmarkProfile full.' }
$ResultDir = [System.IO.Path]::GetFullPath($ResultDir)
New-Item -ItemType Directory -Force -Path $ResultDir | Out-Null

$remoteCase = '/home/user/riscv-experiments/s2603-active'
$remoteTcl = "$remoteCase/tools/tcl-core8.6.16-src.tar.gz"
$remoteMemtier = "$remoteCase/tools/memtier_benchmark"
$remoteMemtierSource = "$remoteCase/tools/memtier-riscv64-bootstrap.tar.gz"
$localEvidence = Join-Path $ResultDir 'remote-evidence.tgz'
$localProbe = Join-Path $ResultDir 'remote-probe.out'
$localLoadGate = Join-Path $ResultDir 'remote-load-gate.out'

if (Test-Path -LiteralPath $localEvidence) { throw "Refusing existing evidence path: $localEvidence" }
if (-not (Test-Path -LiteralPath $RemoteDriver -PathType Leaf)) { throw "Missing remote driver: $RemoteDriver" }

& $RemoteDriver probe *> $localProbe
if ($LASTEXITCODE -ne 0) {
    # The driver's probe uploads a tiny script to /tmp.  Shared boards may
    # have a full /tmp even when SSH and the case filesystem are healthy; use
    # the no-upload exec path so a full shared tmp does not block a run.
    $probeFallback = & $RemoteDriver exec "set -eu; echo transport=exec-fallback; id; uname -m; test -d '$remoteCase'; df -h '$remoteCase'"
    $probeFallback | Set-Content -LiteralPath $localProbe -Encoding ascii
    if ($LASTEXITCODE -ne 0) { throw "Remote probe failed; preserved: $localProbe" }
}

if ($RequireLowLoad) {
    $loadGate = @"
set -eu
case_dir='$remoteCase'
cpu=`$(getconf _NPROCESSORS_ONLN)
load=`$(awk '{print `$1}' /proc/loadavg)
marker_count=`$(find "`$case_dir" -maxdepth 3 -type f -name '.s2603-build-in-progress' -print 2>/dev/null | wc -l)
awk -v cpu="`$cpu" -v load="`$load" -v max_per_cpu='$MaxLoadPerCpu' -v marker_count="`$marker_count" 'BEGIN {
    limit = cpu * max_per_cpu
    printf "cpu_count=%s\nload1=%s\nmax_load_per_cpu=%s\nload_limit=%s\ninprogress_marker_count=%s\n", cpu, load, max_per_cpu, limit, marker_count
    if (marker_count != 0) exit 43
    if (load > limit) exit 42
}'
"@
    $loadGateOutput = & $RemoteDriver exec $loadGate
    $loadGateOutput | Set-Content -LiteralPath $localLoadGate -Encoding ascii
    if ($LASTEXITCODE -ne 0) {
        throw "Shared-board load gate rejected this performance run; preserved: $localProbe, $localLoadGate"
    }
}

if ($ReuseBuilds -and -not ($ReuseCase -or $Resume)) { throw '-ReuseBuilds requires -ReuseCase or -Resume.' }
if ($ReuseCase -and $Resume) { throw '-ReuseCase and -Resume are mutually exclusive.' }
if ($SkipTargetTests -and -not $ReuseBuilds) { throw '-SkipTargetTests requires -ReuseBuilds; the runner also requires unchanged cached binaries.' }
if ($ReuseCase) {
    $buildCleanup = if ($ReuseBuilds) { '' } else { "'$remoteCase/r-s' '$remoteCase/r-v'" }
    & $RemoteDriver exec "set -eu; test -d '$remoteCase'; rm -rf '$remoteCase/source' $buildCleanup '$remoteCase/logs' '$remoteCase/runtime' '$remoteCase/source.tar.gz' '$remoteCase/manifest.env' '$remoteCase/evidence.tgz'; umask 077; mkdir -p '$remoteCase/source' '$remoteCase/logs' '$remoteCase/runtime' '$remoteCase/tools'"
    if ($LASTEXITCODE -ne 0) { throw 'Remote reusable case cleanup failed.' }
    & $RemoteDriver upload $SourcePackage "$remoteCase/source.tar.gz"
    if ($LASTEXITCODE -ne 0) { throw 'Remote source package upload failed.' }
    & $RemoteDriver upload $Manifest "$remoteCase/manifest.env"
    if ($LASTEXITCODE -ne 0) { throw 'Remote manifest upload failed.' }
    & $RemoteDriver upload $TclSource $remoteTcl
    if ($LASTEXITCODE -ne 0) { throw 'Remote Tcl source upload failed.' }
    if ($MemtierBinary) {
        & $RemoteDriver upload $MemtierBinary $remoteMemtier
        if ($LASTEXITCODE -ne 0) { throw 'Remote memtier upload failed.' }
        & $RemoteDriver exec "chmod 700 '$remoteMemtier'"
        if ($LASTEXITCODE -ne 0) { throw 'Remote memtier mode update failed.' }
    }
    if ($MemtierSourcePackage) {
        & $RemoteDriver upload $MemtierSourcePackage $remoteMemtierSource
        if ($LASTEXITCODE -ne 0) { throw 'Remote memtier source upload failed.' }
    }
} elseif ($Resume) {
    & $RemoteDriver exec "set -eu; test -f '$remoteCase/source.tar.gz'; test -f '$remoteCase/manifest.env'; test -f '$remoteTcl'"
    if ($LASTEXITCODE -ne 0) { throw 'Remote resume case is incomplete.' }
    & $RemoteDriver upload $SourcePackage "$remoteCase/source.tar.gz"
    if ($LASTEXITCODE -ne 0) { throw 'Remote resume source upload failed.' }
    & $RemoteDriver upload $Manifest "$remoteCase/manifest.env"
    if ($LASTEXITCODE -ne 0) { throw 'Remote resume manifest upload failed.' }
} else {
    & $RemoteDriver exec "set -eu; test ! -e '$remoteCase'; umask 077; mkdir -p '$remoteCase/source' '$remoteCase/logs' '$remoteCase/runtime' '$remoteCase/tools'"
    if ($LASTEXITCODE -ne 0) { throw 'Remote case directory creation failed.' }

    & $RemoteDriver upload $SourcePackage "$remoteCase/source.tar.gz"
    if ($LASTEXITCODE -ne 0) { throw 'Remote source package upload failed.' }
    & $RemoteDriver upload $Manifest "$remoteCase/manifest.env"
    if ($LASTEXITCODE -ne 0) { throw 'Remote manifest upload failed.' }
    & $RemoteDriver upload $TclSource $remoteTcl
    if ($LASTEXITCODE -ne 0) { throw 'Remote Tcl source upload failed.' }
    if ($MemtierBinary) {
        & $RemoteDriver upload $MemtierBinary $remoteMemtier
        if ($LASTEXITCODE -ne 0) { throw 'Remote memtier upload failed.' }
        & $RemoteDriver exec "chmod 700 '$remoteMemtier'"
        if ($LASTEXITCODE -ne 0) { throw 'Remote memtier mode update failed.' }
    }
    if ($MemtierSourcePackage) {
        & $RemoteDriver upload $MemtierSourcePackage $remoteMemtierSource
        if ($LASTEXITCODE -ne 0) { throw 'Remote memtier source upload failed.' }
    }
}

$localHash = ((Get-FileHash -LiteralPath $SourcePackage -Algorithm SHA256).Hash).ToLowerInvariant()
$remoteHash = & $RemoteDriver exec "cd '$remoteCase'; sha256sum source.tar.gz | cut -d ' ' -f1"
if ($LASTEXITCODE -ne 0) { throw 'Remote source package checksum failed.' }
if (($remoteHash | Select-Object -Last 1).Trim().ToLowerInvariant() -ne $localHash) { throw 'Remote source package checksum mismatch.' }

$localTclHash = ((Get-FileHash -LiteralPath $TclSource -Algorithm SHA256).Hash).ToLowerInvariant()
$remoteTclHash = & $RemoteDriver exec "sha256sum '$remoteTcl' | cut -d ' ' -f1"
if ($LASTEXITCODE -ne 0) { throw 'Remote Tcl checksum failed.' }
if (($remoteTclHash | Select-Object -Last 1).Trim().ToLowerInvariant() -ne $localTclHash) { throw 'Remote Tcl checksum mismatch.' }

if ($MemtierBinary) {
    $localMemtierHash = ((Get-FileHash -LiteralPath $MemtierBinary -Algorithm SHA256).Hash).ToLowerInvariant()
    $remoteMemtierHash = & $RemoteDriver exec "sha256sum '$remoteMemtier' | cut -d ' ' -f1"
    if ($LASTEXITCODE -ne 0) { throw 'Remote memtier checksum failed.' }
    if (($remoteMemtierHash | Select-Object -Last 1).Trim().ToLowerInvariant() -ne $localMemtierHash) { throw 'Remote memtier checksum mismatch.' }
}
if ($MemtierSourcePackage) {
    $localMemtierSourceHash = ((Get-FileHash -LiteralPath $MemtierSourcePackage -Algorithm SHA256).Hash).ToLowerInvariant()
    $remoteMemtierSourceHash = & $RemoteDriver exec "sha256sum '$remoteMemtierSource' | cut -d ' ' -f1"
    if ($LASTEXITCODE -ne 0) { throw 'Remote memtier source checksum failed.' }
    if (($remoteMemtierSourceHash | Select-Object -Last 1).Trim().ToLowerInvariant() -ne $localMemtierSourceHash) { throw 'Remote memtier source checksum mismatch.' }
}

$runEnvironment = "S2603_BUILD_JOBS=$BuildJobs S2603_TEST_UNITS=$UnitTests S2603_BENCH_PROFILE=$BenchmarkProfile S2603_BENCH_ROUNDS=$BenchmarkRounds S2603_BENCH_REQUESTS=$BenchmarkRequests S2603_BENCH_CLIENTS=$BenchmarkClients S2603_BENCH_PIPELINE=$BenchmarkPipeline S2603_MEMTIER_TEST_SECONDS=$MemtierTestSeconds S2603_MEMTIER_SCENARIOS=$MemtierScenarios"
$runEnvironment += " S2603_RVV_COVERAGE=$(if ($EnableRvvCoverage) { '1' } else { '0' })"
if ($ReuseBuilds -or $Resume) { $runEnvironment += ' S2603_INCREMENTAL_BUILDS=1' }
if ($MemtierBinary) { $runEnvironment += " S2603_MEMTIER_BIN='$remoteMemtier'" }
if ($MemtierSourcePackage) { $runEnvironment += " S2603_MEMTIER_SOURCE='$remoteMemtierSource'" }
if ($PrepareMemtierOnly) { $runEnvironment += ' S2603_PREPARE_MEMTIER_ONLY=1' }
if ($SkipPersistence) { $runEnvironment += ' S2603_SKIP_PERSISTENCE=1' }
if ($SkipTargetTests) { $runEnvironment += ' S2603_SKIP_TARGET_TESTS=1' }
if ($RunPersistence) { $runEnvironment += ' S2603_RUN_PERSISTENCE=1' }
if ($RunHllProfile) { $runEnvironment += ' S2603_RUN_HLL_PROFILE=1' }
if ($RunHllProfile) { $runEnvironment += " S2603_HLL_OPERATIONS=$HllOperations" }
if ($RunHllProfile) { $runEnvironment += " S2603_HLL_KEY_COUNTS=$HllKeyCounts" }
if ($RunHllProfile) { $runEnvironment += " S2603_HLL_VARIANT_ORDER=$HllVariantOrder" }
if ($RunPerfProfile) { $runEnvironment += ' S2603_RUN_PERF_PROFILE=1' }
if ($RunPerfProfile) { $runEnvironment += " S2603_PERF_PROFILE_SECONDS=$PerfProfileSeconds" }
if ($RunPerfProfile) { $runEnvironment += " S2603_PERF_PROFILE_VARIANT=$PerfProfileVariant" }
if ($RunPerfProfile) { $runEnvironment += " S2603_PERF_PROFILE_SCENARIO=$PerfProfileScenario" }
if ($RunPersistence) { $runEnvironment += " S2603_PERSISTENCE_MODES=$PersistenceModes" }
if ($RunPersistence) { $runEnvironment += " S2603_PERSISTENCE_PAIRS=$PersistencePairs" }
if ($RunPersistence) { $runEnvironment += " S2603_PERSISTENCE_CHECKSUM=$PersistenceChecksum" }
& $RemoteDriver exec "set -eu; cd '$remoteCase'; tar -xzf source.tar.gz -C source; $runEnvironment timeout $RemoteTimeoutSeconds sh source/rvspoc-S2603-redis/docs/config/native-rv64/run-native-case.sh '$remoteCase'"
$runStatus = $LASTEXITCODE

& $RemoteDriver exec "set -eu; cd '$remoteCase'; tar -czf evidence.tgz logs runtime manifest.env source.tar.gz tools; sha256sum evidence.tgz"
if ($LASTEXITCODE -ne 0) { throw 'Remote evidence packaging failed.' }
& $RemoteDriver download "$remoteCase/evidence.tgz" $localEvidence
if ($LASTEXITCODE -ne 0) { throw 'Remote evidence download failed.' }

if ($runStatus -ne 0) { throw "Remote native case exited with status $runStatus; evidence: $localEvidence" }
Write-Output "REMOTE_CASE_DIR=$remoteCase"
Write-Output "REMOTE_NATIVE_CASE_PASS=$RunId"
