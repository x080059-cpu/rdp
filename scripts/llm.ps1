# Serve a local PrismML Ternary Bonsai model from this Windows box, reachable
# over the tailnet so a phone's OpenCode can use it.
#
#   .\llm.ps1 -Size 4b      ~1.1 GB, stock llama.cpp, ~10 tok/s on 4 vCPU (CPU only)
#   .\llm.ps1 -Size 1.7b    ~490 MB, fastest
#   .\llm.ps1 -Size 27b     ~5.9 GB, needs the PrismML fork (not bundled here)
#
# Runs on CPU: this box has no GPU. Expect slow but usable for small models.
param(
    [ValidateSet("1.7b", "4b")][string]$Size = "4b",
    [int]$Port = 8080,
    [int]$Ctx = 8192,
    [int]$Threads = 4
)
$ErrorActionPreference = "Stop"

$root = "C:\work\llm"
New-Item -ItemType Directory -Force -Path $root | Out-Null

# 1. llama.cpp prebuilt Windows binaries
$llama = Join-Path $root "llama.cpp"
if (-not (Test-Path "$llama\llama-server.exe")) {
    Write-Host "fetching llama.cpp release..."
    $rel = Invoke-RestMethod "https://api.github.com/repos/ggml-org/llama.cpp/releases/latest"
    $asset = $rel.assets | Where-Object { $_.name -match "win.*x64" -and $_.name -match "\.zip$" } | Select-Object -First 1
    if (-not $asset) { throw "no Windows x64 zip in the latest release - check manually" }
    $zip = Join-Path $env:TEMP $asset.name
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $zip -UseBasicParsing
    Expand-Archive -Path $zip -DestinationPath $root -Force
    $found = Get-ChildItem $root -Recurse -Filter llama-server.exe | Select-Object -First 1
    if (-not $found) { throw "llama-server.exe not found after extract" }
    $llama = $found.DirectoryName
    Write-Host "llama.cpp -> $llama"
}

# 2. the model (g64 packs are the ones stock llama.cpp can read)
$models = @{
    "1.7b" = @{ repo = "prism-ml/Ternary-Bonsai-1.7B-gguf"; file = "Ternary-Bonsai-1.7B-Q2_0_g64.gguf"; alias = "bonsai-1.7b" }
    "4b"   = @{ repo = "prism-ml/Ternary-Bonsai-4B-gguf";   file = "Ternary-Bonsai-4B-Q2_0_g64.gguf";   alias = "bonsai-4b" }
}
$m = $models[$Size]
$gguf = Join-Path $root $m.file
if (-not (Test-Path $gguf)) {
    Write-Host "downloading $($m.file) ..."
    $url = "https://huggingface.co/$($m.repo)/resolve/main/$($m.file)"
    curl.exe -L --fail -o $gguf $url
    if ($LASTEXITCODE -ne 0) { throw "model download failed" }
}
Write-Host ("model: {0}  ({1:N0} MB)" -f $m.file, ((Get-Item $gguf).Length / 1MB))

# 3. serve on all interfaces so the phone can reach it over the tailnet
$ip = (& "C:\Program Files\Tailscale\tailscale.exe" ip -4 2>$null | Select-Object -First 1)
if (-not $ip) { $ip = "127.0.0.1" }
Write-Host ""
Write-Host "starting llama-server on 0.0.0.0:$Port"
Write-Host "  phone baseURL : http://github-rdp.tail774466.ts.net:$Port/v1"
Write-Host "  local baseURL : http://127.0.0.1:$Port/v1"
Write-Host "  model id      : $($m.alias)"
Write-Host ""

& "$llama\llama-server.exe" -m $gguf --host 0.0.0.0 --port $Port -c $Ctx -t $Threads --alias $m.alias
