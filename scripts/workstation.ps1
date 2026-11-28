# Wire this Windows box to the Kaggle GPU and put the tools where a human can find them.
# Runs at boot, right after restore + app provisioning.
$ErrorActionPreference = "Continue"

$tools = "C:\work\tools"
New-Item -ItemType Directory -Force -Path $tools | Out-Null
New-Item -ItemType Directory -Force -Path "C:\work\renders" | Out-Null

# 1. bridge script
Copy-Item "$env:GITHUB_WORKSPACE\scripts\gpu.ps1" -Destination $tools -Force

# 2. credentials for manual use inside the RDP session (the workflow's env vars
#    only exist inside the step). This box is ephemeral and wiped at 6h.
if ($env:SB_URL -and $env:SB_KEY) {
    @(
        "SB_URL=$env:SB_URL"
        "SB_KEY=$env:SB_KEY"
    ) | Set-Content -Path "$tools\gpu.env" -Encoding ASCII
    Write-Host "wrote $tools\gpu.env"
}

# 3. quick reference the user will actually see on the desktop
$ref = @"
ULTIMATE WORKSTATION
====================

This box: Windows Server, 4 vCPU / 16 GB, no GPU.
GPU:      2x Tesla T4 in the cloud, free (30 h/week), reached on demand.

CHECK THE GPU
    cd C:\work\tools
    .\gpu.ps1 -Status

RENDER ANYTHING FROM THIS PC
    1. save your scene as C:\work\scene.blend
    2. .\gpu.ps1 -Send C:\work\scene.blend -As gpu-in/scene.blend
    3. .\gpu.ps1 -Render gpu-in/scene.blend -Start 1 -End 120 -Samples 128

    frames land in C:\work\renders\<job>\

RULE OF THUMB
    model / edit on this box (it has the screens and the file manager)
    render / transcode on the T4 (it has the GPU)
    C:\work is backed up to Supabase every 5 minutes; everything else dies at 6h
"@
$ref | Set-Content -Path "C:\work\WORKSTATION.txt" -Encoding ASCII

# 4. desktop shortcut that opens a console already in the tools folder
try {
    $ws = New-Object -ComObject WScript.Shell
    $lnk = $ws.CreateShortcut("C:\Users\runneradmin\Desktop\GPU Workstation.lnk")
    $lnk.TargetPath = "powershell.exe"
    $lnk.Arguments = "-NoExit -ExecutionPolicy Bypass -Command `"Set-Location C:\work\tools; .\gpu.ps1 -Status`""
    $lnk.WorkingDirectory = $tools
    $lnk.Description = "Check the T4 pair and render"
    $lnk.Save()
    Write-Host "desktop shortcut created"
} catch {
    Write-Host "shortcut failed: $_"
}

Write-Host "workstation tools ready in $tools"
