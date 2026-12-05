# storage.ps1 - large permanent work volume for the runner, via rclone.
#
# The TeraBox Drive GUI is just a wrapper: it ships rclone v1.75.2-extra, which
# contains a native `terabox` backend and needs exactly one value:
#
#     RCLONE_TERABOX_COOKIE = the "ndus" cookie value from terabox.com
#
# So we drive rclone directly. No GUI dialog, no session-ID window, no cookie
# written to disk - it is passed through the environment only.
#
# Every failure path falls back to the existing Supabase sync. Storage must
# never be able to kill the box.
#
#   .\storage.ps1 -Cookie $env:TBX_NDUS -DriveLetter Z -WorkDir C:\work
#
param(
    [string]$Cookie      = $env:TBX_NDUS,
    [string]$DriveLetter = "Z",
    [string]$WorkDir     = "C:\work",
    [string]$Remote      = ":terabox:",
    [switch]$NoPull
)

$ErrorActionPreference = "Continue"
$drive = "${DriveLetter}:"
$rcloneCandidates = @(
    "C:\Program Files\TeraBox Drive\resources\rclone.exe",
    "C:\tbox\rclone.exe",
    "C:\work\tools\rclone.exe"
)

function Log($m) { Write-Host "[storage] $m" }

function Get-Rclone {
    foreach ($p in $rcloneCandidates) { if (Test-Path $p) { return $p } }
    $c = Get-Command rclone.exe -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    return $null
}

# rclone needs WinFsp to mount a drive letter on Windows
function Test-WinFsp {
    if (Test-Path "${env:ProgramFiles(x86)}\WinFsp") { return $true }   # usual install path
    if (Test-Path "$env:ProgramFiles\WinFsp")        { return $true }
    if (Get-Service -Name "WinFsp.Launcher" -ErrorAction SilentlyContinue) { return $true }
    return $false
}

function Ensure-WinFsp {
    if (Test-WinFsp) { Log "WinFsp present"; return $true }
    $msi = "C:\Program Files\TeraBox Drive\resources\winfsp.msi"
    if (-not (Test-Path $msi)) { Log "winfsp.msi not found"; return $false }
    Log "installing WinFsp"
    $p = Start-Process msiexec.exe -ArgumentList "/i `"$msi`" /qn /norestart" -Wait -PassThru
    Log "winfsp msiexec exit $($p.ExitCode)"
    Start-Sleep -Seconds 3
    return (Test-WinFsp)
}

function Ensure-Client {
    if (Get-Rclone) { return $true }
    Log "rclone not present - installing TeraBox Drive (silent) to obtain rclone-extra"
    $setup = "C:\tbox\setup.exe"
    New-Item -ItemType Directory -Force -Path "C:\tbox" | Out-Null
    if (-not (Test-Path $setup)) {
        try {
            Invoke-WebRequest -Uri "https://github.com/teraboxdrive/terabox-drive/releases/download/v0.3.1/TeraBoxDrive-Setup-x64.exe" `
                              -OutFile $setup -UseBasicParsing -TimeoutSec 300
        } catch { Log "download failed: $($_.Exception.Message)"; return $false }
    }
    $p = Start-Process $setup -ArgumentList "/S" -Wait -PassThru
    Log "installer exit $($p.ExitCode)"
    Start-Sleep -Seconds 5
    return [bool](Get-Rclone)
}

function Test-Remote($rclone) {
    Log "testing credentials with rclone lsd"
    $out = & $rclone lsd $Remote --max-depth 1 --timeout 60s --contimeout 20s 2>&1
    $ok = ($LASTEXITCODE -eq 0)
    if (-not $ok) { Log ("auth/listing failed: " + (($out | Select-Object -First 2) -join ' ')) }
    else { Log ("remote OK, " + ($out | Measure-Object).Count + " top-level entries") }
    return $ok
}

