[CmdletBinding(PositionalBinding = $false)]
param(
    [switch]$Reconfigure,
    [switch]$NonInteractive,
    [switch]$NoStart,
    [switch]$InstallScheduledTask
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$RepoDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$DataDir = Join-Path $env:LOCALAPPDATA 'btcpuzzle'
$ConfPath = Join-Path $DataDir 'pool.conf'
$LauncherPs1 = Join-Path $DataDir 'btcpuzzle-launcher.ps1'
$LauncherCmd = Join-Path $DataDir 'btcpuzzle.cmd'
$PublicKeyFile = Join-Path $RepoDir 'keys\user-public.pem'

function Fail([string]$Message, [int]$Code = 1) {
    Write-Host "ERROR: $Message" -ForegroundColor Red
    exit $Code
}

function Get-ConfValue([string]$Key) {
    if (-not (Test-Path -LiteralPath $ConfPath)) {
        return ''
    }
    $line = Get-Content -LiteralPath $ConfPath |
        Where-Object { $_ -match "^\s*$([regex]::Escape($Key))\s*=" } |
        Select-Object -Last 1
    if (-not $line) {
        return ''
    }
    return (($line -split '=', 2)[1]).Trim()
}

function Read-SecretText([string]$Prompt, [bool]$AllowKeep) {
    $promptText = if ($AllowKeep) { "$Prompt (empty = keep existing)" } else { $Prompt }
    $sec = Read-Host -Prompt $promptText -AsSecureString
    if ($null -eq $sec) {
        return ''
    }
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    }
}

function Get-RealGpuInfo {
    $names = @()
    try {
        $names = Get-CimInstance Win32_VideoController -ErrorAction Stop |
            Where-Object {
                $_.Name -and (
                    $_.PNPDeviceID -match 'VEN_(10DE|1002|8086)' -or
                    $_.Name -match 'NVIDIA|AMD|Radeon|Intel.*Graphics'
                ) -and $_.Name -notmatch 'Microsoft Basic|Hyper-V|VMware|VirtualBox|Parsec|Remote Display'
            } |
            ForEach-Object { $_.Name }
    } catch {
        $names = @()
    }
    $nvidiaSmi = Get-Command nvidia-smi.exe -ErrorAction SilentlyContinue
    if (-not $nvidiaSmi) {
        $nvidiaSmi = Get-Command nvidia-smi -ErrorAction SilentlyContinue
    }
    $nvidiaOk = $false
    $nvidiaNames = @()
    if ($nvidiaSmi) {
        try {
            $out = & $nvidiaSmi.Source --query-gpu=name --format=csv,noheader 2>$null
            if ($LASTEXITCODE -eq 0 -and $out) {
                $nvidiaOk = $true
                $nvidiaNames = @($out | ForEach-Object { $_.Trim() } | Where-Object { $_ })
            }
        } catch {
        }
    }
    $all = @()
    foreach ($n in @($names) + @($nvidiaNames)) {
        if ($n -and ($all -notcontains $n)) {
            $all += $n
        }
    }
    $backend = ''
    if ($nvidiaOk) {
        $backend = 'cuda'
    } elseif ($all.Count -gt 0) {
        $backend = 'opencl'
    }
    return [pscustomobject]@{
        Names = $all
        SuggestedBackend = $backend
        NvidiaReady = $nvidiaOk
    }
}

$gpu = Get-RealGpuInfo

$existingToken = ''
$existingWorker = ''
$existingPuzzle = ''
$existingBackend = ''
$existingThreads = ''
$existingTgToken = ''
$existingTgChat = ''
$existingWebhook = ''
$existingPubKey = ''
if ((Test-Path -LiteralPath $ConfPath) -and (-not $Reconfigure)) {
    $existingToken = Get-ConfValue 'user_token'
    $existingWorker = Get-ConfValue 'worker_name'
    $existingPuzzle = Get-ConfValue 'target_puzzle'
    $existingBackend = Get-ConfValue 'backend'
    $existingThreads = Get-ConfValue 'cpu_threads'
    $existingTgToken = Get-ConfValue 'telegram_token'
    $existingTgChat = Get-ConfValue 'telegram_chat_id'
    $existingWebhook = Get-ConfValue 'api_share_url'
    $existingPubKey = Get-ConfValue 'public_key'
}

if ($NonInteractive -or $env:BTCPUZZLE_NONINTERACTIVE -eq '1') {
    $NonInteractive = $true
}

