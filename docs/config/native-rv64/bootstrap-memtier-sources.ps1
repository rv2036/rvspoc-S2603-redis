[CmdletBinding()]
param(
    [string]$RepositoryRoot = (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))),

    [string]$MemtierSource,

    [string]$LibeventSource,

    [string]$OutputDirectory
)

$ErrorActionPreference = 'Stop'
$RepositoryRoot = (Resolve-Path -LiteralPath $RepositoryRoot).Path
$ProjectRoot = Split-Path -Parent (Split-Path -Parent $RepositoryRoot)
if (-not $MemtierSource) { $MemtierSource = Join-Path $ProjectRoot 'toolchains\memtier_benchmark-2.5.1' }
if (-not $LibeventSource) { $LibeventSource = Join-Path $ProjectRoot 'toolchains\libevent-2.1.12' }
if (-not $OutputDirectory) { $OutputDirectory = Join-Path $ProjectRoot 'toolchains\generated' }
$MemtierSource = (Resolve-Path -LiteralPath $MemtierSource).Path
$LibeventSource = (Resolve-Path -LiteralPath $LibeventSource).Path
$OutputDirectory = [System.IO.Path]::GetFullPath($OutputDirectory)

$configDir = Join-Path $RepositoryRoot 'docs\config\local-qemu'
$workDirectory = Join-Path $OutputDirectory 'memtier-bootstrap-work'
$autotoolsDirectory = Join-Path $OutputDirectory 'autotools-debs'
$libeventRelease = Join-Path $autotoolsDirectory 'libevent-2.1.12-stable.tar.gz'
$archive = Join-Path $OutputDirectory 'memtier-riscv64-bootstrap-2.5.1.tar.gz'
$partialArchive = "$archive.partial"
$metadata = Join-Path $OutputDirectory 'memtier-riscv64-bootstrap-2.5.1.env'
if (Test-Path -LiteralPath $archive) { throw "Refusing to overwrite bootstrap archive: $archive" }
if ((Split-Path -Parent $workDirectory) -ne $OutputDirectory) { throw 'Bootstrap work path escaped the output directory.' }
if ((Split-Path -Parent $partialArchive) -ne $OutputDirectory) { throw 'Bootstrap partial path escaped the output directory.' }
if (Test-Path -LiteralPath $workDirectory) { Remove-Item -LiteralPath $workDirectory -Recurse -Force }
if (Test-Path -LiteralPath $partialArchive) { Remove-Item -LiteralPath $partialArchive -Force }
New-Item -ItemType Directory -Force -Path $OutputDirectory, $workDirectory, $autotoolsDirectory | Out-Null

$autotoolsPackages = @(
    @{ Name = 'm4_1.4.19-4build1_amd64.deb'; Url = 'http://mirrors.tuna.tsinghua.edu.cn/ubuntu/pool/main/m/m4/m4_1.4.19-4build1_amd64.deb' },
    @{ Name = 'autoconf_2.71-3_all.deb'; Url = 'http://mirrors.tuna.tsinghua.edu.cn/ubuntu/pool/main/a/autoconf/autoconf_2.71-3_all.deb' },
    @{ Name = 'automake_1.16.5-1.3ubuntu1_all.deb'; Url = 'http://mirrors.tuna.tsinghua.edu.cn/ubuntu/pool/main/a/automake-1.16/automake_1.16.5-1.3ubuntu1_all.deb' },
    @{ Name = 'libtool_2.4.7-7build1_all.deb'; Url = 'http://mirrors.tuna.tsinghua.edu.cn/ubuntu/pool/main/libt/libtool/libtool_2.4.7-7build1_all.deb' },
    @{ Name = 'autotools-dev_20220109.1_all.deb'; Url = 'http://mirrors.tuna.tsinghua.edu.cn/ubuntu/pool/main/a/autotools-dev/autotools-dev_20220109.1_all.deb' },
    @{ Name = 'perl-modules-5.38_5.38.2-3.2ubuntu0.3_all.deb'; Url = 'http://mirrors.tuna.tsinghua.edu.cn/ubuntu/pool/main/p/perl/perl-modules-5.38_5.38.2-3.2ubuntu0.3_all.deb' }
)
foreach ($package in $autotoolsPackages) {
    $destination = Join-Path $autotoolsDirectory $package.Name
    if (-not (Test-Path -LiteralPath $destination)) {
        & curl.exe --fail --location --connect-timeout 15 --max-time 120 --output $destination $package.Url
        if ($LASTEXITCODE -ne 0) { throw "Autotools package download failed: $($package.Name)" }
    }
}
if (-not (Test-Path -LiteralPath $libeventRelease)) {
    & curl.exe --fail --location --connect-timeout 15 --max-time 120 --output $libeventRelease 'https://github.com/libevent/libevent/releases/download/release-2.1.12-stable/libevent-2.1.12-stable.tar.gz'
    if ($LASTEXITCODE -ne 0) { throw 'Libevent release download failed.' }
}

