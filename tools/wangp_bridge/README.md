# WanGP bridge for Exa

Exa's media service speaks only the OpenAI `POST /v1/images/generations`
shape. WanGP has no such endpoint — its API is the Python `shared.api`
module. `bridge.py` sits between them: it exposes the OpenAI shape and
translates each request into a WanGP `submit_task` call, returning the
result as `data[].b64_json` (PNG, as Exa expects).

## Run

Use the WanGP virtualenv's Python — it carries torch and the rest:

```bat
tools\wangp_bridge\start_bridge.bat
```

or directly:

```bat
C:\windows-source\Wan2GP\env_venv\Scripts\python.exe bridge.py --host 0.0.0.0 --port 7870
```

The WanGP session is created lazily on the first request, so starting
the bridge costs no GPU memory. The model loads on demand and stays
resident until the bridge exits (or, with GPU turns on, until the image
is done). Generation jobs are serialized — one
GPU job at a time.

## Point Exa at it

Settings > Automation > Media generation:

- API key: anything (the bridge ignores it)
- Base URL: `http://<this-PC's LAN IP>:7870/v1`
- Image model: `ming_image_0_2_design` (or any WanGP image model type)
- Video model: unused — this bridge is images only

Ask Exa to "generate an image of …" and the result is stored as a file
in Files, shown inline in the chat. On this machine the first image
took ~2.5 minutes (session + model load); later ones take ~1 minute.

## Options

| Flag / env | Default | Meaning |
|---|---|---|
| `--root` / `WANGP_ROOT` | `C:\windows-source\Wan2GP` | WanGP install |
| `--host` / `WANGP_BRIDGE_HOST` | `0.0.0.0` | Bind address |
| `--port` / `WANGP_BRIDGE_PORT` | `7870` | Port |
| `--model` / `WANGP_MODEL` | `ming_image_0_2_design` | Default image model |
| `--timeout` / `WANGP_TIMEOUT` | `1800` | Seconds per generation |
| `--llm-url` / `WANGP_LLM_URL` | (none) | Strata server to unload during each image |
| `--llm-key-file` / `WANGP_LLM_KEY_FILE` | (none) | File holding its API key |
| `--cli-args` / `WANGP_CLI_ARGS` | (none) | Extra args for `shared.api.init` |

`GET /health` reports whether the session is loaded yet.

## Sharing one GPU with Strata

A language model and an image model rarely fit on one card together. With
`WANGP_LLM_URL` set, each image request waits for the current reply, unloads
the language model, makes the image and frees its own memory. Strata loads
again by itself on the next request.

1. Put the settings for this PC in `bridge.local.bat` (not in git):

   ```bat
   set "WANGP_LLM_URL=http://127.0.0.1:8011"
   set "WANGP_LLM_KEY_FILE=C:\path\to\api-key.txt"
   ```

2. In Strata's run config, hold a reload back while an image is made:

   ```json
   "before_load": ["C:\\path\\to\\python.exe", "C:\\path\\to\\wait_for_gpu.py",
                   "http://127.0.0.1:7870/health"],
   "before_load_timeout_s": 900
   ```

If the language model stays busy for 5 minutes, the image request fails with
a 503 and nothing is unloaded. Tests: `python -m unittest test_gpu_turns`.

## Notes

- LAN only: the bridge binds all interfaces and checks no credentials.
  Do not port-forward it.
- Android release builds block cleartext HTTP; Exa's manifest sets
  `android:usesCleartextTraffic="true"` for this (and the existing LAN
  LLM endpoints). All cloud endpoints still use HTTPS.
- WanGP's terms ask integrators to disclose WanGP is behind the scene —
  the Media generation screen should say so when this bridge is in use.
