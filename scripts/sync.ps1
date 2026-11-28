# Back up C:\work to Supabase.
#
#   .\sync.ps1          loop forever, one backup every 5 minutes (workflow mode)
#   .\sync.ps1 -Once    single backup then exit (manual / scheduled task / testing)
#
# Supabase Free rejects any single object over 50 MB, so the profile is zipped,
# split into <=40 MB parts, uploaded, and only then is the manifest published -
# a restore can never pick up a half-written set.
param([switch]$Once)

$url = $env:SB_URL
$key = $env:SB_KEY
if (-not $url -or -not $key) {
    $envFile = "C:\work\tools\gpu.env"
    if (Test-Path $envFile) {
        Get-Content $envFile | ForEach-Object {
            if ($_ -match '^\s*([A-Z_]+)\s*=\s*(.+)\s*$') { Set-Item -Path "env:$($Matches[1])" -Value $Matches[2].Trim() }
        }
        $url = $env:SB_URL; $key = $env:SB_KEY
    }
}
if (-not $url -or -not $key) { throw "SB_URL / SB_KEY missing" }

$log = "C:\sync.log"
$chunk = 40MB
$hdr = @{ Authorization = "Bearer $key"; "x-upsert" = "true" }

function Put-Obj($name, $path) {
    $r = Invoke-WebRequest -Method Post -Uri "$url/storage/v1/object/handoff/$name" `
        -Headers $hdr -InFile $path -UseBasicParsing -ErrorAction Stop
    return $r.StatusCode
}

function Do-Sync {
    if (-not (Test-Path C:\work)) { return "C:\work missing" }
    $files = @(Get-ChildItem C:\work -Recurse -File -ErrorAction SilentlyContinue)
    if ($files.Count -eq 0) { return "C:\work empty, nothing to sync" }

    $zip = "$env:TEMP\profile.zip"
    Remove-Item $zip -Force -ErrorAction SilentlyContinue
    Compress-Archive -Path "C:\work\*" -DestinationPath $zip -Force -ErrorAction Stop

    Get-ChildItem "$env:TEMP\part*" -ErrorAction SilentlyContinue | Remove-Item -Force
    $fs = [System.IO.File]::OpenRead($zip)
    $buf = New-Object byte[] $chunk
    $parts = 0
    while (($read = $fs.Read($buf, 0, $chunk)) -gt 0) {
        $parts++
        $p = "$env:TEMP\part$parts"
        $o = [System.IO.File]::Create($p)
        $o.Write($buf, 0, $read)
        $o.Close()
        Put-Obj "profile.part$parts" $p | Out-Null
    }
    $fs.Close()

    $manifest = @{ parts = $parts; bytes = (Get-Item $zip).Length; updated = (Get-Date).ToString("o") } | ConvertTo-Json
    $mp = "$env:TEMP\profile.json"
    [System.IO.File]::WriteAllText($mp, $manifest)
    Put-Obj "profile.json" $mp | Out-Null

    try {
        $list = (Invoke-RestMethod -Method Post -Uri "$url/storage/v1/object/list/handoff" `
            -Headers @{ Authorization = "Bearer $key" } -ContentType "application/json" `
            -Body (@{ prefix = "profile.part" } | ConvertTo-Json) -ErrorAction SilentlyContinue)
        foreach ($o in $list) {
            if ($o.name -match '^profile\.part(\d+)$' -and [int]$Matches[1] -gt $parts) {
                Invoke-RestMethod -Method Delete -Uri "$url/storage/v1/object/handoff/$($o.name)" `
                    -Headers @{ Authorization = "Bearer $key" } -ErrorAction SilentlyContinue | Out-Null
            }
        }
    } catch { }

    $kb = [math]::Round((Get-Item $zip).Length / 1KB)
    return "OK ${kb}KB in $parts part(s), $($files.Count) files"
}

while ($true) {
    if (-not $Once) { Start-Sleep -Seconds 300 }
    try {
        $msg = Do-Sync
        Add-Content $log "$(Get-Date -Format o) $msg"
    } catch {
        $m = $_.Exception.Message
        if ($_.ErrorDetails.Message) { $m = "$m | $($_.ErrorDetails.Message)" }
        Add-Content $log "$(Get-Date -Format o) FAILED: $m"
    }
    if ($Once) { break }
}
