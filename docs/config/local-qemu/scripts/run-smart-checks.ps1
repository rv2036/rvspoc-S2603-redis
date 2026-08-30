[CmdletBinding()]
param(
    [ValidateSet('Quick', 'Required', 'Full')]
    [string]$Stage = 'Quick',
    [switch]$Execute,
    [switch]$RecordCheckpoint
)

$ErrorActionPreference = 'Stop'
$configDir = Split-Path -Parent $PSScriptRoot
$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $configDir '../../..'))
$relativeRequired = '.\docs\config\local-qemu\scripts\run-required-checks.ps1'
$relativeFull = '.\docs\config\local-qemu\scripts\run-full-regressions.ps1'
$relativeTargeted = '.\docs\config\local-qemu\scripts\run-targeted-qemu-check.ps1'
$requiredScript = Join-Path $PSScriptRoot 'run-required-checks.ps1'
$fullScript = Join-Path $PSScriptRoot 'run-full-regressions.ps1'
$targetedScript = Join-Path $PSScriptRoot 'run-targeted-qemu-check.ps1'
$timestamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$qemuCacheDir = [System.IO.Path]::GetFullPath((Join-Path $configDir '../../../../../results/.qemu-cache'))
$checkpointPath = Join-Path $qemuCacheDir 'smart-checkpoint.tsv'
$checkpointMetaPath = Join-Path $qemuCacheDir 'smart-checkpoint-meta.tsv'

