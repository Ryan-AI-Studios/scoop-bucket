# Native GitHub-hosted Windows consumer smoke. Installs only into a fresh runner
# temporary root. GitHub's Windows runner is administrative; this is not evidence
# of a non-administrator desktop install.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$installerCommit = 'e983215f03f87e63e341337fe106fb5fc9c35bd1'
$installerSha256 = '4d2e09ddc6deba5268dc8125f5234c16327cc3f39b104172e91fe3838ac9c639'
$scoopCommit = 'e6aa3b366bdee8ed138c1e0f7b85192ebdd35d0f' # Scoop v0.6.0
$mainCommit = 'f468a775a91da2e2e759b7889a10b9a964835cc5'
$bucketUrl = 'https://github.com/Ryan-AI-Studios/scoop-bucket'

function Invoke-GitChecked {
    param([Parameter(ValueFromRemainingArguments = $true)][string[]] $GitArgs)
    $result = @(& git @GitArgs)
    if ($LASTEXITCODE -ne 0) { throw "git failed (exit $LASTEXITCODE): $($GitArgs -join ' ')" }
    return $result
}

function Assert-Commit {
    param([string] $Path, [string] $Expected)
    if (-not (Test-Path -LiteralPath (Join-Path $Path '.git'))) {
        throw "Expected a git checkout at $Path; bootstrap zip fallback is not pinned."
    }
    $actual = (Invoke-GitChecked -C $Path rev-parse HEAD | Out-String).Trim()
    if ($actual -cne $Expected) { throw "Checkout mismatch at ${Path}: $actual" }
}

function Assert-PublicMain {
    $remote = @(Invoke-GitChecked ls-remote $bucketUrl refs/heads/main)
    if ($remote.Count -ne 1 -or $remote[0] -notmatch '^([0-9a-f]{40})\s+refs/heads/main$') {
        throw 'Could not resolve one public bucket main commit.'
    }
    return $Matches[1]
}

if ($env:RUNNER_ARCH -cne 'X64' -or -not [Environment]::Is64BitOperatingSystem) {
    throw 'This smoke requires a native x64 hosted Windows runner.'
}
if (-not $env:CI -or -not $env:RUNNER_TEMP) { throw 'This smoke requires a CI runner temp directory.' }
if (Get-Command scoop -ErrorAction SilentlyContinue) { throw 'Unexpected existing Scoop command.' }
if (Get-Command ledgerful -ErrorAction SilentlyContinue) { throw 'Unexpected existing Ledgerful command.' }
if ($env:SCOOP_GLOBAL -or $env:SCOOP_CACHE) { throw 'Unexpected global Scoop or cache override.' }
foreach ($name in @('SCOOP_GLOBAL', 'SCOOP_CACHE')) {
    if ([Environment]::GetEnvironmentVariable($name, 'Machine')) { throw "Unexpected machine $name override." }
}
$globalHelper = Join-Path ([Environment]::GetFolderPath('CommonApplicationData')) 'scoop/apps/7zip/current/7z.exe'
if (Test-Path -LiteralPath $globalHelper) { throw 'Unexpected global Scoop 7zip helper.' }

$root = Join-Path $env:RUNNER_TEMP 'ledgerful-scoop-consumer'
if (Test-Path -LiteralPath $root) { throw 'Expected a fresh Scoop smoke root.' }
New-Item -ItemType Directory -Path $root | Out-Null
$env:SCOOP = Join-Path $root 'scoop'
$env:XDG_CONFIG_HOME = Join-Path $root 'config'
New-Item -ItemType Directory -Path $env:XDG_CONFIG_HOME | Out-Null
$shimDir = Join-Path $env:SCOOP 'shims'
$mainBefore = Assert-PublicMain