$token = if ($env:BTCPUZZLE_USER_TOKEN) { $env:BTCPUZZLE_USER_TOKEN } else { $existingToken }
$worker = if ($env:BTCPUZZLE_WORKER_NAME) { $env:BTCPUZZLE_WORKER_NAME } else { $existingWorker }
$puzzle = if ($env:BTCPUZZLE_PUZZLE) { $env:BTCPUZZLE_PUZZLE } else { if ($existingPuzzle) { $existingPuzzle } else { '71' } }
$backend = if ($env:BTCPUZZLE_BACKEND) { $env:BTCPUZZLE_BACKEND } else { $existingBackend }
$threads = if ($env:BTCPUZZLE_THREADS) { $env:BTCPUZZLE_THREADS } else { $existingThreads }
$tgToken = if ($env:BTCPUZZLE_TELEGRAM_TOKEN) { $env:BTCPUZZLE_TELEGRAM_TOKEN } else { $existingTgToken }
$tgChat = if ($env:BTCPUZZLE_TELEGRAM_CHAT_ID) { $env:BTCPUZZLE_TELEGRAM_CHAT_ID } else { $existingTgChat }
$webhook = if ($env:BTCPUZZLE_API_SHARE_URL) { $env:BTCPUZZLE_API_SHARE_URL } else { $existingWebhook }

if (-not $NonInteractive) {
    Write-Host ''
    if ($gpu.Names.Count -gt 0) {
        Write-Host "Detected GPU adapters: $($gpu.Names -join '; ')"
        if (-not $backend -or $Reconfigure) {
            Write-Host 'Choose mining backend:'
            Write-Host '  1) CPU'
            Write-Host "  2) GPU ($($gpu.SuggestedBackend))"
            Write-Host '  3) Auto (GPU first, CPU fallback)'
            $choice = Read-Host -Prompt 'Select 1/2/3 [1]'
            if (-not $choice) { $choice = '1' }
            switch ($choice) {
                '2' { $backend = $gpu.SuggestedBackend }
                '3' { $backend = 'auto' }
                default { $backend = 'cpu' }
            }
        }
    } else {
        Write-Host 'No discrete GPU detected; using CPU backend.'
        if (-not $backend) { $backend = 'cpu' }
    }

    if (-not $token -or $Reconfigure) {
        $token = Read-SecretText 'Miner token (hidden)' $false
    } else {
        Write-Host "Using existing user_token from $ConfPath"
    }
    if (-not $token -or $token -match 'YOUR_MINER_TOKEN') {
        Fail 'A valid miner token is required.'
    }

    if (-not $worker -or $Reconfigure) {
        $defaultWorker = ($env:COMPUTERNAME -replace '[^A-Za-z0-9]', '')
        if ($defaultWorker.Length -gt 16) { $defaultWorker = $defaultWorker.Substring(0, 16) }
        if (-not $defaultWorker) { $defaultWorker = 'winrig' }
        $w = Read-Host -Prompt "Worker name (1-16 letters/digits) [$defaultWorker]"
        $worker = if ($w) { $w } else { $defaultWorker }
    }
    $p = Read-Host -Prompt "Puzzle number [$puzzle]"
    if ($p) { $puzzle = $p }

    if (-not $tgToken -or $Reconfigure) {
        $tgToken = Read-SecretText 'Telegram bot token (hidden, empty = skip)' $false
    }
    if ($tgToken -and (-not $tgChat -or $Reconfigure)) {
        $c = Read-Host -Prompt "Telegram chat_id [$tgChat]"
        if ($c) { $tgChat = $c }
    }
    if ($Reconfigure -and -not $webhook) {
        $wh = Read-Host -Prompt 'Webhook HTTPS URL (optional, empty = skip)'
        if ($wh) { $webhook = $wh }
    }
} else {
    if (-not $backend) {
        if ($gpu.SuggestedBackend) { $backend = $gpu.SuggestedBackend } else { $backend = 'cpu' }
    }
}

if (-not $token -or $token -match 'YOUR_MINER_TOKEN') {
    Fail 'A valid miner token is required.'
}

if (-not $backend) { $backend = 'cpu' }
if ($backend -eq 'gpu') {
    if (-not $gpu.SuggestedBackend) {
        Fail 'No GPU backend detected for BTCPUZZLE_BACKEND=gpu.'
    }
    $backend = $gpu.SuggestedBackend
}
if (@('cpu', 'auto', 'cuda', 'opencl') -notcontains $backend) {
    Fail "Invalid backend: $backend (use cpu, auto, cuda or opencl)"
}

if (-not $worker) {
    $worker = ($env:COMPUTERNAME -replace '[^A-Za-z0-9]', '')
    if ($worker.Length -gt 16) { $worker = $worker.Substring(0, 16) }
    if (-not $worker) { $worker = 'winrig' }
}
$worker = ($worker -replace '[^A-Za-z0-9]', '')
if ($worker.Length -gt 16) { $worker = $worker.Substring(0, 16) }
if (-not $worker) { Fail 'Worker name is empty after removing invalid characters.' }
if ($puzzle -notmatch '^[0-9]+$') { Fail 'Puzzle number must be numeric.' }

if ($backend -in @('cpu', 'auto')) {
    if (-not $threads) {
        $half = [Math]::Max(1, [int]([Environment]::ProcessorCount / 2))
        if (-not $NonInteractive) {
            $t = Read-Host -Prompt "CPU threads (0 = all logical CPUs) [$half]"
            $threads = if ($t) { $t } else { "$half" }
        } else {
            $threads = "$half"
        }
    }
} else {
    if (-not $threads) { $threads = '0' }
}
if ($threads -notmatch '^[0-9]+$') { Fail 'CPU threads must be numeric.' }

