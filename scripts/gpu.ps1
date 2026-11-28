<#
.SYNOPSIS
  GPU workstation bridge. Sends work from this Windows box to the Kaggle T4 and
  brings the results back.

.DESCRIPTION
  The GPU box registers itself in Supabase (table gpu_workers) with a random
  token, so this script finds it by name - no hardcoded URL, and the tunnel URL
  can change every boot.

  Credentials come from C:\work\tools\gpu.env (written by the workflow at boot),
  falling back to environment variables.

.EXAMPLES
  .\gpu.ps1 -Status
  .\gpu.ps1 -Send C:\work\scene.blend -As gpu-in/scene.blend
  .\gpu.ps1 -Run "nvidia-smi"

  # render frames 1-120 of an uploaded scene and pull them into C:\work\renders
  .\gpu.ps1 -Send C:\work\scene.blend -As gpu-in/scene.blend
  .\gpu.ps1 -Render gpu-in/scene.blend -Start 1 -End 120 -Samples 128 -ResPct 100
#>
[CmdletBinding()]
param(
    [switch]$Status,
    [string]$Send,
    [string]$As,
    [string]$Run,
    [string]$Render,
    [int]$Start = 1,
    [int]$End = 1,
    [int]$Samples = 128,
    [int]$ResPct = 100,
    [string]$Engine = "CYCLES",
    [string]$Fetch,
    [string]$Dest = "C:\work\renders",
    [string]$WorkerId = "kaggle-t4x2"
)

$ErrorActionPreference = "Stop"

# ---------------------------------------------------------------- config
$envFile = "C:\work\tools\gpu.env"
if (Test-Path $envFile) {
    Get-Content $envFile | ForEach-Object {
        if ($_ -match '^\s*([A-Z_]+)\s*=\s*(.+)\s*$') {
            Set-Item -Path "env:$($Matches[1])" -Value $Matches[2].Trim()
        }
    }
}
if (-not $env:SB_URL -or -not $env:SB_KEY) {
    throw "No Supabase credentials. Expected $envFile (written by the workflow) or SB_URL/SB_KEY env vars."
}
$SB = $env:SB_URL.TrimEnd('/')
$BUCKET = "handoff"
$auth = @{ Authorization = "Bearer $env:SB_KEY"; apikey = $env:SB_KEY }

function Get-Worker {
    $rows = Invoke-RestMethod -Uri "$SB/rest/v1/gpu_workers?id=eq.$WorkerId&select=url,token,updated_at,gpu" -Headers $auth -Method Get
    if (-not $rows -or $rows.Count -eq 0) {
        throw "GPU '$WorkerId' is not registered. Start the Kaggle notebook (it self-registers within ~30s)."
    }
    $w = @($rows)[0]
    $age = (New-TimeSpan -Start ([datetime]$w.updated_at) -End (Get-Date).ToUniversalTime()).TotalSeconds
    if ($age -gt 300) {
        Write-Warning "worker heartbeat is $([int]$age)s old - the GPU session may have died"
    }
    return $w
}