$memtierCommit = (& git -C $MemtierSource rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0) { throw 'Cannot read memtier source commit.' }
$libeventCommit = (& git -C $LibeventSource rev-parse HEAD).Trim()
if ($LASTEXITCODE -ne 0) { throw 'Cannot read libevent source commit.' }

Push-Location $configDir
try {
    $containerScript = @'
set -eu
mkdir -p /bootstrap/autotools /bootstrap/memtier_benchmark
for package in /input/autotools/*.deb; do dpkg-deb -x "$package" /bootstrap/autotools; done
ln -sf aclocal-1.16 /bootstrap/autotools/usr/bin/aclocal
ln -sf automake-1.16 /bootstrap/autotools/usr/bin/automake
export PATH=/bootstrap/autotools/usr/bin:$PATH
export PERL5LIB=/bootstrap/autotools/usr/share/perl/5.38:/bootstrap/autotools/usr/share/autoconf:/bootstrap/autotools/usr/share/automake-1.16${PERL5LIB:+:$PERL5LIB}
export ACLOCAL_PATH=/bootstrap/autotools/usr/share/aclocal:/bootstrap/autotools/usr/share/aclocal-1.16
(cd /input/memtier && tar --exclude=.git -cf - .) | tar -C /bootstrap/memtier_benchmark -xf -
tar -xzf /input/autotools/libevent-2.1.12-stable.tar.gz -C /bootstrap
mv /bootstrap/libevent-2.1.12-stable /bootstrap/libevent
cd /bootstrap/memtier_benchmark
autoreconf -ivf
tar -C /bootstrap -czf /output/memtier-riscv64-bootstrap-2.5.1.tar.gz.partial memtier_benchmark libevent
'@
    $containerScript | docker compose run --rm --no-deps -i `
        -v "${MemtierSource}:/input/memtier:ro" `
        -v "${autotoolsDirectory}:/input/autotools:ro" `
        -v "${OutputDirectory}:/output" `
        qemu-rvv sh -c "tr -d '\r' | sh"
    if ($LASTEXITCODE -ne 0) { throw 'Autotools bootstrap failed.' }
}
finally {
    Pop-Location
}

if (-not (Test-Path -LiteralPath $partialArchive)) { throw 'Autotools bootstrap did not produce an archive.' }
Move-Item -LiteralPath $partialArchive -Destination $archive
$archiveHash = ((Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash).ToLowerInvariant()
@"
MEMTIER_VERSION=2.5.1
MEMTIER_COMMIT=$memtierCommit
LIBEVENT_COMMIT=$libeventCommit
ARCHIVE_SHA256=$archiveHash
AUTOTOOLS_DEBS_SHA256=$((Get-ChildItem -LiteralPath $autotoolsDirectory -Filter '*.deb' | Sort-Object Name | Get-FileHash -Algorithm SHA256 | ForEach-Object Hash) -join ',')
"@ | Set-Content -LiteralPath $metadata -Encoding ascii
if ((Split-Path -Parent $workDirectory) -ne $OutputDirectory) { throw 'Bootstrap cleanup path escaped the output directory.' }
Remove-Item -LiteralPath $workDirectory -Recurse -Force
Write-Output "MEMTIER_BOOTSTRAP_READY=$archive"