function Get-WorkspacePaths {
    return @(
        Invoke-GitList @('ls-files', '--cached', '--others', '--exclude-standard', '--', '.', ':(exclude)results/**', ':(exclude).qemu-cache/**', ':(exclude)deps/jemalloc/conf4424', ':(exclude)deps/jemalloc/conf4424.file', ':(exclude)deps/jemalloc/confdefs.h', ':(exclude)deps/jemalloc/conftest.out') |
        ForEach-Object { $_.Trim().Replace('\', '/') } |
        Where-Object {
            $_ -and
            $_ -notmatch '(^|/)__pycache__/' -and
            $_ -notmatch '\.pyc$' -and
            $_ -notmatch '^results/'
        } |
        Sort-Object -Unique
    )
}

function Read-CheckpointManifest {
    $manifest = @{}
    if (-not (Test-Path -LiteralPath $checkpointPath -PathType Leaf)) {
        return $manifest
    }
    foreach ($line in (Get-Content -LiteralPath $checkpointPath)) {
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }
        $parts = $line -split "`t", 2
        if ($parts.Count -ne 2 -or $parts[0] -notmatch '^[0-9A-Fa-f]{64}$' -or [string]::IsNullOrWhiteSpace($parts[1])) {
            throw "Invalid smart checkpoint entry: $line"
        }
        $manifest[$parts[1]] = $parts[0].ToLowerInvariant()
    }
    return $manifest
}

function Read-CheckpointMetadata {
    $metadata = @{}
    if (-not (Test-Path -LiteralPath $checkpointMetaPath -PathType Leaf)) {
        return $metadata
    }
    foreach ($line in (Get-Content -LiteralPath $checkpointMetaPath)) {
        $parts = $line -split "`t", 3
        if ($parts.Count -eq 3 -and $parts[1] -match '^\d+$' -and $parts[2] -match '^\d+$' -and $parts[0]) {
            $metadata[$parts[0]] = "$($parts[1])|$($parts[2])"
        }
    }
    return $metadata
}

function Get-FileFingerprint {
    param([string]$Path)

    $item = Get-Item -LiteralPath $Path -Force
    return "$($item.Length)|$($item.LastWriteTimeUtc.Ticks)"
}

function Get-CheckpointChangedPaths {
    $previous = Read-CheckpointManifest
    $previousMetadata = Read-CheckpointMetadata
    $currentPaths = @(Get-WorkspacePaths)
    $currentPathSet = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($path in $currentPaths) {
        [void]$currentPathSet.Add($path)
    }

    # Git already identifies tracked edits and untracked additions cheaply.
    # Hash only those candidates plus checkpoint paths that disappeared; do
    # not re-hash every unchanged file on every smart dry-run.
    $candidates = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($path in (Get-ChangedPaths)) {
        [void]$candidates.Add($path)
    }
    foreach ($path in $previous.Keys) {
        if (-not $currentPathSet.Contains($path)) {
            [void]$candidates.Add($path)
        }
    }
    foreach ($path in $currentPaths) {
        if (-not $previous.ContainsKey($path)) {
            [void]$candidates.Add($path)
        }
    }

    $changed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($path in $candidates) {
        $fullPath = Join-Path $repoRoot $path
        if (-not (Test-Path -LiteralPath $fullPath -PathType Leaf)) {
            [void]$changed.Add($path)
            continue
        }
        if (-not $previous.ContainsKey($path)) {
            [void]$changed.Add($path)
            continue
        }
        if ($previousMetadata.ContainsKey($path) -and
            (Get-FileFingerprint $fullPath) -eq $previousMetadata[$path]) {
            continue
        }
        $hash = (Get-FileHash -LiteralPath $fullPath -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($hash -ne $previous[$path]) {
            [void]$changed.Add($path)
        }
    }
    return @($changed | Sort-Object)
}

function Write-CheckpointManifest {
    New-Item -ItemType Directory -Force -Path $qemuCacheDir | Out-Null

    # A checkpoint is a content cursor, not a second full-tree audit. Reuse
    # hashes for paths that are unchanged since the previous checkpoint and
    # hash only Git-marked edits/new files. This keeps -RecordCheckpoint cheap
    # even when the Redis tree has thousands of files.
    $previous = Read-CheckpointManifest
    $previousMetadata = Read-CheckpointMetadata
    $currentPaths = @(Get-WorkspacePaths)
    $changedCandidates = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($path in (Get-ChangedPaths)) {
        [void]$changedCandidates.Add($path)
    }
    foreach ($path in $currentPaths) {
        if (-not $previous.ContainsKey($path)) {
            [void]$changedCandidates.Add($path)
        }
    }

    $manifest = @{}
    $metadata = @{}
    foreach ($path in $currentPaths) {
        if ($previous.ContainsKey($path)) {
            if (-not $changedCandidates.Contains($path)) {
                $manifest[$path] = $previous[$path]
                if ($previousMetadata.ContainsKey($path)) {
                    $metadata[$path] = $previousMetadata[$path]
                }
                continue
            }
            $fullPath = Join-Path $repoRoot $path
            if ($previousMetadata.ContainsKey($path) -and
                (Get-FileFingerprint $fullPath) -eq $previousMetadata[$path]) {
                $manifest[$path] = $previous[$path]
                $metadata[$path] = $previousMetadata[$path]
                continue
            }
        }
        $fullPath = Join-Path $repoRoot $path
        if (Test-Path -LiteralPath $fullPath -PathType Leaf) {
            $manifest[$path] = (Get-FileHash -LiteralPath $fullPath -Algorithm SHA256).Hash.ToLowerInvariant()
            $metadata[$path] = Get-FileFingerprint $fullPath
        }
    }

    $lines = foreach ($entry in ($manifest.GetEnumerator() | Sort-Object Key)) {
        "{0}`t{1}" -f $entry.Value, $entry.Key
    }
    @($lines) | Set-Content -LiteralPath $checkpointPath -Encoding ascii
    $metadataLines = foreach ($entry in ($metadata.GetEnumerator() | Sort-Object Key)) {
        $fingerprint = $entry.Value -split '\|', 2
        "{0}`t{1}`t{2}" -f $entry.Key, $fingerprint[0], $fingerprint[1]
    }
    @($metadataLines) | Set-Content -LiteralPath $checkpointMetaPath -Encoding ascii
}

function Get-ChangedPaths {
    $tracked = @(Invoke-GitList @('diff', '--name-only', '--relative', 'HEAD', '--', '.', ':(exclude)results/**', ':(exclude).qemu-cache/**'))
    $untracked = @(Invoke-GitList @('ls-files', '--others', '--exclude-standard', '--', '.', ':(exclude)results/**', ':(exclude).qemu-cache/**', ':(exclude)deps/jemalloc/conf4424', ':(exclude)deps/jemalloc/conf4424.file', ':(exclude)deps/jemalloc/confdefs.h', ':(exclude)deps/jemalloc/conftest.out'))

    return @(
        $tracked + $untracked |
        Where-Object { $_ } |
        ForEach-Object { $_.Trim().Replace('\', '/') } |
        Where-Object {
            $_ -notmatch '(^|/)__pycache__/' -and
            $_ -notmatch '\.pyc$' -and
            $_ -notmatch '^results/'
        } |
        Sort-Object -Unique
    )
}

function Invoke-GitList {
    param([string[]]$Arguments)

    $quotedArguments = @('-C', $repoRoot) + $Arguments | ForEach-Object {
        $text = [string]$_
        if ($text -match '[\s"]') {
            '"' + $text.Replace('"', '\"') + '"'
        }
        else {
            $text
        }
    }

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = 'git'
    $psi.WorkingDirectory = $repoRoot
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.Arguments = $quotedArguments -join ' '

    $process = [System.Diagnostics.Process]::new()
    $process.StartInfo = $psi
    $process.Start() | Out-Null
    # Drain both redirected pipes concurrently. Reading stdout to completion
    # before stderr can deadlock when Git emits enough autocrlf warnings to
    # fill the stderr pipe, which makes the incremental dry-run look hung.
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $process.WaitForExit()
    $stdoutText = $stdoutTask.GetAwaiter().GetResult()
    $stderrText = $stderrTask.GetAwaiter().GetResult()

    $stdout = @(
        ($stdoutText -split "`r?`n") |
        ForEach-Object { $_.Trim() } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )
    $stderr = @(
        ($stderrText -split "`r?`n") |
        ForEach-Object { $_.Trim() } |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
    )

    if ($process.ExitCode -ne 0) {
        $details = @($stderr + $stdout) | Where-Object { $_ } | Select-Object -Unique
        if ($details.Count -eq 0) {
            $details = @('No stderr output captured.')
        }
        throw "Git command failed: git -C $repoRoot $($Arguments -join ' ')`n$($details -join [Environment]::NewLine)"
    }

    return $stdout
}

function Get-MatchedPaths {
    param(
        [string[]]$Paths,
        [scriptblock]$Predicate
    )

    return @(
        foreach ($path in $Paths) {
            if (& $Predicate $path) {
                $path
            }
        }
    )
}

function New-CommandSpec {
    param(
        [string]$Label,
        [string]$RelativePath,
        [string]$ScriptPath,
        [hashtable]$Parameters
    )

    [pscustomobject]@{
        Label = $Label
        RelativePath = $RelativePath
        ScriptPath = $ScriptPath
        Parameters = $Parameters
    }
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

function Get-TargetedTestSpec {
    param([string]$Path)

    if ($Path -match '^tests/unit/(.+)\.tcl$') {
        $testUnit = ('unit/' + $Matches[1]).Replace('\', '/')
        return [pscustomobject]@{
            Driver = 'runtest'
            Scope = 'targeted'
            CacheProfile = 'required'
            TestUnit = $testUnit
            ExtraArgs = '--dont-clean'
            Label = $testUnit
        }
    }
    if ($Path -match '^tests/integration/(.+)\.tcl$') {
        $testName = ('integration/' + $Matches[1]).Replace('\', '/')
        return [pscustomobject]@{
            Driver = 'runtest'
            Scope = 'full'
            CacheProfile = 'full'
            ExtraArgs = "--dont-clean --single $testName"
            Label = $testName
        }
    }
    if ($Path -match '^tests/cluster/tests/([^/]+)\.tcl$') {
        $caseName = $Matches[1]
        return [pscustomobject]@{
            Driver = 'runtest-cluster'
            Scope = 'full'
            CacheProfile = 'full'
            ExtraArgs = "--dont-clean --single $caseName"
            Label = "cluster/$caseName"
        }
    }
    if ($Path -match '^tests/sentinel/tests/([^/]+)\.tcl$') {
        $caseName = $Matches[1]
        return [pscustomobject]@{
            Driver = 'runtest-sentinel'
            Scope = 'full'
            CacheProfile = 'full'
            ExtraArgs = "--dont-clean --single $caseName"
            Label = "sentinel/$caseName"
        }
    }

    return $null
}

function Get-TargetedQuickCommands {
    param(
        [string[]]$Paths,
        [string]$RelativePath,
        [string]$ScriptPath,
        [string]$RunTimestamp
    )

    $commands = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($path in ($Paths | Sort-Object -Unique)) {
        $spec = Get-TargetedTestSpec $path
        if ($null -eq $spec) {
            continue
        }

        $key = '{0}|{1}|{2}|{3}|{4}' -f $spec.Driver, $spec.Scope, $spec.CacheProfile, $spec.TestUnit, $spec.ExtraArgs
        if (-not $seen.Add($key)) {
            continue
        }

        $label = Get-SanitizedLabel $spec.Label
        foreach ($march in @('rv64gc', 'rv64gcv')) {
            $variant = if ($march -eq 'rv64gc') { 'scalar' } else { 'rvv' }
            $params = [ordered]@{
                RunId = "smart-quick-$variant-$label-$RunTimestamp"
                March = $march
                Driver = $spec.Driver
                Scope = $spec.Scope
                CacheProfile = $spec.CacheProfile
                Vlen = 128
            }
            if ($spec.PSObject.Properties.Name -contains 'TestUnit' -and -not [string]::IsNullOrWhiteSpace($spec.TestUnit)) {
                $params.TestUnit = $spec.TestUnit
            }
            if ($spec.PSObject.Properties.Name -contains 'ExtraArgs' -and -not [string]::IsNullOrWhiteSpace($spec.ExtraArgs)) {
                $params.ExtraArgs = $spec.ExtraArgs
            }
            $commands.Add((New-CommandSpec -Label 'Quick' -RelativePath $RelativePath -ScriptPath $ScriptPath -Parameters $params))
        }
    }

    return @($commands)
}

function Format-ArgumentValue {
    param([object]$Value)

    if ($null -eq $Value) {
        return '""'
    }
    $text = [string]$Value
    if ($text -match '\s') {
        return '"' + $text.Replace('"', '\"') + '"'
    }
    return $text
}

function Format-CommandSpec {
    param([pscustomobject]$Command)

    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add($Command.RelativePath)
    foreach ($entry in $Command.Parameters.GetEnumerator()) {
        if ($entry.Value -is [bool]) {
            if (-not $entry.Value) {
                continue
            }
            $parts.Add("-$($entry.Key)")
            continue
        }
        $parts.Add("-$($entry.Key)")
        if ($entry.Value -is [System.Management.Automation.SwitchParameter]) {
            continue
        }
        if ($entry.Value -is [System.Array]) {
            $joined = (($entry.Value | ForEach-Object { [string]$_ }) -join ',')
            $parts.Add((Format-ArgumentValue $joined))
            continue
        }
        $parts.Add((Format-ArgumentValue $entry.Value))
    }
    return $parts -join ' '
}

function Write-StageBlock {
    param(
        [string]$Name,
        [string]$Description,
        [pscustomobject[]]$Commands
    )

    Write-Output "[$Name] $Description"
    if ($Commands.Count -eq 0) {
        Write-Output '  No action required.'
        return
    }
    foreach ($command in $Commands) {
        Write-Output ('  ' + (Format-CommandSpec $command))
    }
}

if ($RecordCheckpoint) {
    Write-CheckpointManifest
    Write-Output "Smart checkpoint recorded: $checkpointPath"
    Write-Output 'Record it only after the selected correctness checks pass; it is a development cursor and never replaces the final clean-cache matrix.'
    return
}

$hasCheckpoint = Test-Path -LiteralPath $checkpointPath -PathType Leaf
$changedPaths = if ($hasCheckpoint) { @(Get-CheckpointChangedPaths) } else { @(Get-ChangedPaths) }
if ($changedPaths.Count -eq 0) {
    if ($hasCheckpoint) {
        Write-Output 'No changes detected since the smart checkpoint.'
    }
    else {
        Write-Output 'No worktree changes detected.'
    }
    Write-Output 'Suggestion: skip smart checks. Use -ForceRebuild manually only when you want a clean cache audit.'
    return
}

$buildInputs = Get-MatchedPaths $changedPaths {
    param($path)
    $path -match '(^|/)(Makefile|[^/]+\.mk)$' -or
    $path -match '^deps/' -or
    $path -match '^src/modules/' -or
    $path -match '^tests/modules/' -or
    $path -match '^modules/'
}
$protocolPaths = Get-MatchedPaths $changedPaths {
    param($path)
    $path -in @(
        'src/networking.c',
        'src/server.c',
        'src/server.h',
        'tests/unit/protocol.tcl'
    )
}
$bitopsPaths = Get-MatchedPaths $changedPaths {
    param($path)
    $path -in @(
        'src/bitops.c',
        'tests/unit/bitops.tcl'
    )
}
$hyperLogLogPaths = Get-MatchedPaths $changedPaths {
    param($path)
    $path -in @(
        'src/hyperloglog.c',
        'tests/unit/hyperloglog.tcl'
    )
}
$lzfPaths = Get-MatchedPaths $changedPaths {
    param($path)
    $path -in @(
        'src/lzf_c.c',
        'src/lzf_d.c'
    )
}
$sharedRuntimePaths = Get-MatchedPaths $changedPaths {
    param($path)
    $path -in @(
        'src/rvv_runtime.h',
        'src/rvv_coverage.c',
        'src/rvv_coverage.h'
    )
}
$localQemuRunnerPaths = Get-MatchedPaths $changedPaths {
    param($path)
    $path -match '^docs/config/local-qemu/'
}
$localQemuRuntimePaths = @($localQemuRunnerPaths | Where-Object {
        $_ -ne 'docs/config/local-qemu/scripts/run-smart-checks.ps1'
    })
$nativeRunnerPaths = Get-MatchedPaths $changedPaths {
    param($path)
    $path -match '^docs/config/native-rv64/'
}
$microbenchPaths = Get-MatchedPaths $changedPaths {
    param($path)
    $path -match '^docs/config/microbench/'
}
$targetedTestPaths = Get-MatchedPaths $changedPaths {
    param($path)
    if ($path -in @(
            'tests/unit/protocol.tcl',
            'tests/unit/bitops.tcl',
            'tests/unit/hyperloglog.tcl'
        )) {
        return $false
    }
    $null -ne (Get-TargetedTestSpec $path)
}
$functionCoverageFiles = @(
    'docs/config/microbench/audit-s2603-function-coverage.py',
    'docs/config/microbench/s2603-function-denominator.tsv',
    'src/networking.c', 'src/server.c', 'src/server.h', 'src/db.c',
    'src/dict.c', 'src/object.c', 'src/sds.c', 'src/resp_parser.c',
    'src/t_string.c', 'src/t_list.c', 'src/t_set.c', 'src/t_zset.c',
    'src/t_hash.c', 'src/t_stream.c', 'src/t_array.c', 'src/rdb.c',
    'src/aof.c', 'src/rio.c', 'src/replication.c', 'src/bitops.c',
    'src/sort.c', 'src/geo.c', 'src/hyperloglog.c', 'src/expire.c',
    'src/lzf_c.c', 'src/lzf_d.c', 'src/Makefile', 'src/rvv_mem.c',
    'src/rvv_mem.h', 'src/rvv_runtime.h', 'src/rvv_coverage.c',
    'src/rvv_coverage.h'
)
$needsFunctionCoverage = @($changedPaths | Where-Object { $_ -in $functionCoverageFiles }).Count -gt 0
$markdownOnly = ($changedPaths | Where-Object { $_ -notmatch '\.md$' }).Count -eq 0
$otherSourcePaths = Get-MatchedPaths $changedPaths {
    param($path)
    if ($path -notmatch '^src/') { return $false }
    if ($path -in $buildInputs) { return $false }
    if ($path -in $protocolPaths) { return $false }
    if ($path -in $bitopsPaths) { return $false }
    if ($path -in $hyperLogLogPaths) { return $false }
    if ($path -in $lzfPaths) { return $false }
    if ($path -in $sharedRuntimePaths) { return $false }
    return $true
}
$otherTestPaths = Get-MatchedPaths $changedPaths {
    param($path)
    if ($path -notmatch '^tests/') { return $false }
    if ($path -in $protocolPaths) { return $false }
    if ($path -in $bitopsPaths) { return $false }
    if ($path -in $hyperLogLogPaths) { return $false }
    if ($path -in $targetedTestPaths) { return $false }
    return $true
}

$needsDefaultRequired = $buildInputs.Count -gt 0 -or
    $lzfPaths.Count -gt 0 -or
    $sharedRuntimePaths.Count -gt 0 -or
    $otherSourcePaths.Count -gt 0 -or
    $otherTestPaths.Count -gt 0 -or
    ($localQemuRuntimePaths.Count -gt 0 -and -not $markdownOnly)

$quickUnits = [System.Collections.Generic.List[string]]::new()
if ($protocolPaths.Count -gt 0) { $quickUnits.Add('protocol') }
if ($bitopsPaths.Count -gt 0) { $quickUnits.Add('bitops') }
if ($hyperLogLogPaths.Count -gt 0) { $quickUnits.Add('hyperloglog') }

$quickSkipLzf = $quickUnits.Count -gt 0 -and -not $needsDefaultRequired
$quickCommands = [System.Collections.Generic.List[object]]::new()
$requiredCommands = [System.Collections.Generic.List[object]]::new()
$fullCommands = [System.Collections.Generic.List[object]]::new()
$targetedQuickLimit = 4
$targetedOnly = -not $markdownOnly -and
    $buildInputs.Count -eq 0 -and
    $protocolPaths.Count -eq 0 -and
    $bitopsPaths.Count -eq 0 -and
    $hyperLogLogPaths.Count -eq 0 -and
    $lzfPaths.Count -eq 0 -and
    $sharedRuntimePaths.Count -eq 0 -and
    $localQemuRunnerPaths.Count -eq 0 -and
    $nativeRunnerPaths.Count -eq 0 -and
    $otherSourcePaths.Count -eq 0 -and
    $otherTestPaths.Count -eq 0 -and
    $targetedTestPaths.Count -gt 0
$nonRuntimeOnly = ($nativeRunnerPaths.Count -gt 0 -or $microbenchPaths.Count -gt 0 -or
        $localQemuRunnerPaths.Count -gt 0 -and $localQemuRuntimePaths.Count -eq 0) -and
    (($changedPaths | Where-Object {
            $_ -notmatch '\.md$' -and
            $_ -notmatch '^docs/config/native-rv64/' -and
            $_ -notmatch '^docs/config/microbench/' -and
            $_ -ne 'docs/config/local-qemu/scripts/run-smart-checks.ps1'
        }).Count -eq 0)

if (-not $markdownOnly -and -not $nonRuntimeOnly) {
    if ($targetedOnly -and $targetedTestPaths.Count -le $targetedQuickLimit) {
        foreach ($command in (Get-TargetedQuickCommands -Paths $targetedTestPaths -RelativePath $relativeTargeted -ScriptPath $targetedScript -RunTimestamp $timestamp)) {
            $quickCommands.Add($command)
        }
    }
    elseif ($quickSkipLzf) {
        $quickParams = [ordered]@{
            RunId = "smart-quick-$timestamp"
            Unit = @($quickUnits)
            SkipLzf = $true
        }
        $quickCommands.Add((New-CommandSpec -Label 'Quick' -RelativePath $relativeRequired -ScriptPath $requiredScript -Parameters $quickParams))
    }
    else {
        $quickParams = [ordered]@{
            RunId = "smart-quick-$timestamp"
        }
        $quickCommands.Add((New-CommandSpec -Label 'Quick' -RelativePath $relativeRequired -ScriptPath $requiredScript -Parameters $quickParams))
    }

    $requiredParams = [ordered]@{
        RunId = "smart-required-$timestamp"
    }
    $requiredCommands.Add((New-CommandSpec -Label 'Required' -RelativePath $relativeRequired -ScriptPath $requiredScript -Parameters $requiredParams))

    $fullRequiredParams = [ordered]@{
        RunId = "smart-required-$timestamp"
    }
    $fullCommands.Add((New-CommandSpec -Label 'Full' -RelativePath $relativeRequired -ScriptPath $requiredScript -Parameters $fullRequiredParams))
    $fullCommands.Add((New-CommandSpec -Label 'Full' -RelativePath $relativeFull -ScriptPath $fullScript -Parameters ([ordered]@{
                RunId = "smart-full-$timestamp"
            })))
}

Write-Output 'Smart check analysis:'
Write-Output ('- Stage: ' + $Stage)
if ($hasCheckpoint) {
    Write-Output ('- Change basis: smart checkpoint ' + $checkpointPath)
}
else {
    Write-Output '- Change basis: Git diff relative to HEAD (no smart checkpoint exists yet).'
}
Write-Output ('- Changed files: ' + $changedPaths.Count)
Write-Output '- File list:'
foreach ($path in $changedPaths) {
    Write-Output ('  - ' + $path)
}

Write-Output '- Matched groups:'
if ($markdownOnly) { Write-Output '  - Markdown only: skip build and correctness checks.' }
if ($buildInputs.Count -gt 0) { Write-Output ('  - Build inputs: ' + ($buildInputs -join ', ')) }
if ($protocolPaths.Count -gt 0) { Write-Output ('  - Protocol paths: ' + ($protocolPaths -join ', ')) }
if ($bitopsPaths.Count -gt 0) { Write-Output ('  - BITOP paths: ' + ($bitopsPaths -join ', ')) }
if ($hyperLogLogPaths.Count -gt 0) { Write-Output ('  - HyperLogLog paths: ' + ($hyperLogLogPaths -join ', ')) }
if ($lzfPaths.Count -gt 0) { Write-Output ('  - LZF paths: ' + ($lzfPaths -join ', ')) }
if ($sharedRuntimePaths.Count -gt 0) { Write-Output ('  - Shared RVV runtime/coverage: ' + ($sharedRuntimePaths -join ', ')) }
if ($localQemuRunnerPaths.Count -gt 0) { Write-Output ('  - Local QEMU runner or container scripts: ' + ($localQemuRunnerPaths -join ', ')) }
if ($nativeRunnerPaths.Count -gt 0) { Write-Output ('  - Native RV64 runner scripts: ' + ($nativeRunnerPaths -join ', ')) }
if ($microbenchPaths.Count -gt 0) { Write-Output ('  - Native/microbenchmark-only inputs: ' + ($microbenchPaths -join ', ')) }
if ($targetedTestPaths.Count -gt 0) { Write-Output ('  - Targeted Tcl retest candidates: ' + ($targetedTestPaths -join ', ')) }
if ($needsFunctionCoverage) { Write-Output '  - Formal function denominator: run audit-s2603-function-coverage.py.' }
if ($otherSourcePaths.Count -gt 0) { Write-Output ('  - Other src paths: ' + ($otherSourcePaths -join ', ')) }
if ($otherTestPaths.Count -gt 0) { Write-Output ('  - Other tests paths: ' + ($otherTestPaths -join ', ')) }
if ($targetedOnly -and $targetedTestPaths.Count -gt $targetedQuickLimit) {
    Write-Output ("  - Targeted Tcl count exceeds quick limit ($targetedQuickLimit): fallback to default required matrix.")
}

Write-Output '- Build expectation:'
if ($markdownOnly) {
    Write-Output '  - No binary rebuild.'
}
elseif ($nonRuntimeOnly) {
    Write-Output '  - Native runner/microbenchmark-only inputs: no Redis rebuild and no local QEMU test. Run parser/sh -n or the native microbenchmark, then record the checkpoint.'
}
elseif ($buildInputs.Count -gt 0) {
    Write-Output '  - Git baseline contains build inputs. The content cache, not Git history, will decide whether this run needs a clean dual-variant rebuild.'
    Write-Output '  - Use -ForceRebuild only for the final clean-cache audit or after suspected cache corruption.'
}
elseif (($localQemuRunnerPaths.Count + $nativeRunnerPaths.Count + $microbenchPaths.Count) -gt 0 -and
    $protocolPaths.Count -eq 0 -and
    $bitopsPaths.Count -eq 0 -and
    $hyperLogLogPaths.Count -eq 0 -and
    $lzfPaths.Count -eq 0 -and
    $sharedRuntimePaths.Count -eq 0 -and
    $otherSourcePaths.Count -eq 0) {
    Write-Output '  - Reuse binaries; rerun scripts/tests only.'
}
elseif ($targetedOnly) {
    Write-Output '  - Reuse binaries; targeted Tcl retest should write S2603_BUILD_SCOPE=none.'
}
elseif (($protocolPaths.Count + $bitopsPaths.Count + $hyperLogLogPaths.Count + $lzfPaths.Count) -gt 0 -and
    $sharedRuntimePaths.Count -eq 0 -and
    $otherSourcePaths.Count -eq 0) {
    Write-Output '  - Likely server-only incremental rebuild, then test rerun.'
}
elseif ($otherSourcePaths.Count -gt 0 -or $sharedRuntimePaths.Count -gt 0) {
    Write-Output '  - Dependency-driven incremental rebuild; cache tree will decide the exact targets.'
}
else {
    Write-Output '  - No forced rebuild expected; reuse cache unless the suite detects a stale build graph.'
}

Write-Output '- Recommended commands:'
if ($needsFunctionCoverage) {
    $coverageOutput = Join-Path (Join-Path $configDir '../../../../../results') ('smart-function-coverage-' + $timestamp + '.tsv')
    Write-Output ('  python docs/config/microbench/audit-s2603-function-coverage.py --root . --output ' + $coverageOutput)
}
Write-StageBlock -Name 'Quick' -Description 'Fast local validation. Prefer cached single-Tcl retests when only one test changed; otherwise narrow to the required unit or fall back to the default matrix.' -Commands @($quickCommands)
Write-StageBlock -Name 'Required' -Description 'Default mandatory matrix: scalar build + target tests + VLEN 128/256/512.' -Commands @($requiredCommands)
Write-StageBlock -Name 'Full' -Description 'Default mandatory matrix plus full/cluster/sentinel regressions.' -Commands @($fullCommands)

if (-not $Execute) {
    Write-Output '- Execution: add -Execute to run the selected Stage.'
    return
}

$selectedCommands = switch ($Stage) {
    'Quick' { @($quickCommands) }
    'Required' { @($requiredCommands) }
    'Full' { @($fullCommands) }
}

if ($selectedCommands.Count -eq 0) {
    if ($needsFunctionCoverage) {
        $audit = Join-Path $configDir '../microbench/audit-s2603-function-coverage.py'
        $auditOutput = Join-Path (Join-Path $configDir '../../../../../results') ('smart-function-coverage-' + $timestamp + '.tsv')
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $auditOutput) | Out-Null
        & python $audit --root $repoRoot --output $auditOutput
        if ($LASTEXITCODE -ne 0) { throw "Formal function coverage audit failed: $auditOutput" }
        Write-Output ('Function coverage audit: ' + $auditOutput)
    }
    Write-Output 'No commands to execute for the selected Stage.'
    return
}

if ($needsFunctionCoverage) {
    $audit = Join-Path $configDir '../microbench/audit-s2603-function-coverage.py'
    $auditOutput = Join-Path (Join-Path $configDir '../../../../../results') ('smart-function-coverage-' + $timestamp + '.tsv')
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $auditOutput) | Out-Null
    & python $audit --root $repoRoot --output $auditOutput
    if ($LASTEXITCODE -ne 0) { throw "Formal function coverage audit failed: $auditOutput" }
    Write-Output ('Function coverage audit: ' + $auditOutput)
}

foreach ($command in $selectedCommands) {
    Write-Output ('Running: ' + (Format-CommandSpec $command))
    $invokeParams = $command.Parameters
    & $command.ScriptPath @invokeParams
}