$installer = Join-Path $root 'scoop-install.ps1'
$installerUrl = "https://raw.githubusercontent.com/ScoopInstaller/Install/$installerCommit/install.ps1"
Invoke-WebRequest -Uri $installerUrl -OutFile $installer
$actualHash = (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash.ToLowerInvariant()
if ($actualHash -cne $installerSha256) { throw 'Scoop installer digest mismatch.' }
& pwsh -NoProfile -NonInteractive -File $installer
if ($LASTEXITCODE -ne 0) { throw "Scoop bootstrap failed: $LASTEXITCODE" }

# The official installer fetches floating master for both repos. It creates a
# shim without running Scoop; refuse zip fallback, then pin both repos before
# executing any Scoop code. Do not turn off Scoop's package hash checks.
$core = Join-Path $env:SCOOP 'apps/scoop/current'
$main = Join-Path $env:SCOOP 'buckets/main'
foreach ($entry in @(@($core, $scoopCommit), @($main, $mainCommit))) {
    $path = $entry[0]; $commit = $entry[1]
    if (-not (Test-Path -LiteralPath (Join-Path $path '.git'))) { throw "Bootstrap did not produce a git clone: $path" }
    Invoke-GitChecked -C $path fetch --no-tags origin $commit | Out-Null
    Invoke-GitChecked -C $path checkout --detach $commit | Out-Null
    Assert-Commit $path $commit
}
$env:PATH = "$shimDir;$env:PATH"
$scoopCommand = Get-Command scoop -ErrorAction Stop
if (-not $scoopCommand.Source.StartsWith("$shimDir\", [StringComparison]::OrdinalIgnoreCase)) {
    throw "Scoop resolved outside isolated shims: $($scoopCommand.Source)"
}

# Keep the reviewed core fixed while still using the exact public install
# command: Scoop otherwise self-updates when LAST_UPDATE is missing or stale.
scoop config last_update ((Get-Date).ToString('o'))
if ($LASTEXITCODE -ne 0) { throw 'Could not configure Scoop update timestamp.' }
$config = Get-Content -LiteralPath (Join-Path $env:XDG_CONFIG_HOME 'scoop/config.json') -Raw | ConvertFrom-Json
$external7zip = $config.PSObject.Properties['use_external_7zip']
if ($external7zip -and $external7zip.Value -ne $false) { throw 'Unexpected external 7zip configuration.' }

scoop bucket add ledgerful https://github.com/Ryan-AI-Studios/scoop-bucket
if ($LASTEXITCODE -ne 0) { throw 'Public bucket add failed.' }
$bucket = Join-Path $env:SCOOP 'buckets/ledgerful'
Assert-Commit $bucket $mainBefore
$manifestPath = Join-Path $bucket 'ledgerful.json'
$manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json
$version = [string]$manifest.version
if ($version -notmatch '^\d+\.\d+\.\d+([.-][0-9A-Za-z.-]+)?$') { throw 'Invalid public manifest version.' }
if ([string]$manifest.bin -cne 'ledgerful.exe' -or [string]$manifest.architecture.'64bit'.hash -cnotmatch '^[0-9a-f]{64}$') {
    throw 'Public manifest is not the expected checksummed 64-bit portable package.'
}
if (Test-Path -LiteralPath (Join-Path $env:SCOOP 'apps/7zip')) { throw 'Unexpected Scoop 7zip helper.' }

scoop install ledgerful
if ($LASTEXITCODE -ne 0) { throw 'Public Scoop install failed.' }
Assert-Commit $core $scoopCommit
Assert-Commit $main $mainCommit
Assert-Commit $bucket $mainBefore
if ((Assert-PublicMain) -cne $mainBefore) { throw 'Public bucket main moved during smoke; retry against one revision.' }

$installed = Join-Path $env:SCOOP 'apps/ledgerful/current'
# Scoop v0.6.0 writes these names through the current junction; the legacy
# manifest.json/install.json names are read-only fallbacks for older installs.
$installedManifest = Get-Content -LiteralPath (Join-Path $installed 'scoop-manifest.json') -Raw | ConvertFrom-Json
$installInfo = Get-Content -LiteralPath (Join-Path $installed 'scoop-install.json') -Raw | ConvertFrom-Json
if ([string]$installedManifest.version -cne $version -or
    [string]$installedManifest.architecture.'64bit'.url -cne [string]$manifest.architecture.'64bit'.url -or
    [string]$installedManifest.architecture.'64bit'.hash -cne [string]$manifest.architecture.'64bit'.hash -or
    [string]$installInfo.bucket -cne 'ledgerful' -or [string]$installInfo.architecture -cne '64bit') {
    throw 'Installed version, origin, architecture or release pin differs from the public manifest.'
}
if (-not (Test-Path -LiteralPath (Join-Path $installed 'ledgerful.exe') -PathType Leaf)) { throw 'Installed executable missing.' }
$command = Get-Command ledgerful -ErrorAction Stop
if (-not $command.Source.StartsWith("$shimDir\", [StringComparison]::OrdinalIgnoreCase)) {
    throw "Ledgerful resolved outside isolated Scoop shims: $($command.Source)"
}
$versionOutput = (& ledgerful --version | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $versionOutput -cnotmatch "^ledgerful $([regex]::Escape($version))(?:\s|$)") {
    throw "Installed Ledgerful version mismatch: $versionOutput"
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
$isAdministrator = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
Write-Host "Runner architecture: $env:RUNNER_ARCH; OS image: $env:ImageOS $env:ImageVersion; administrator: $isAdministrator"
Write-Host "Scoop installer $installerCommit ($installerSha256); core $scoopCommit; Main $mainCommit"
Write-Host "Public bucket $mainBefore; installed $version; shim $($command.Source); $versionOutput"
