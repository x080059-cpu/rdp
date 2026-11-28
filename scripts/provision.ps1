# Install the apps listed in C:\work\apps.txt on every boot.
# Windows cannot be snapshotted, so the machine re-provisions itself instead.
$manifest = "C:\work\apps.txt"
if (-not (Test-Path $manifest)) {
    @(
        "# One package per line. Installed on every boot.",
        "# winget ids: https://winget.run   e.g. Mozilla.Firefox",
        "# choco ids:  prefix with choco:   e.g. choco:googlechrome",
        "# Mozilla.Firefox",
        "# 7zip.7zip",
        "# Microsoft.VisualStudioCode",
        "# choco:notepadplusplus"
    ) | Set-Content -Path $manifest -Encoding UTF8
    Write-Host "created default apps.txt - uncomment lines to install apps"
}
$haveWinget = [bool](Get-Command winget -ErrorAction SilentlyContinue)
$haveChoco  = [bool](Get-Command choco  -ErrorAction SilentlyContinue)
Write-Host "winget=$haveWinget choco=$haveChoco"
Get-Content $manifest | ForEach-Object {
    $line = $_.Trim()
    if (-not $line -or $line.StartsWith("#")) { return }
    if ($line.StartsWith("choco:")) {
        $id = $line.Substring(6)
        if ($haveChoco) { Write-Host "choco install $id"; choco install $id -y --no-progress | Out-Null }
        else { Write-Host "skipped $id (no choco)" }
    } else {
        if ($haveWinget) {
            Write-Host "winget install $line"
            winget install --id $line --silent --accept-package-agreements --accept-source-agreements --disable-interactivity | Out-Null
        } else { Write-Host "skipped $line (no winget)" }
    }
}
Write-Host "provisioning done"
