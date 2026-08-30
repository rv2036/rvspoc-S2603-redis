[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidatePattern('^[a-z0-9][a-z0-9-]{2,15}$')]
    [string]$RunId,

    [string]$RepositoryRoot,

    [string]$ResultsRoot = 'D:\rvspoc\S2603-Redis-RVV\results',

    [string]$TclSource = 'D:\rvspoc\S2603-Redis-RVV\toolchains\tcl-8.6.16\tcl-core8.6.16-src.tar.gz'
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($RepositoryRoot)) {
    $RepositoryRoot = Join-Path $PSScriptRoot '../../..'
}
$RepositoryRoot = (Resolve-Path -LiteralPath $RepositoryRoot).Path
$ResultsRoot = [System.IO.Path]::GetFullPath($ResultsRoot)
$TclSource = (Resolve-Path -LiteralPath $TclSource).Path
$ResultDir = Join-Path $ResultsRoot $RunId

if (Test-Path -LiteralPath $ResultDir) { throw "Result directory already exists: $ResultDir" }
& git -C $RepositoryRoot diff HEAD --check
if ($LASTEXITCODE -ne 0) { throw 'Working tree has whitespace errors.' }

New-Item -ItemType Directory -Path $ResultDir | Out-Null
$Stage = Join-Path $ResultDir 'stage'
New-Item -ItemType Directory -Path $Stage | Out-Null
$BaseTar = Join-Path $ResultDir 'base-8.8.0.tar'
$Tree = Join-Path $Stage 'rvspoc-S2603-redis'
$Patch = Join-Path $ResultDir 'working-tree.patch'
$Package = Join-Path $ResultDir 'source.tar.gz'

function Get-RelativePathUnderRoot {
    param(
        [string]$Root,
        [string]$Path
    )

    $basePath = [System.IO.Path]::GetFullPath($Root).TrimEnd('\') + '\'
    $fullPath = [System.IO.Path]::GetFullPath($Path)
    if (-not $fullPath.StartsWith($basePath, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Path is outside the frozen source tree: $fullPath"
    }
    return $fullPath.Substring($basePath.Length).Replace('\', '/')
}

function Write-Utf8NoBomLines {
    param(
        [string]$Path,
        [string[]]$Lines
    )

    [System.IO.File]::WriteAllLines($Path, [string[]]$Lines, (New-Object System.Text.UTF8Encoding($false)))
}

& git -C $RepositoryRoot archive --format=tar --prefix='rvspoc-S2603-redis/' --output=$BaseTar HEAD
if ($LASTEXITCODE -ne 0) { throw 'Baseline archive creation failed.' }
& tar -xf $BaseTar -C $Stage
if ($LASTEXITCODE -ne 0) { throw 'Baseline archive extraction failed.' }

$workingTreePatch = @(& git -C $RepositoryRoot diff HEAD --binary)
Write-Utf8NoBomLines -Path $Patch -Lines $workingTreePatch
& git -C $Tree apply --whitespace=nowarn $Patch
if ($LASTEXITCODE -ne 0) { throw 'Working-tree patch application failed.' }
# The baseline archive already contains docs/. Overlay its contents rather
# than copying the directory itself (which would create docs/docs on every
# package and make the source identity depend on packaging order).
$docsTarget = Join-Path $Tree 'docs'
Get-ChildItem -LiteralPath (Join-Path $RepositoryRoot 'docs') -Force | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination $docsTarget -Recurse -Force
}

# Python caches are local execution by-products, never frozen source input.
# Drop them after copying docs so remote active-case capacity is spent only on
# source, evidence and the case-local toolchain.
Get-ChildItem -LiteralPath $Tree -Directory -Filter '__pycache__' -Recurse | Remove-Item -Recurse -Force
Get-ChildItem -LiteralPath $Tree -File -Filter '*.pyc' -Recurse | Remove-Item -Force

# `git diff` does not contain untracked files. Copy all of them into the
# frozen source tree so a new source/header/test is never silently omitted.
# Exclude result/cache trees in the pathspec itself; filtering after `ls-files`
# still makes Git walk millions of local benchmark artifacts.
$untrackedPaths = @(& git -C $RepositoryRoot ls-files --others --exclude-standard -- . ':(exclude)results/**' ':(exclude).qemu-cache/**' ':(exclude)deps/jemalloc/conf4424' ':(exclude)deps/jemalloc/conf4424.file' ':(exclude)deps/jemalloc/confdefs.h' ':(exclude)deps/jemalloc/conftest.out')
foreach ($relativePath in $untrackedPaths) {
    if ($relativePath -eq 'results' -or $relativePath.StartsWith('results/')) { continue }
    if ([System.IO.Path]::IsPathRooted($relativePath) -or $relativePath -match '(^|[\\/])\.\.([\\/]|$)') {
        throw "Invalid untracked path: $relativePath"
    }
    $sourcePath = Join-Path $RepositoryRoot $relativePath
    $targetPath = Join-Path $Tree $relativePath
    if (Test-Path -LiteralPath $sourcePath -PathType Leaf) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $targetPath) | Out-Null
        Copy-Item -LiteralPath $sourcePath -Destination $targetPath -Force
    }
}

