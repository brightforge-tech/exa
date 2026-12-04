<#
Starts Liquid AI d1-3B, the System One decision model Exa's brain uses for
fast, typed decisions (see exa_mobile/docs/ARCHITECTURE.md, "Fast decisions").
It replaced Kev-0.8B on 2026-12-04: same TypeSafe POST /v1/systemone API,
served natively by llama.cpp's llama-server, and clearly better on Exa's tests
(tool-group routing 92% vs 69%, duplicates 7/7 vs 6/7, sharper noise calls).

CPU only (-ngl 0, --device none) so it never competes with the main LLM for
GPU memory: about 0.5 s for a yes/no decision, ~2 s for a 15-way choice.

  -Model    the d1 GGUF (LiquidAI/d1-3B-GGUF, d1-3B-Q4_K_M.gguf; LFM Open License)
  -Port     the port the phone (or the Funnel) connects to
  -KeyFile  bearer keys, one per line. Shared with Kev (C:\kev\.exa-api-key) so
            the app's saved key works with either model.
  -Server   llama.cpp's llama-server (default: the one on PATH)
  -BindHost the address to listen on. Default: this PC's address on the network
            with the default gateway, never every interface.

Only /v1 is published through Tailscale Funnel; llama-server's web UI is off
and every /v1 route except /v1/models and /v1/health needs the key.
#>
param(
    [string]$Model = 'C:\d1\d1-3B-Q4_K_M.gguf',
    [int]$Port = 8010,
    [string]$KeyFile = 'C:\kev\.exa-api-key',
    [string]$Server = 'llama-server',
    [int]$Threads = 6,
    [string]$BindHost = ''
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path $KeyFile)) { throw "No API key file at $KeyFile (run start-kev.ps1 once, or create it)" }

if (-not $BindHost) {
    $BindHost = (Get-NetIPConfiguration | Where-Object { $_.IPv4DefaultGateway } |
        Select-Object -First 1).IPv4Address.IPAddress
    if (-not $BindHost) { $BindHost = '127.0.0.1' }
}
Write-Host "d1 ($Model) on http://${BindHost}:$Port"

# --alias: replies name the model "d1-3b" instead of this PC's file path.
& $Server -m $Model --alias d1-3b --host $BindHost --port $Port --api-key-file $KeyFile --no-webui `
    -t $Threads -tb $Threads -ngl 0 --device none -np 1 -c 4096
