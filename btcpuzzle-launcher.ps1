[CmdletBinding(PositionalBinding = $false)]
param(
    [switch]$UpdateOnly,
    [string]$Tag = $env:BTCPUZZLE_TAG,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ClientArgs
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($PSVersionTable.PSVersion.Major -lt 6) {
    try {
        [Net.ServicePointManager]::SecurityProtocol =
            [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    } catch {
    }
}

$Repo = 'ilkerccom/btcpuzzle-v2'
$ReleaseBase = "https://github.com/$Repo/releases/download"
$LatestUrl = "https://github.com/$Repo/releases/latest"
$MinisignPubKey = 'RWQKmbP3AC+1IGbzvf+7JDKWBNpxusGpSyK6xNeGludg0C86BWlg3qQN'
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

function Fail([string]$Message, [int]$Code = 1) {
    Write-Host "ERROR: $Message" -ForegroundColor Red
    exit $Code
}

function Info([string]$Message) {
    Write-Host $Message
}

function Get-DataDir {
    if ($env:BTCPUZZLE_HOME) {
        return [IO.Path]::GetFullPath($env:BTCPUZZLE_HOME)
    }
    if ($env:LOCALAPPDATA) {
        return [IO.Path]::Combine($env:LOCALAPPDATA, 'btcpuzzle')
    }
    return [IO.Path]::Combine($HOME, '.btcpuzzle')
}

function Get-LatestTag {
    $resp = Invoke-WebRequest -Uri $LatestUrl -MaximumRedirection 10 -UseBasicParsing -TimeoutSec 30
    $base = $resp.BaseResponse
    $finalUri = $null
    if ($base.RequestMessage -and $base.RequestMessage.RequestUri) {
        $finalUri = $base.RequestMessage.RequestUri.AbsoluteUri
    } elseif ($base.ResponseUri) {
        $finalUri = $base.ResponseUri.AbsoluteUri
    }
    if (-not $finalUri) {
        throw "Could not resolve the latest release redirect."
    }
    $latestTag = $finalUri.TrimEnd('/').Split('/')[-1]
    if ($latestTag -notmatch '^v[0-9][0-9A-Za-z._-]*$') {
        throw "Unexpected latest release URL: $finalUri"
    }
    return $latestTag
}

function Get-FileWithRetry([string]$Uri, [string]$OutFile) {
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            Invoke-WebRequest -Uri $Uri -OutFile $OutFile -UseBasicParsing -TimeoutSec 600
            return
        } catch {
            if ($attempt -eq 3) {
                throw
            }
            Start-Sleep -Seconds (2 * $attempt)
        }
    }
}

function Read-CurrentTag {
    $file = Join-Path $DataDir 'current-version'
    if (Test-Path -LiteralPath $file) {
        $value = (Get-Content -LiteralPath $file -ErrorAction SilentlyContinue | Select-Object -First 1)
        if ($value) {
            $value = $value.Trim()
            if ($value -match '^v[0-9][0-9A-Za-z._-]*$') {
                return $value
            }
        }
    }
    return $null
}