if ($tgToken -and -not $tgChat) { Fail 'telegram_token is set but telegram_chat_id is empty.' }
if (-not $tgToken -and $tgChat) { Fail 'telegram_chat_id is set but telegram_token is empty.' }
if ($webhook -and -not ($webhook -match '^https://' -or $webhook -match '^http://(localhost|127\.0\.0\.1)([:/]|$)')) {
    Fail 'api_share_url must start with https:// (http:// only for localhost).'
}

$publicKey = $existingPubKey
$pkFile = $env:BTCPUZZLE_PUBLIC_KEY_FILE
if ($Reconfigure -and (-not $pkFile)) {
    $publicKey = ''
    if (Test-Path -LiteralPath $PublicKeyFile) { $pkFile = $PublicKeyFile }
}
if ((-not $pkFile) -and (-not $publicKey) -and (Test-Path -LiteralPath $PublicKeyFile)) {
    $pkFile = $PublicKeyFile
}
if ($pkFile) {
    if (-not (Test-Path -LiteralPath $pkFile)) {
        Fail "Public key file not found: $pkFile"
    }
    $pkText = Get-Content -LiteralPath $pkFile -Raw
    if ($pkText -match 'BEGIN PRIVATE KEY') {
        Fail 'Refusing to use a private key file as public_key.'
    }
    if ($pkText -match 'BEGIN PUBLIC KEY') {
        $publicKey = (($pkText -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join '|'
    } else {
        $publicKey = ($pkText -replace '\s+', '').Trim()
    }
}
if ($publicKey) {
    if ($publicKey -notmatch 'BEGIN PUBLIC KEY' -or $publicKey -notmatch 'END PUBLIC KEY') {
        Fail 'public_key is not a valid PEM public key.'
    }
    if ($publicKey -match 'BEGIN PRIVATE KEY') {
        Fail 'public_key must not contain a private key.'
    }
}

New-Item -ItemType Directory -Force -Path $DataDir | Out-Null

$lines = @(
    "user_token=$token",
    "worker_name=$worker",
    "target_puzzle=$puzzle",
    "devices=all",
    "backend=$backend",
    "gpu_mode=separate",
    "cpu_threads=$threads",
    "public_key=$publicKey",
    "telegram_token=$tgToken",
    "telegram_chat_id=$tgChat",
    "api_share_url=$webhook",
    "save_key=false",
    "custom_range=none"
)
$lines | Set-Content -LiteralPath $ConfPath -Encoding Ascii

Copy-Item -LiteralPath (Join-Path $RepoDir 'btcpuzzle-launcher.ps1') -Destination $LauncherPs1 -Force
Copy-Item -LiteralPath (Join-Path $RepoDir 'btcpuzzle.cmd') -Destination $LauncherCmd -Force

$env:BTCPUZZLE_HOME = $DataDir
& $LauncherPs1 -UpdateOnly
if ($LASTEXITCODE -ne 0) {
    Fail "Failed to download/verify latest btcpuzzle release (exit $LASTEXITCODE)."
}

$startupDir = [Environment]::GetFolderPath('Startup')
$shortcutPath = Join-Path $startupDir 'btcpuzzle.lnk'
$shell = New-Object -ComObject WScript.Shell
$shortcut = $shell.CreateShortcut($shortcutPath)
$shortcut.TargetPath = $LauncherCmd
$shortcut.WorkingDirectory = $DataDir
$shortcut.WindowStyle = 7
$shortcut.Description = 'btcpuzzle v2 miner'
$shortcut.Save()

if ($InstallScheduledTask) {
    try {
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoLogo -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$LauncherPs1`""
        $trigger = New-ScheduledTaskTrigger -AtLogOn
        Register-ScheduledTask -TaskName 'BTCPuzzle' -Action $action -Trigger $trigger -Description 'btcpuzzle v2 miner' -Force | Out-Null
        Write-Host 'Scheduled task BTCPuzzle created (runs at logon).'
    } catch {
        Write-Warning "Could not create scheduled task: $($_.Exception.Message). Startup shortcut is still installed."
    }
}

Write-Host ''
Write-Host 'Installation complete.'
Write-Host "Launcher: $LauncherCmd"
Write-Host "Config:   $ConfPath"
Write-Host "Startup:  $shortcutPath"
Write-Host "Backend=$backend  CPU threads=$threads  Worker=$worker  Puzzle=$puzzle"
if ($env:BTCPUZZLE_PROXY) {
    Write-Warning 'Official Windows btcpuzzle.exe does not use HTTP/SOCKS proxy settings directly. Use TUN mode or Proxifier.'
}

if (-not $NoStart) {
    Start-Process -FilePath $LauncherCmd -WorkingDirectory $DataDir
    Write-Host 'Started btcpuzzle in a new window.'
}

if (-not $NonInteractive) {
    Read-Host -Prompt 'Press Enter to close installer' | Out-Null
}
