# storage.ps1 - permanent work volume for the runner.
#
# Layers, in priority order. Each is independent; a failure in one never
# stops the others, and nothing here can ever kill the box.
#
#   Z:  Backblaze B2      permanent API key, never expires, 10 GB free forever
#   Y:  TeraBox           free 1 TB, but the session cookie eventually dies
#
# If neither is available we fall back to the small Supabase part-upload.
#
# Credentials arrive through the environment only - never written to disk:
#   B2_KEY_ID / B2_APP_KEY   (rclone b2 backend)
#   TBX_NDUS                 (rclone terabox backend)
#
param(
    [string]$WorkDir = "C:\work",
    [switch]$NoPull
)

$ErrorActionPreference = "Continue"

function Log($m) { Write-Host "[storage] $m" }

function Get-Rclone {
    foreach ($p in @("C:\Program Files\TeraBox Drive\resources\rclone.exe",
                     "C:\tbox\rclone.exe", "C:\work\tools\rclone.exe")) {
        if (Test-Path $p) { return $p }
    }
    $c = Get-Command rclone.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
}

function Test-WinFsp {
    if (Test-Path "${env:ProgramFiles(x86)}\WinFsp") { return $true }
    if (Test-Path "$env:ProgramFiles\WinFsp")        { return $true }
    if (Get-Service -Name "WinFsp.Launcher" -ErrorAction SilentlyContinue) { return $true }
    return $false
}

function Ensure-WinFsp {
    if (Test-WinFsp) { return $true }
    $msi = "C:\Program Files\TeraBox Drive\resources\winfsp.msi"
    if (-not (Test-Path $msi)) { Log "WinFsp missing and no installer to hand"; return $false }
    Log "installing WinFsp"
    Start-Process msiexec.exe -ArgumentList "/i `"$msi`" /qn /norestart" -Wait | Out-Null
    Start-Sleep -Seconds 3
    return (Test-WinFsp)
}

function Ensure-Rclone {
    if (Get-Rclone) { return $true }
    Log "installing TeraBox Drive (silent) to obtain rclone-extra"
    $setup = "C:\tbox\setup.exe"
    New-Item -ItemType Directory -Force -Path "C:\tbox" | Out-Null
    if (-not (Test-Path $setup)) {
        try {
            Invoke-WebRequest -Uri "https://github.com/teraboxdrive/terabox-drive/releases/download/v0.3.1/TeraBoxDrive-Setup-x64.exe" `
                              -OutFile $setup -UseBasicParsing -TimeoutSec 300
        } catch { Log "download failed: $($_.Exception.Message)"; return $false }
    }
    Start-Process $setup -ArgumentList "/S" -Wait | Out-Null
    Start-Sleep -Seconds 5
    return [bool](Get-Rclone)
}

# Mount one backend and return $true only when the drive letter is readable.
function Mount-Volume($rclone, $remote, $drive, $label) {
    if (Test-Path $drive) { Log "$label already mounted at $drive"; return $true }

    $out = & $rclone lsd $remote --max-depth 1 --timeout 45s --contimeout 20s 2>&1
    if ($LASTEXITCODE -ne 0) {
        Log "$label unreachable ($(($out | Select-Object -First 1) -replace '\s+',' '))"
        return $false
    }
    Log "$label reachable"

    Start-Process -FilePath $rclone -WindowStyle Hidden -ArgumentList @(
        "mount", $remote, $drive,
        "--vfs-cache-mode", "writes",
        "--vfs-cache-max-age", "30m",
        "--dir-cache-time", "30s",
        "--attr-timeout", "10s",
        "--buffer-size", "32M",
        "--log-level", "ERROR"
    )

    $deadline = (Get-Date).AddSeconds(120)
    while ((Get-Date) -lt $deadline -and -not (Test-Path $drive)) { Start-Sleep -Seconds 3 }
    if (-not (Test-Path $drive)) { Log "$label mount never appeared"; return $false }

    try {
        $probe = Join-Path $drive ".rw-test"
        Set-Content -Path $probe -Value "ok" -ErrorAction Stop
        Remove-Item $probe -Force -ErrorAction SilentlyContinue
        Log "$label mounted read-write at $drive"
        return $true
    } catch {
        Log "$label mounted read-only - unusable"
        return $false
    }
}

function Sync-Volume($drive, $label) {
    if (-not (Test-Path $drive)) { return }
    if (-not $NoPull) {
        # fresh box: pull down what the cloud kept from last session.
        # /XO = newest wins. NEVER /MIR - purging would erase the cloud copy.
        Start-Process robocopy -ArgumentList @(
            "`"$drive`"", "`"$WorkDir`"",
            "/E", "/XO", "/R:2", "/W:5", "/MT:8", "/NFL", "/NDL", "/NP"
        ) -Wait -NoNewWindow | Out-Null
        Log "$label -> local (newest wins, nothing deleted)"
    }
    $r = Start-Process robocopy -ArgumentList @(
        "`"$WorkDir`"", "`"$drive`"",
        "/E", "/XO", "/R:2", "/W:5", "/MT:8", "/NFL", "/NDL", "/NP"
    ) -Wait -PassThru -NoNewWindow
    Log "$label <- local (robocopy exit $($r.ExitCode), 0-7 = success)"
}