function Ensure-Version([string]$ReleaseTag) {
    $version = $ReleaseTag.TrimStart('v')
    $asset = "btcpuzzle-$version-windows-x64.zip"
    $targetDir = Join-Path $VersionsDir $ReleaseTag
    $targetExe = Join-Path $targetDir 'btcpuzzle.exe'

    if (Test-Path -LiteralPath $targetExe) {
        return $targetExe
    }

    $cacheDir = Join-Path $CacheDir $ReleaseTag
    $sumsFile = Join-Path $cacheDir 'SHA256SUMS.txt'
    $sigFile = Join-Path $cacheDir 'SHA256SUMS.txt.minisig'
    $archive = Join-Path $cacheDir $asset
    New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null

    Info "Downloading btcpuzzle $ReleaseTag ($asset)..."
    try {
        Get-FileWithRetry "$ReleaseBase/$ReleaseTag/SHA256SUMS.txt" $sumsFile
        Get-FileWithRetry "$ReleaseBase/$ReleaseTag/$asset" $archive
    } catch {
        Fail "Download failed: $($_.Exception.Message)"
    }

    $line = Get-Content -LiteralPath $sumsFile |
        Where-Object { $_ -match [regex]::Escape($asset) } |
        Select-Object -First 1
    if (-not $line) {
        Fail "No checksum entry for $asset in SHA256SUMS.txt"
    }
    $expected = (($line -split '\s+')[0]).ToLowerInvariant()
    $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $archive).Hash.ToLowerInvariant()
    if ($actual -ne $expected) {
        Remove-Item -LiteralPath $archive -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $sumsFile -Force -ErrorAction SilentlyContinue
        Fail "SHA-256 mismatch for $asset (got $actual, expected $expected)"
    }
    Info "SHA-256 OK: $asset"

    $minisign = Get-Command minisign -ErrorAction SilentlyContinue
    if ($minisign) {
        try {
            Get-FileWithRetry "$ReleaseBase/$ReleaseTag/SHA256SUMS.txt.minisig" $sigFile
        } catch {
            Fail "Failed to download SHA256SUMS.txt.minisig: $($_.Exception.Message)"
        }
        & $minisign.Source -Vm $sumsFile -P $MinisignPubKey | Out-Null
        if ($LASTEXITCODE -ne 0) {
            Fail "minisign signature verification failed for $ReleaseTag"
        }
        Info "minisign signature OK"
    } else {
        Info "minisign not installed; SHA-256 verified. Install minisign for signature checking."
    }

    $tmpDir = Join-Path $VersionsDir (".tmp-$ReleaseTag-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    try {
        Expand-Archive -LiteralPath $archive -DestinationPath $tmpDir -Force
        $found = Get-ChildItem -LiteralPath $tmpDir -Recurse -File -Filter 'btcpuzzle.exe' |
            Select-Object -First 1
        if (-not $found) {
            Fail "btcpuzzle.exe not found in $asset"
        }
        $srcDir = $found.Directory.FullName
        if (Test-Path -LiteralPath $targetDir) {
            Fail "Version directory exists but is incomplete: $targetDir. Remove it and retry."
        }
        Move-Item -LiteralPath $srcDir -Destination $targetDir
    } finally {
        if (Test-Path -LiteralPath $tmpDir) {
            $resolvedTmp = (Resolve-Path -LiteralPath $tmpDir).Path
            $resolvedVersions = (Resolve-Path -LiteralPath $VersionsDir).Path.TrimEnd('\')
            if ($resolvedTmp.StartsWith($resolvedVersions + '\', [StringComparison]::OrdinalIgnoreCase)) {
                Remove-Item -LiteralPath $resolvedTmp -Recurse -Force -ErrorAction SilentlyContinue
            }
        }
    }

    if (-not (Test-Path -LiteralPath $targetExe)) {
        Fail "Installation incomplete: $targetExe"
    }
    return $targetExe
}

function Get-ConfValue([string]$Key) {
    if (-not (Test-Path -LiteralPath $ConfigPath)) {
        return ''
    }
    $line = Get-Content -LiteralPath $ConfigPath |
        Where-Object { $_ -match "^\s*$([regex]::Escape($Key))\s*=" } |
        Select-Object -Last 1
    if (-not $line) {
        return ''
    }
    return (($line -split '=', 2)[1]).Trim()
}

if ($Tag) {
    if ($Tag -notmatch '^v') {
        $Tag = "v$Tag"
    }
    if ($Tag -notmatch '^v[0-9][0-9A-Za-z._-]*$') {
        Fail "Invalid release tag: $Tag"
    }
}

$DataDir = Get-DataDir
if (-not $DataDir -or $DataDir -eq [IO.Path]::GetPathRoot($DataDir)) {
    Fail "Refusing to use an empty or root data directory."
}
$VersionsDir = Join-Path $DataDir 'versions'
$CacheDir = Join-Path $DataDir 'cache'
New-Item -ItemType Directory -Force -Path $DataDir, $VersionsDir, $CacheDir | Out-Null
$DataDir = (Resolve-Path -LiteralPath $DataDir).Path

if ($env:BTCPUZZLE_CONFIG) {
    $ConfigPath = [IO.Path]::GetFullPath($env:BTCPUZZLE_CONFIG)
} else {
    $ConfigPath = Join-Path $DataDir 'pool.conf'
}

if (-not $Tag) {
    try {
        $Tag = Get-LatestTag
    } catch {
        $current = Read-CurrentTag
        $fallbackExe = if ($current) { Join-Path (Join-Path $VersionsDir $current) 'btcpuzzle.exe' } else { $null }
        if ($current -and $fallbackExe -and (Test-Path -LiteralPath $fallbackExe)) {
            Write-Warning "Could not query GitHub for the latest release; using installed $current."
            $Tag = $current
        } else {
            Fail "Could not query GitHub for the latest release and no installed version is available."
        }
    }
}

$exe = Ensure-Version $Tag
Set-Content -LiteralPath (Join-Path $DataDir 'current-version') -Value $Tag -Encoding Ascii

if ($UpdateOnly) {
    Info "btcpuzzle $Tag ready: $exe"
    exit 0
}

if (-not (Test-Path -LiteralPath $ConfigPath)) {
    $configDir = Split-Path -Parent $ConfigPath
    if ($configDir) {
        New-Item -ItemType Directory -Force -Path $configDir | Out-Null
    }
    $example = Join-Path $ScriptDir 'pool.conf.example'
    if (Test-Path -LiteralPath $example) {
        Copy-Item -LiteralPath $example -Destination $ConfigPath
    } else {
        @'
# btcpuzzle.info client v2 configuration
user_token=YOUR_MINER_TOKEN
worker_name=rig1
target_puzzle=71
devices=all
backend=cpu
gpu_mode=separate
cpu_threads=0
public_key=
telegram_token=
telegram_chat_id=
api_share_url=
save_key=false
custom_range=none
'@ | Set-Content -LiteralPath $ConfigPath -Encoding Ascii
    }
    Info "First run: created configuration template at:"
    Info "  $ConfigPath"
    Info "Edit it, fill in user_token and any notification settings, then run this launcher again."
    exit 2
}

$tokenValue = Get-ConfValue 'user_token'
if (-not $tokenValue -or $tokenValue -match 'YOUR_MINER_TOKEN|PASTE_' -or $tokenValue.Contains('<')) {
    Fail "user_token is not set in $ConfigPath. Fill in the miner token from your btcpuzzle.info account." 2
}

$tgToken = Get-ConfValue 'telegram_token'
$tgChat = Get-ConfValue 'telegram_chat_id'
if (($tgToken -and -not $tgChat) -or (-not $tgToken -and $tgChat)) {
    Fail "Telegram notifications require both telegram_token and telegram_chat_id in $ConfigPath." 2
}

$webhook = Get-ConfValue 'api_share_url'
if ($webhook -and -not ($webhook -match '^https://' -or $webhook -match '^http://(localhost|127\.0\.0\.1)([:/]|$)')) {
    Fail "api_share_url must start with https:// (http:// is accepted only for localhost/127.0.0.1)." 2
}

Info "Starting btcpuzzle $Tag"
Set-Location -LiteralPath $DataDir
$argList = @('--config', $ConfigPath)
if ($ClientArgs) {
    $argList += $ClientArgs
}
& $exe @argList
exit $LASTEXITCODE
