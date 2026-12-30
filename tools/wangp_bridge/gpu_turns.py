"""Take turns on one GPU with a Strata language model.

Before an image the bridge asks Strata to unload (``POST /unload``), which
Strata only does between replies. Strata loads itself again on its next
request. Its ``before_load`` command (wait_for_gpu.py) holds that load back
while ``GpuTurns.in_use`` is true, so a background request cannot take the
GPU back halfway through an image.
"""

from __future__ import annotations

import json
import threading
import time
import urllib.error
import urllib.request
from contextlib import contextmanager
from pathlib import Path


class GpuBusyError(RuntimeError):
    """The language model did not give the GPU back in time."""


class GpuTurns:
    def __init__(self, url: str = "", key_file: str = "", wait: float = 300,
                 poll: float = 0.5, log=print):
        self.url = url.rstrip("/")
        self.key_file = key_file
        self.wait = wait
        self.poll = poll
        self.log = log
        self._in_use = threading.Event()

    @property
    def enabled(self) -> bool:
        return bool(self.url)

    @property
    def in_use(self) -> bool:
        return self._in_use.is_set()

    def _unload(self) -> str:
        """One attempt: unloaded, not loaded, busy or not running."""
        headers = {"Content-Type": "application/json"}
        if self.key_file:
            key = Path(self.key_file).read_text(encoding="utf-8-sig").strip()
            headers["Authorization"] = f"Bearer {key}"
        request = urllib.request.Request(
            f"{self.url}/unload", data=b"{}", headers=headers, method="POST")
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                return str(json.load(response).get("status"))
        except urllib.error.HTTPError as exc:
            with exc:
                if exc.code == 409:
                    return "busy"
                raise GpuBusyError(
                    f"the language model refused to unload (HTTP {exc.code})"
                ) from exc
        except urllib.error.URLError as exc:
            if isinstance(exc.reason, ConnectionRefusedError):
                return "not running"
            raise GpuBusyError(
                f"the language model did not answer: {exc.reason}") from exc

    @contextmanager
    def turn(self):
        """Hold the GPU: the language model is unloaded for the duration."""
        if not self.enabled:
            yield
            return
        deadline = time.monotonic() + self.wait
        started = time.monotonic()
        try:
            while True:
                # Claimed before asking, so a request that arrives right after
                # the unload already sees it. Let go again when the model is
                # busy: it may itself be waiting for the GPU in before_load.
                self._in_use.set()
                status = self._unload()
                if status in ("unloaded", "not loaded", "not running"):
                    break
                self._in_use.clear()
                if status != "busy":
                    raise GpuBusyError(
                        f"the language model cannot unload ({status})")
                if time.monotonic() >= deadline:
                    raise GpuBusyError(
                        "the language model was still busy after "
                        f"{self.wait:.0f} s; try again in a moment")
                time.sleep(self.poll)
            self.log(f"GPU turn: language model {status} "
                     f"({time.monotonic() - started:.1f} s)")
            yield
        finally:
            self._in_use.clear()
