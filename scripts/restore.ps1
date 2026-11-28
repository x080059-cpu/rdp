# Pull C:\work back from Supabase. Runs at the start of every machine.
New-Item -ItemType Directory -Force -Path C:\work | Out-Null
try {
    Invoke-WebRequest -Uri "$env:SB_URL/storage/v1/object/handoff/profile.zip" `
        -Headers @{ Authorization = "Bearer $env:SB_KEY" } `
        -OutFile "$env:TEMP\profile.zip" -UseBasicParsing -ErrorAction Stop
    Expand-Archive -Path "$env:TEMP\profile.zip" -DestinationPath C:\work -Force
    $n = (Get-ChildItem C:\work -Recurse -File -ErrorAction SilentlyContinue).Count
    Write-Host "restored $n files from Supabase into C:\work"
} catch {
    Write-Host "no saved profile yet - starting fresh"
}