# Git's Windows checkout may normalize shell files to LF while the archived
# blob remains CRLF. The remote runner invokes these files with /bin/sh, where
# a CR at the end of `set -eu` is parsed as an invalid option. Normalize only
# shell scripts in the transport tree; do not touch source or binary files.
$normalizedShellFiles = @()
Get-ChildItem -LiteralPath $Tree -File -Recurse |
    Where-Object { $_.Extension -in @('.sh', '.bash') } |
    ForEach-Object {
        $path = $_.FullName
        $text = [System.IO.File]::ReadAllText($path)
        if ($text.Contains("`r`n")) {
            [System.IO.File]::WriteAllText($path, $text.Replace("`r`n", "`n"), (New-Object System.Text.UTF8Encoding($false)))
            $normalizedShellFiles += Get-RelativePathUnderRoot -Root $Tree -Path $path
        }
    }
Write-Utf8NoBomLines -Path (Join-Path $ResultDir 'normalized-shell-files.txt') -Lines $normalizedShellFiles

# This is the actual frozen-tree inventory rather than a diff against HEAD.
# It therefore also represents a tracked file deleted from the working tree.
# On a reused board cache the runner compares it with the prior inventory, so
# reverting a local edit or deleting an untracked file also refreshes the build.
$syncFiles = @(
    Get-ChildItem -LiteralPath $Tree -File -Recurse |
        ForEach-Object { Get-RelativePathUnderRoot -Root $Tree -Path $_.FullName } |
        Sort-Object -Unique
)
if ($syncFiles.Count -eq 0) { throw 'Source inventory is empty.' }
Write-Utf8NoBomLines -Path (Join-Path $Tree '.s2603-sync-files') -Lines $syncFiles

# A compressed tarball's byte hash is a transport-integrity value: archive
# metadata can differ between two packages of an unchanged tree. Hash the
# canonical `path + file-content-hash` list as the experiment identity instead.
$treeHashLines = foreach ($relativePath in $syncFiles) {
    $contentHash = ((Get-FileHash -LiteralPath (Join-Path $Tree $relativePath) -Algorithm SHA256).Hash).ToLowerInvariant()
    "$contentHash  $relativePath"
}
$treeHashFile = Join-Path $ResultDir 'source-tree-files.sha256'
Write-Utf8NoBomLines -Path $treeHashFile -Lines $treeHashLines
$treeHashText = ([string]::Join("`n", $treeHashLines) + "`n")
$treeHashBytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($treeHashText)
$treeHashBytesHash = [System.Security.Cryptography.SHA256]::Create().ComputeHash($treeHashBytes)
$TreeHash = -join ($treeHashBytesHash | ForEach-Object { $_.ToString('x2') })

& tar -czf $Package -C $Stage 'rvspoc-S2603-redis'
if ($LASTEXITCODE -ne 0) { throw 'Source package creation failed.' }

$SourceHash = ((Get-FileHash -LiteralPath $Package -Algorithm SHA256).Hash).ToLowerInvariant()
$TclHash = ((Get-FileHash -LiteralPath $TclSource -Algorithm SHA256).Hash).ToLowerInvariant()
"$SourceHash  source.tar.gz" | Set-Content -LiteralPath (Join-Path $ResultDir 'source.tar.gz.sha256') -Encoding ascii
@"
RUN_ID=$RunId
BASE_COMMIT=$(git -C $RepositoryRoot rev-parse HEAD)
REMOTE_CASE_DIR=/home/user/riscv-experiments/s2603-active
BUILD_JOBS=2
TEST_CLIENTS=1
REMOTE_BIND=127.0.0.1
REMOTE_PORTS=26303,26304
TCL_VERSION=8.6.16
TCL_SOURCE=tcl-core8.6.16-src.tar.gz
TCL_SOURCE_SHA256=$TclHash
SOURCE_SHA256=$SourceHash
SOURCE_TREE_SHA256=$TreeHash
SYNC_MANIFEST=.s2603-sync-files
"@ | Set-Content -LiteralPath (Join-Path $ResultDir 'manifest.env') -Encoding ascii

Write-Output "NATIVE_CASE_READY=$ResultDir"