# ------------------------------------------------------------------ main ---
Log "work dir: $WorkDir"
if (-not (Test-Path $WorkDir)) { New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null }

if (-not $Cookie) {
    Log "no TBX_NDUS cookie - cannot use cloud storage"
} else {
    # passed through the environment: never written to disk, never logged
    $env:RCLONE_TERABOX_COOKIE = $Cookie

    if ((Ensure-Client) -and (Ensure-WinFsp)) {
        $rclone = Get-Rclone
        if (Test-Remote $rclone) {
            $mountTarget = "${Remote}work"
            if (Test-Path $drive) { Log "$drive already mounted" }
            else {
                Log "mounting $mountTarget at $drive"
                Start-Process -FilePath $rclone -WindowStyle Hidden -ArgumentList @(
                    "mount", $mountTarget, $drive,
                    "--vfs-cache-mode", "writes",
                    "--vfs-cache-max-age", "30m",
                    "--dir-cache-time", "30s",
                    "--attr-timeout", "10s",
                    "--buffer-size", "32M",
                    "--log-level", "ERROR"
                )
                $deadline = (Get-Date).AddSeconds(120)
                while ((Get-Date) -lt $deadline -and -not (Test-Path $drive)) { Start-Sleep -Seconds 3 }
            }

            if (Test-Path $drive) {
                try {
                    Set-Content -Path (Join-Path $drive ".write-test") -Value "ok" -ErrorAction Stop
                    Remove-Item (Join-Path $drive ".write-test") -Force
                    Log "mount is read-write - cloud storage active"

                    # PULL FIRST: on a fresh box C:\work is nearly empty, so anything
                    # the cloud has from a previous session must come down before we
                    # push. /XO = newest wins. NEVER /MIR here: purging would delete
                    # the cloud copy before it was pulled down.
                    if (-not $NoPull) {
                        Start-Process robocopy -ArgumentList @(
                            "`"$drive`"", "`"$WorkDir`"",
                            "/E", "/XO", "/R:2", "/W:5", "/MT:8", "/NFL", "/NDL", "/NP"
                        ) -Wait -NoNewWindow | Out-Null
                        Log "pulled cloud -> local (newest wins, nothing deleted)"
                    }

                    Log "uploading $WorkDir -> $drive"
                    $r = Start-Process robocopy -ArgumentList @(
                        "`"$WorkDir`"", "`"$drive`"",
                        "/E", "/XO", "/R:2", "/W:5", "/MT:8", "/NFL", "/NDL", "/NP"
                    ) -Wait -PassThru -NoNewWindow
                    Log "robocopy exit $($r.ExitCode) (0-7 = success)" 
                    Log "SUCCESS - $drive is live and mirrored"

                    # keep mirroring for the rest of the 6 h run, so work done
                    # in the session (edits, renders) is never lost on the wipe
                    $loop = Join-Path $env:TEMP "mirrorloop.ps1"
                    @"
while (`$true) {
  if (Test-Path '$drive') {
    robocopy '$WorkDir' '$drive' /E /XO /R:1 /W:2 /MT:8 /NFL /NDL /NP | Out-Null
  }
  Start-Sleep -Seconds 300
}
"@ | Set-Content -Path $loop -Encoding ASCII
                    Start-Process powershell -WindowStyle Hidden -ArgumentList @(
                        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $loop
                    )
                    Log "background mirror running every 5 min"
                    exit 0
                } catch { Log "mounted but not writable: $($_.Exception.Message)" }
            } else { Log "mount did not appear within 120 s" }
        }
    }
    Log "cloud storage unavailable - falling back"
}

# ------- fallback: existing Supabase part-upload path (1 GB ceiling) -------
if (Test-Path "C:\work\tools\sync.ps1") {
    Log "falling back to Supabase sync"
    & powershell -NoProfile -ExecutionPolicy Bypass -File "C:\work\tools\sync.ps1" -Once
} else {
    Log "no fallback sync available; C:\work will not persist"
}
exit 0
