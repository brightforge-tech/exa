"""Strata ``before_load`` command: wait until the image bridge is off the GPU.

    python wait_for_gpu.py http://127.0.0.1:7870/health [seconds]

Exits 0 when the bridge is idle or not running, 1 when it is still working
after the given time (default 840 s).
"""

import json
import sys
import time
import urllib.error
import urllib.request


def main(url: str, limit: float, poll: float = 0.5) -> int:
    deadline = time.monotonic() + limit
    misses = 0
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=5) as response:
                if not json.load(response).get("gpu_in_use"):
                    return 0
            misses = 0
        except urllib.error.URLError as exc:
            if isinstance(exc.reason, ConnectionRefusedError):
                return 0  # the bridge is not running
            misses += 1
        except (OSError, ValueError):
            misses += 1  # a slow answer while it generates: ask again
        if misses >= 24:
            print("the image bridge does not answer")
            return 1
        time.sleep(poll)
    print("an image is still being made on this GPU")
    return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1], float(sys.argv[2]) if len(sys.argv) > 2 else 840))