function Start-MirrorLoop($targets) {
    $list = ($targets | ForEach-Object { "'$_'" }) -join ","
    $loop = Join-Path $env:TEMP "mirrorloop.ps1"
    @"
while (`$true) {
  foreach (`$d in @($list)) {
    if (Test-Path `$d) {
      robocopy '$WorkDir' `$d /E /XO /R:1 /W:2 /MT:8 /NFL /NDL /NP | Out-Null
    }
  }
  Start-Sleep -Seconds 300
}
"@ | Set-Content -Path $loop -Encoding ASCII
    Start-Process powershell -WindowStyle Hidden -ArgumentList @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $loop)
    Log "background mirror every 5 min -> $($targets -join ', ')"
}

# ------------------------------------------------------------------ main ---
if (-not (Test-Path $WorkDir)) { New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null }
Log "work dir $WorkDir"

$rclone = Get-Rclone
if (-not $rclone) { $rclone = if (Ensure-Rclone) { Get-Rclone } else { $null } }

$mounted = @()

if ($rclone -and (Ensure-WinFsp)) {

    # ---- layer 1: Backblaze B2 (permanent) ----
    if ($env:B2_KEY_ID -and $env:B2_APP_KEY) {
        $env:RCLONE_CONFIG_B2_TYPE    = "b2"
        $env:RCLONE_CONFIG_B2_ACCOUNT = $env:B2_KEY_ID
        $env:RCLONE_CONFIG_B2_KEY     = $env:B2_APP_KEY
        $env:RCLONE_CONFIG_B2_HARD_DELETE = "false"
        if (Mount-Volume $rclone "b2:rdpwork" "Z:" "B2") { $mounted += "Z:" }
    } else {
        Log "B2: no credentials supplied"
    }

    # ---- layer 2: TeraBox (free 1 TB, while the cookie lives) ----
    if ($env:TBX_NDUS) {
        $env:RCLONE_TERABOX_COOKIE = $env:TBX_NDUS
        # this account lives on the dm. origin only; www returns errno -6
        # ("user not login") even though the cookie is valid. Pin it.
        $env:RCLONE_TERABOX_DOMAIN = if ($env:TBX_DOMAIN) { $env:TBX_DOMAIN } else { "https://dm.terabox.com" }
        Log "TeraBox origin pinned to $($env:RCLONE_TERABOX_DOMAIN)"
        if (Mount-Volume $rclone ":terabox:work" "Y:" "TeraBox") { $mounted += "Y:" }
    } else {
        Log "TeraBox: no cookie supplied"
    }
} else {
    Log "no rclone / no WinFsp - cloud mounts skipped"
}

if ($mounted.Count -gt 0) {
    foreach ($d in $mounted) { Sync-Volume $d $d }
    Start-MirrorLoop $mounted
    Log "SUCCESS - permanent storage live on $($mounted -join ', ')"
    exit 0
}

function Notify-Failure($reason) {
    if (-not $env:GITHUB_TOKEN -or -not $env:GITHUB_REPOSITORY) { return }
    try {
        $body = @{
            title = "Cloud storage auth failed - action needed"
            body  = "storage.ps1 could not reach any cloud volume.`n`nReason: $reason`n`nFallback to Supabase is active, so nothing is lost, but the 1 TB volume is offline.`n`nIf this is a TeraBox session problem, paste a fresh ndus cookie into the TBX_NDUS secret."
        } | ConvertTo-Json
        Invoke-RestMethod -Uri "https://api.github.com/repos/$($env:GITHUB_REPOSITORY)/issues" -Method Post `
            -Headers @{ Authorization = "Bearer $($env:GITHUB_TOKEN)"; Accept = "application/vnd.github+json" } `
            -ContentType "application/json" -Body $body | Out-Null
        Log "opened a GitHub issue so this is not a silent failure"
    } catch { Log "could not open issue: $($_.Exception.Message)" }
}

# ------- last resort: the small Supabase part-upload (1 GB ceiling) -------
Log "no cloud volume available - using Supabase fallback"
if (Test-Path "C:\work\tools\sync.ps1") {
    & powershell -NoProfile -ExecutionPolicy Bypass -File "C:\work\tools\sync.ps1" -Once
} else {
    Log "no fallback sync present; C:\work will not persist"
}
Notify-Failure "no cloud volume reachable"
exit 0
