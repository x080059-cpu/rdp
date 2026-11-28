# Every 5 minutes: zip C:\work and push it to Supabase.
# The job is killed at 6h with no warning, so this must run continuously.
$url = $env:SB_URL
$key = $env:SB_KEY
$log = "C:\sync.log"
while ($true) {
    Start-Sleep -Seconds 300
    try {
        if (Test-Path C:\work) {
            Compress-Archive -Path C:\work\* -DestinationPath "$env:TEMP\profile.zip" -Force -ErrorAction Stop
            Invoke-RestMethod -Method Post -Uri "$url/storage/v1/object/handoff/profile.zip" `
                -Headers @{ Authorization = "Bearer $key"; "x-upsert" = "true" } `
                -InFile "$env:TEMP\profile.zip" -ContentType "application/zip" | Out-Null
            $kb = [math]::Round((Get-Item "$env:TEMP\profile.zip").Length / 1KB)
            Add-Content $log "$(Get-Date -Format o) synced ${kb}KB"
        }
    } catch {
        Add-Content $log "$(Get-Date -Format o) FAILED: $_"
    }
}