function Invoke-Gpu($w, [string]$cmd, [int]$timeout) {
    $body = @{ cmd = $cmd; timeout = $timeout } | ConvertTo-Json
    return Invoke-RestMethod -Uri "$($w.url)/run" -Method Post -Body $body -ContentType "application/json" `
        -Headers @{ "x-token" = $w.token } -TimeoutSec ($timeout + 120)
}

function Put-Object([string]$local, [string]$obj) {
    $len = (Get-Item $local).Length
    if ($len -gt 50MB) {
        throw ("$([math]::Round($len/1MB,1)) MB is over the 50 MB Supabase Free object limit. " +
               "Pack the blend, or use -Send on a smaller scene.")
    }
    Invoke-RestMethod -Uri "$SB/storage/v1/object/$BUCKET/$obj" -Method Post -InFile $local `
        -Headers @{ Authorization = "Bearer $env:SB_KEY"; "x-upsert" = "true"; "Content-Type" = "application/octet-stream" `
                    "Content-Length" = "$len" } | Out-Null
    Write-Host "uploaded $obj ($([math]::Round($len/1KB)) KB)"
}

function Save-Object([string]$obj, [string]$local) {
    $dir = Split-Path $local -Parent
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    Invoke-WebRequest -Uri "$SB/storage/v1/object/$BUCKET/$obj" -Headers @{ Authorization = "Bearer $env:SB_KEY" } `
        -OutFile $local -UseBasicParsing | Out-Null
    return (Get-Item $local).Length
}

function Save-Result([string]$prefix) {
    # parts + manifest, so a >50 MB render survives the storage cap
    $manifest = Invoke-RestMethod -Uri "$SB/storage/v1/object/$BUCKET/$prefix.json" -Headers @{ Authorization = "Bearer $env:SB_KEY" }
    $jobName = Split-Path $prefix -Leaf
    $zip = Join-Path $env:TEMP "$jobName.zip"
    $out = [System.IO.File]::Create($zip)
    try {
        for ($i = 1; $i -le [int]$manifest.parts; $i++) {
            $p = Save-Object "$prefix.part$i" (Join-Path $env:TEMP "gpart$i")
            $b = [System.IO.File]::ReadAllBytes($p)
            $out.Write($b, 0, $b.Length)
        }
    } finally { $out.Close() }

    $target = Join-Path $Dest $jobName
    New-Item -ItemType Directory -Force -Path $target | Out-Null
    Expand-Archive -Path $zip -DestinationPath $target -Force
    $n = (Get-ChildItem $target -File).Count
    Write-Host "pulled $n file(s) into $target"
    return $target
}

# ---------------------------------------------------------------- actions
if ($Status) {
    $w = Get-Worker
    Write-Host "GPU worker : $WorkerId"
    Write-Host "endpoint   : $($w.url)"
    Write-Host "card       : $($w.gpu)"
    Write-Host "heartbeat  : $($w.updated_at)"
    $r = Invoke-Gpu $w "nvidia-smi --query-gpu=index,name,memory.used,utilization.gpu --format=csv,noheader" 60
    Write-Host "`n$($r.out)"
    return
}

if ($Send) {
    if (-not $As) { $As = "gpu-in/" + (Split-Path $Send -Leaf) }
    Put-Object $Send $As
    return
}

if ($Run) {
    $w = Get-Worker
    $r = Invoke-Gpu $w $Run 1800
    Write-Host "rc: $($r.rc)"
    Write-Host $r.out
    if ($r.err) { Write-Host "--- stderr ---"; Write-Host $r.err }
    return
}

if ($Fetch) {
    Save-Result $Fetch | Out-Null
    return
}

if ($Render) {
    $w = Get-Worker
    Write-Host "GPU       : $($w.gpu)"
    Write-Host "scene     : $Render"
    Write-Host "frames    : $Start-$End  ($Engine, $Samples spp, ${ResPct}%)"

    $cmd = @(
        'curl.exe -s -H "Authorization: Bearer $env:SB_KEY" "$env:SB_URL/storage/v1/object/handoff/tools/render.py" -o /tmp/render.py'
        "python /tmp/render.py $Render $Start $End $Samples $ResPct $Engine"
    ) -join "; "

    $t0 = Get-Date
    $r = Invoke-Gpu $w $cmd 3300
    if ($r.rc -ne 0) {
        Write-Host "render failed (rc=$($r.rc)):"
        Write-Host $r.out
        Write-Host $r.err
        return
    }

    $line = ($r.out -split "`n" | Where-Object { $_.Trim().StartsWith("{") } | Select-Object -Last 1)
    $res = $line | ConvertFrom-Json
    Write-Host ("rendered {0} frame(s) in {1}s on the GPU" -f $res.frames, $res.seconds)
    $where = Save-Result $res.out
    Write-Host ("done in {0:N0}s - open {1}" -f ((Get-Date) - $t0).TotalSeconds, $where)
    return
}

Write-Host "Nothing to do. Examples:"
Write-Host "  .\gpu.ps1 -Status"
Write-Host "  .\gpu.ps1 -Send C:\work\scene.blend -As gpu-in/scene.blend"
Write-Host "  .\gpu.ps1 -Render gpu-in/scene.blend -Start 1 -End 120 -Samples 128"
