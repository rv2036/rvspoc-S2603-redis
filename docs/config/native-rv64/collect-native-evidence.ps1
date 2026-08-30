[CmdletBinding()]
param(
    [ValidateSet('s2603-active')]
    [string]$RunId = 's2603-active',

    [Parameter(Mandatory = $true)]
    [string]$ResultDir,

    [string]$RemoteDriver = 'D:\reasch_project\migration_Emprical_Study\.codex\skills\use-native-riscv-environment\scripts\riscv-remote.ps1'
)

$ErrorActionPreference = 'Stop'
$ResultDir = [System.IO.Path]::GetFullPath($ResultDir)
$RemoteCase = '/home/user/riscv-experiments/s2603-active'
$LocalEvidence = Join-Path $ResultDir 'remote-evidence.tgz'

if (-not (Test-Path -LiteralPath $RemoteDriver -PathType Leaf)) { throw "Missing remote driver: $RemoteDriver" }
if (Test-Path -LiteralPath $LocalEvidence) { throw "Refusing existing evidence path: $LocalEvidence" }
New-Item -ItemType Directory -Force -Path $ResultDir | Out-Null

& $RemoteDriver probe
if ($LASTEXITCODE -ne 0) { throw 'Remote probe failed; retry this collector when the shared board is reachable.' }
& $RemoteDriver exec "set -eu; cd '$RemoteCase'; tar -czf evidence.tgz logs runtime manifest.env source.tar.gz tools; sha256sum evidence.tgz"
if ($LASTEXITCODE -ne 0) { throw 'Remote evidence packaging failed.' }
& $RemoteDriver download "$RemoteCase/evidence.tgz" $LocalEvidence
if ($LASTEXITCODE -ne 0) { throw 'Remote evidence download failed.' }

Write-Output "REMOTE_EVIDENCE_COLLECTED=$LocalEvidence"
