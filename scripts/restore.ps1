# Pull C:\work back from Supabase. Runs at the start of every machine.
# Objects are stored as profile.json (manifest) + profile.part1..N, because
# Supabase Free caps a single object at 50 MB.
New-Item -ItemType Directory -Force -Path C:\work | Out-Null
$url = $env:SB_URL
$key = $env:SB_KEY
$hdr = @{ Authorization = "Bearer $key" }

try {
    $manifest = Invoke-RestMethod -Uri "$url/storage/v1/object/handoff/profile.json" -Headers $hdr -ErrorAction Stop
    $parts = [int]$manifest.parts
    if ($parts -lt 1) { throw "manifest says 0 parts" }
    Write-Host "manifest: $parts part(s), $($manifest.bytes) bytes, saved $($manifest.updated)"

    $zip = "$env:TEMP\restore.zip"
    $o = [System.IO.File]::Create($zip)
    try {
        for ($i = 1; $i -le $parts; $i++) {
            $p = "$env:TEMP\rpart$i"
            Invoke-WebRequest -Uri "$url/storage/v1/object/handoff/profile.part$i" -Headers $hdr `
                -OutFile $p -UseBasicParsing -ErrorAction Stop
            $b = [System.IO.File]::ReadAllBytes($p)
            $o.Write($b, 0, $b.Length)
            Write-Host "  part $i/$parts  $([math]::Round($b.Length/1KB))KB"
        }
    } finally { $o.Close() }

    Expand-Archive -Path $zip -DestinationPath C:\work -Force
    $n = (Get-ChildItem C:\work -Recurse -File -ErrorAction SilentlyContinue).Count
    $got = (Get-Item $zip).Length
    if ($manifest.bytes -and $got -ne [int64]$manifest.bytes) {
        Write-Host "WARNING size mismatch: manifest $($manifest.bytes) vs downloaded $got"
    }
    Write-Host "restored $n files from Supabase into C:\work"
} catch {
    Write-Host "no saved profile yet - starting fresh ($($_.Exception.Message))"
}
