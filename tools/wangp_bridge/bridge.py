#!/usr/bin/env python3
"""Tiny OpenAI-compatible bridge to a local WanGP installation.

Exa's media service speaks only the OpenAI ``/images/generations`` shape,
but WanGP has no such endpoint - its API is the Python ``shared.api`` module.
This bridge exposes one:

    POST /v1/images/generations
        {"model": "ming_image_0_2_design", "prompt": "...",
         "n": 1, "size": "1024x1024", "output_format": "png"}
    ->  {"created": ..., "model": ..., "data": [{"b64_json": "..."}]}

Run it with the WanGP virtualenv's Python (it carries torch etc.):

    C:\\windows-source\\Wan2GP\\env_venv\\Scripts\\python.exe bridge.py

The WanGP session is created lazily on the first request, so starting the
bridge costs no GPU memory; the model loads on demand and stays resident
until the bridge exits. Generation jobs are serialized - one GPU job at
a time.

This is a LAN tool: it binds 0.0.0.0 and ignores the Authorization
header. Do not expose it beyond the LAN.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from gpu_turns import GpuBusyError, GpuTurns  # noqa: E402

SIZE_RE = re.compile(r"^(\d+)x(\d+)$")

_session = None
_session_lock = threading.Lock()
_job_lock = threading.Lock()


def log(message: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {message}", flush=True)


def _default_root() -> Path:
    env = os.environ.get("WANGP_ROOT")
    if env:
        return Path(env)
    for candidate in (Path(r"C:\windows-source\Wan2GP"), Path.home() / "WanGP"):
        if (candidate / "wgp.py").exists():
            return candidate
    return Path(r"C:\windows-source\Wan2GP")


def get_session(root: Path, cli_args: list[str]):
    """Create the WanGP session once, on first use."""
    global _session
    with _session_lock:
        if _session is not None:
            return _session
        root = root.resolve()
        if not (root / "wgp.py").exists():
            raise FileNotFoundError(f"WanGP not found at {root} (no wgp.py)")
        os.chdir(root)
        if str(root) not in sys.path:
            sys.path.insert(0, str(root))
        from shared.api import init

        log(f"initializing WanGP session at {root} ...")
        _session = init(root=root, cli_args=cli_args)
        log("WanGP session ready")
        return _session


def generate(session, model_type: str, prompt: str, size: str, count: int,
              timeout: float) -> list[bytes]:
    """Run one image task and return the generated PNG bytes."""
    settings = session.get_default_settings(model_type)
    settings.update(
        {
            "model_type": model_type,
            "prompt": prompt,
            "image_mode": 1,
            "resolution": size,
            "batch_size": max(1, min(4, count)),
        }
    )
    log(f"generating {settings['batch_size']} image(s) with {model_type} "
        f"at {size}: {prompt[:80]}")
    try:
        result = session.submit_task(settings).result(timeout=timeout)
    except BaseException:
        session.cancel()  # a job that timed out would keep the GPU
        raise
    if not result.success:
        messages = "; ".join(str(e) for e in result.errors) or "unknown error"
        raise RuntimeError(f"WanGP generation failed: {messages}")
    if not result.generated_files:
        raise RuntimeError("WanGP finished but produced no files")
    images = []
    for path in result.generated_files:
        data = Path(path).read_bytes()
        if data[:8] != b"\x89PNG\r\n\x1a\n":
            # Exa hardcodes .png for b64 results, so re-encode whatever
            # WanGP saved (usually JPEG) as a real PNG.
            import io

            from PIL import Image

            with Image.open(io.BytesIO(data)) as image:
                buffer = io.BytesIO()
                image.convert("RGB").save(buffer, format="PNG")
                data = buffer.getvalue()
            log(f"converted {Path(path).name} to PNG")
        images.append(data)
    log(f"done: {len(images)} image(s)")
    return images


class Handler(BaseHTTPRequestHandler):
    server_version = "WanGPBridge/1.0"

    # -- plumbing ---------------------------------------------------------
    def log_message(self, fmt: str, *args):  # keep the console readable
        log(f"{self.client_address[0]} {fmt % args}")

    def _send_json(self, status: int, payload: dict) -> None:
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _error(self, status: int, message: str) -> None:
        self._send_json(status, {"error": {"message": message, "type": "bridge_error"}})

    # -- routes ------------------------------------------------------------
    def do_GET(self) -> None:
        if self.path.rstrip("/") in ("/health", "/v1/health"):
            self._send_json(200, {
                "ok": True,
                "default_model": self.server.default_model,
                "session_loaded": _session is not None,
                "gpu_in_use": self.server.turns.in_use,
            })
        else:
            self._error(404, f"no such route: {self.path}")

    def do_POST(self) -> None:
        if self.path.rstrip("/") != "/v1/images/generations":
            self._error(404, f"no such route: {self.path}")
            return
        try:
            length = int(self.headers.get("Content-Length") or 0)
            body = json.loads(self.rfile.read(length) or b"{}")
        except (ValueError, json.JSONDecodeError) as exc:
            self._error(400, f"invalid JSON body: {exc}")
            return
        prompt = str(body.get("prompt") or "").strip()
        if not prompt:
            self._error(400, "prompt is required")
            return
        model = str(body.get("model") or self.server.default_model).strip()
        size = str(body.get("size") or "1024x1024").strip()
        if not SIZE_RE.match(size):
            self._error(400, "size must be WxH, e.g. 1024x1024")
            return
        try:
            count = int(body.get("n") or 1)
        except (TypeError, ValueError):
            count = 1
        try:
            with _job_lock, self.server.turns.turn():
                session = get_session(self.server.root, self.server.cli_args)
                try:
                    images = generate(session, model, prompt, size, count,
                                      self.server.timeout)
                finally:
                    if self.server.turns.enabled:
                        session.close()  # free the model's VRAM and RAM
                        log("image model released")
        except FileNotFoundError as exc:
            self._error(503, str(exc))
        except GpuBusyError as exc:
            self._error(503, str(exc))
        except ValueError as exc:
            self._error(400, str(exc))
        except Exception as exc:  # generation failure, timeout, bad model...
            self._error(500, str(exc))
        else:
            self._send_json(200, {
                "created": int(time.time()),
                "model": model,
                "data": [
                    {"b64_json": base64.b64encode(data).decode()}
                    for data in images
                ],
            })


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=_default_root())
    parser.add_argument("--host", default=os.environ.get("WANGP_BRIDGE_HOST", "0.0.0.0"))
    parser.add_argument("--port", type=int,
                       default=int(os.environ.get("WANGP_BRIDGE_PORT", "7870")))
    parser.add_argument("--model", default=os.environ.get("WANGP_MODEL", "ming_image_0_2_design"))
    parser.add_argument("--timeout", type=float,
                       default=float(os.environ.get("WANGP_TIMEOUT", "1800")),
                       help="seconds to wait for one generation (default 1800)")
    parser.add_argument("--cli-args", default=os.environ.get("WANGP_CLI_ARGS", ""),
                       help="space-separated cli_args passed to shared.api.init")
    parser.add_argument("--llm-url", default=os.environ.get("WANGP_LLM_URL", ""),
                       help="Strata server to unload during each image, e.g. http://127.0.0.1:8011")
    parser.add_argument("--llm-key-file", default=os.environ.get("WANGP_LLM_KEY_FILE", ""),
                       help="file holding that server's API key")
    args = parser.parse_args()

    server = ThreadingHTTPServer((args.host, args.port), Handler)
    server.root = args.root
    server.default_model = args.model
    server.timeout = args.timeout
    server.cli_args = args.cli_args.split()
    server.turns = GpuTurns(args.llm_url, args.llm_key_file, log=log)
    log(f"listening on http://{args.host}:{args.port}/v1 "
        f"(default model {args.model}, WanGP at {args.root})")
    if server.turns.enabled:
        log(f"taking GPU turns with the language model at {args.llm_url}")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        log("stopping")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
