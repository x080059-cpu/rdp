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

# 4. sync as a scheduled task: Start-Process dies when the triggering shell
#    closes (proven with WinRM), a task survives
try {
    $a = New-ScheduledTaskAction -Execute "powershell.exe" `
        -Argument "-NoProfile -ExecutionPolicy Bypass -File C:\work\tools\sync.ps1 -Once" -WorkingDirectory $tools
    $t = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
    $st = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
    Register-ScheduledTask -TaskName "WorkstationSync" -Action $a -Trigger $t -Settings $st -Force | Out-Null
    Write-Host "scheduled task WorkstationSync registered (every 5 min)"
} catch {
    Write-Host "scheduled task failed: $_"
}

# 5. drag-and-drop GPU queue: drop a .blend in C:\work\gpu-queue, frames appear
Copy-Item "$env:GITHUB_WORKSPACE\scripts\queue.ps1" -Destination $tools -Force
New-Item -ItemType Directory -Force -Path "C:\work\gpu-queue" | Out-Null
New-Item -ItemType Directory -Force -Path "C:\work\gpu-queue\done" | Out-Null
try {
    $qa = New-ScheduledTaskAction -Execute "powershell.exe" `
        -Argument "-NoProfile -ExecutionPolicy Bypass -File C:\work\tools\queue.ps1" -WorkingDirectory $tools
    $qt = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 2)
    $qs = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew
    Register-ScheduledTask -TaskName "GPUQueue" -Action $qa -Trigger $qt -Settings $qs -Force | Out-Null
    Write-Host "scheduled task GPUQueue registered (watches C:\work\gpu-queue)"
} catch {
    Write-Host "GPUQueue task failed: $_"
}

# 6. MCP server: lets an agent on your phone drive this box (shell + files + GPU)
Copy-Item "$env:GITHUB_WORKSPACE\scripts\pc_mcp.py" -Destination $tools -Force
try {
    powershell -NoProfile -Command "python -m pip install -q 'mcp<2'" | Out-Null
    $tok = $env:SB_KEY
    if (-not $tok) { $tok = (Get-Content "$tools\gpu.env" | Where-Object { $_ -like "SB_KEY=*" }) -replace "SB_KEY=", "" }
    @(
        "@echo off"
        "set MCP_TOKEN=$tok"
        "set MCP_WORKDIR=C:\work"
        "cd /d C:\work\tools"
        "python C:\work\tools\pc_mcp.py --port 8090"
    ) | Set-Content -Path "$tools\mcp.cmd" -Encoding ASCII

    $ma = New-ScheduledTaskAction -Execute "cmd.exe" -Argument "/c C:\work\tools\mcp.cmd" -WorkingDirectory $tools
    $mt = New-ScheduledTaskTrigger -AtStartup
    $ms = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
    Register-ScheduledTask -TaskName "PCMcp" -Action $ma -Trigger $mt -Settings $ms -RunLevel Highest -Force | Out-Null
    # start it now as well, so the endpoint is live without waiting for a reboot
    Schtasks /run /tn PCMcp | Out-Null
    Write-Host "MCP server registered on port 8090"
} catch {
    Write-Host "MCP setup failed: $_"
}

# 7. desktop shortcut that opens a console already in the tools folder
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
