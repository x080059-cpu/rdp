# Every 5 minutes: zip C:\work and push it to Supabase in <=40 MB parts.
# Supabase Free rejects any single object over 50 MB, so a whole-profile zip
# would silently fail once C:\work grows. Parts + a manifest fix that:
# the manifest is uploaded LAST, so restore never sees a half-written set.
$url = $env:SB_URL
$key = $env:SB_KEY
$log = "C:\sync.log"
$chunk = 40MB
$hdr = @{ Authorization = "Bearer $key"; "x-upsert" = "true" }

function Put-Obj($name, $path) {
    $r = Invoke-WebRequest -Method Post -Uri "$url/storage/v1/object/handoff/$name" `
        -Headers $hdr -InFile $path -UseBasicParsing -ErrorAction Stop
    return $r.StatusCode
}

while ($true) {
    Start-Sleep -Seconds 300
    try {
        if (-not (Test-Path C:\work)) { continue }
        $files = @(Get-ChildItem C:\work -Recurse -File -ErrorAction SilentlyContinue)
        if ($files.Count -eq 0) { Add-Content $log "$(Get-Date -Format o) C:\work empty, nothing to sync"; continue }

        $zip = "$env:TEMP\profile.zip"
        Remove-Item $zip -Force -ErrorAction SilentlyContinue
        Compress-Archive -Path "C:\work\*" -DestinationPath $zip -Force -ErrorAction Stop

        # split into <=40 MB parts using streams (no giant array slicing)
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

        # manifest last: parts, bytes, timestamp
        $manifest = @{ parts = $parts; bytes = (Get-Item $zip).Length; updated = (Get-Date -Format o) } | ConvertTo-Json
        $mp = "$env:TEMP\profile.json"
        [System.IO.File]::WriteAllText($mp, $manifest)
        Put-Obj "profile.json" $mp | Out-Null

        # remove parts left over from a previous, larger sync
        $list = (Invoke-RestMethod -Method Post -Uri "$url/storage/v1/object/list/handoff" `
            -Headers @{ Authorization = "Bearer $key" } -ContentType "application/json" `
            -Body (@{ prefix = "profile.part" } | ConvertTo-Json) -ErrorAction SilentlyContinue)
        foreach ($o in $list) {
            if ($o.name -match '^profile\.part(\d+)$' -and [int]$Matches[1] -gt $parts) {
                Invoke-RestMethod -Method Delete -Uri "$url/storage/v1/object/handoff/$($o.name)" `
                    -Headers @{ Authorization = "Bearer $key" } -ErrorAction SilentlyContinue | Out-Null
            }
        }

        $kb = [math]::Round((Get-Item $zip).Length / 1KB)
        Add-Content $log "$(Get-Date -Format o) OK ${kb}KB in $parts part(s), $($files.Count) files"
    } catch {
        $msg = $_.Exception.Message
        if ($_.ErrorDetails.Message) { $msg = "$msg | $($_.ErrorDetails.Message)" }
        Add-Content $log "$(Get-Date -Format o) FAILED: $msg"
    }
}
