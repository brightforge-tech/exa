<#
Starts Kev, the local System One decision model Exa's brain uses for fast,
typed decisions (see exa_mobile/docs/ARCHITECTURE.md, "Fast decisions").

Kev serves the TypeSafe-compatible POST /v1/systemone API. It runs on the CPU
(about 0.6 s a decision for kev-0.8b; kev-4b took ~20 s on a Ryzen 5 7600)
so it never competes with the main LLM for GPU memory.

  -KevDir   where github.com/jaredpalmer/kev is cloned and `uv sync --extra serve` was run
  -Model    a Kev checkpoint on Hugging Face (kev-0.8b, or kev-4b for more accuracy at more latency)
  -Port     the port the phone connects to (Settings > Proactive Exa > Fast decisions)
  -BindHost the address to listen on. Default: this PC's address on the network
            with the default gateway (the one the phone reaches), never every
            interface. Pass the Tailscale address once the phone is on Tailscale:
            requests carry task titles and business records over plain HTTP,
            which Tailscale encrypts and a local network does not.

The bearer key is created once in $KevDir\.exa-api-key and never committed.
Enter the same key in the app.
#>
param(
    [string]$KevDir = 'C:\kev',
    [string]$Model = 'jaredpalmer/kev-0.8b',
    [int]$Port = 8008,
    [string]$Device = 'cpu',
    [string]$BindHost = ''
)

$ErrorActionPreference = 'Stop'
$keyFile = Join-Path $KevDir '.exa-api-key'
if (-not (Test-Path $keyFile)) {
    $bytes = New-Object byte[] 24
    [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $key = 'kev-' + (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
    Set-Content -Path $keyFile -Value $key -NoNewline -Encoding ascii
    Write-Host "Created API key in $keyFile"
}
$env:KEV_API_KEY = (Get-Content $keyFile -Raw).Trim()

if (-not $BindHost) {
    $BindHost = (Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway } |
        Select-Object -First 1).IPv4Address.IPAddress
    if (-not $BindHost) { $BindHost = '127.0.0.1' }
}
Write-Host "Kev ($Model) on http://${BindHost}:$Port"

# Started from the LLM dashboard or a logon task, PATH may not include the user's tools.
$uv = (Get-Command uv -ErrorAction SilentlyContinue).Source
if (-not $uv) { $uv = Join-Path $env:USERPROFILE '.local\bin\uv.exe' }

Set-Location $KevDir
& $uv run --extra serve python -m kev.serve --run $Model --device $Device --host $BindHost --port $Port
