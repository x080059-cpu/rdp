# Drop a .blend into C:\work\gpu-queue and it gets rendered on the T4.
#
# Optional sidecar for settings - name it the same as the blend:
#   C:\work\gpu-queue\shot.blend
#   C:\work\gpu-queue\shot.json   {"start":1,"end":120,"samples":128,"respct":100,"engine":"CYCLES"}
#
# Results land in C:\work\renders\<job> and the source moves to gpu-queue\done.
# Runs as a scheduled task every 2 minutes (registered by workstation.ps1).
param([switch]$Once = $true)

$ErrorActionPreference = "Continue"
$root = "C:\work\gpu-queue"
$done = Join-Path $root "done"
$failed = Join-Path $root "failed"
$log = "C:\gpu-queue.log"
$bridge = "C:\work\tools\gpu.ps1"

foreach ($d in @($root, $done, $failed)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }

$blends = @(Get-ChildItem $root -Filter *.blend -File -ErrorAction SilentlyContinue)
if ($blends.Count -eq 0) { return }

foreach ($b in $blends) {
    $marker = "$($b.FullName).processing"
    if (Test-Path $marker) { continue }          # another run has it
    New-Item -ItemType File -Path $marker -Force | Out-Null

    $settings = @{ start = 1; end = 1; samples = 128; respct = 100; engine = "CYCLES" }
    $side = [IO.Path]::ChangeExtension($b.FullName, ".json")
    if (Test-Path $side) {
        try {
            $j = Get-Content $side -Raw | ConvertFrom-Json
            foreach ($k in @("start", "end", "samples", "respct", "engine")) {
                if ($null -ne $j.$k) { $settings[$k] = $j.$k }
            }
        } catch { Add-Content $log "$(Get-Date -Format o) $($b.Name): bad sidecar, using defaults" }
    }

    $obj = "gpu-in/" + $b.Name
    try {
        Add-Content $log "$(Get-Date -Format o) START $($b.Name) frames $($settings.start)-$($settings.end)"
        & powershell -NoProfile -ExecutionPolicy Bypass -File $bridge -Send $b.FullName -As $obj | Out-Null
        if ($LASTEXITCODE -ne 0) { throw "upload failed" }

        $out = & powershell -NoProfile -ExecutionPolicy Bypass -File $bridge -Render $obj `
            -Start $settings.start -End $settings.end -Samples $settings.samples `
            -ResPct $settings.respct -Engine $settings.engine 2>&1
        $out | Add-Content $log
        if ($out -match "Render failed|Exception|not recognized") { throw "render failed" }

        Move-Item $b.FullName (Join-Path $done $b.Name) -Force
        if (Test-Path $side) { Move-Item $side (Join-Path $done (Split-Path $side -Leaf)) -Force }
        Add-Content $log "$(Get-Date -Format o) DONE  $($b.Name)"
    } catch {
        Add-Content $log "$(Get-Date -Format o) FAIL  $($b.Name): $_"
        Move-Item $b.FullName (Join-Path $failed $b.Name) -Force -ErrorAction SilentlyContinue
    } finally {
        Remove-Item $marker -Force -ErrorAction SilentlyContinue
    }
}
