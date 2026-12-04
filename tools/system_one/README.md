# Fast decisions: a System One model for Exa

Exa can use a small *decision model* beside its main AI. Instead of writing
text, it reads a short fact and answers a typed question (yes/no, or pick
one of several options) with a probability, in about half a second on a
PC's CPU. Exa uses it to:

- tell routine noise (a sync timestamp moved) from real changes in a
  connected business system;
- judge whether a task fact needs raising today;
- spot a new task that duplicates one you already have;
- pick the group of tools a chat message needs, beside the main router. It
  can add a group the router missed, or step in when the router fails, but
  never removes one.

It is optional: without one, Exa decides exactly as before. Anything that
would hide something from you waits for **Settings → Proactive Exa → Let it
set things aside**. Why it is built this way is explained in
[ARCHITECTURE.md, "Fast decisions"](../../exa_mobile/docs/ARCHITECTURE.md).

Any server that speaks the TypeSafe `POST /v1/systemone` API works. These
two scripts run one on a Windows PC, CPU only, so it never competes with a
main model for GPU memory.

## Recommended: Liquid AI d1-3B (`start-d1.ps1`)

Served by stock [llama.cpp](https://github.com/ggml-org/llama.cpp)
`llama-server`. On Exa's own tests it picked the right tool group for 91% of
64 chat requests and found 7 of 7 duplicate tasks. It runs at about 0.5 s
per yes/no and about 2 s per 15-way choice on a 6-core CPU.

1. Download `d1-3B-Q4_K_M.gguf` from
   [LiquidAI/d1-3B-GGUF](https://huggingface.co/LiquidAI/d1-3B-GGUF).
   It is under the LFM Open License: check that its terms fit your use.
2. Create a key file with one random key per line.
3. Run:
   ```powershell
   .\start-d1.ps1 -Model C:\d1\d1-3B-Q4_K_M.gguf -KeyFile C:\d1\.exa-api-key
   ```
   Add `-Server <path to llama-server.exe>` if llama-server is not on PATH.

## Alternative: Kev-0.8B (`start-kev.ps1`)

[Kev](https://github.com/jaredpalmer/kev) (Apache-2.0) is smaller and
somewhat faster, but weaker at routing (69%). Clone it, run
`uv sync --extra serve` in it, then run `.\start-kev.ps1 -KevDir <clone>`.
The script creates a key file the first time.

## Connect Exa

In **Settings → Proactive Exa → Fast decisions**, enter the server address
and the key, then press **Test**.

Both scripts listen on the PC's own network address, not on every interface.
Requests carry task titles and business records, so use HTTPS when the phone
is away from home: Tailscale is a good fit. If you publish the server with
Tailscale Funnel, publish only `/v1`. In `llama-server`, every `/v1` route
except `/v1/models` and `/v1/health` needs the key.
