import json
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import wait_for_gpu
from gpu_turns import GpuBusyError, GpuTurns


class Fake:
    """An HTTP server whose reply is chosen per request."""

    def __init__(self, reply):
        self.seen = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def _answer(self):
                self.rfile.read(int(self.headers.get("Content-Length") or 0))
                outer.seen.append((self.path, self.headers.get("Authorization")))
                code, body = reply(len(outer.seen))
                data = json.dumps(body).encode()
                self.send_response(code)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            do_GET = do_POST = _answer

            def log_message(self, *args):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_port}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def quiet(*_):
    pass


class TurnTest(unittest.TestCase):
    def fake(self, reply):
        fake = Fake(reply)
        self.addCleanup(fake.close)
        return fake

    def test_off_by_default(self):
        turns = GpuTurns(log=quiet)
        with turns.turn():
            self.assertFalse(turns.in_use)

    def test_waits_for_the_reply_then_holds_the_gpu(self):
        fake = self.fake(lambda n: (409, {"status": "busy"}) if n < 3
                         else (200, {"status": "unloaded"}))
        with tempfile.TemporaryDirectory() as folder:
            key = Path(folder) / "key"
            key.write_text("k1\n")
            turns = GpuTurns(fake.url, str(key), poll=0.01, log=quiet)
            with turns.turn():
                self.assertTrue(turns.in_use)
        self.assertFalse(turns.in_use)
        self.assertEqual(fake.seen, [("/unload", "Bearer k1")] * 3)

    def test_gives_up_when_always_busy(self):
        fake = self.fake(lambda n: (409, {"status": "busy"}))
        turns = GpuTurns(fake.url, wait=0.05, poll=0.01, log=quiet)
        with self.assertRaises(GpuBusyError):
            with turns.turn():
                self.fail("must not start")
        self.assertFalse(turns.in_use)

    def test_refused_key_stops_the_image(self):
        fake = self.fake(lambda n: (401, {}))
        turns = GpuTurns(fake.url, log=quiet)
        with self.assertRaises(GpuBusyError):
            with turns.turn():
                self.fail("must not start")
        self.assertFalse(turns.in_use)

    def test_model_not_running(self):
        fake = Fake(lambda n: (200, {}))
        fake.close()
        with GpuTurns(fake.url, log=quiet).turn():
            pass
        self.assertEqual(wait_for_gpu.main(fake.url, 5), 0)

    def test_released_after_a_failed_image(self):
        fake = self.fake(lambda n: (200, {"status": "unloaded"}))
        turns = GpuTurns(fake.url, log=quiet)
        with self.assertRaises(RuntimeError):
            with turns.turn():
                raise RuntimeError("image failed")
        self.assertFalse(turns.in_use)

    def test_load_waits_for_the_image(self):
        fake = self.fake(lambda n: (200, {"gpu_in_use": n < 4}))
        self.assertEqual(wait_for_gpu.main(fake.url, 5, poll=0.01), 0)
        self.assertEqual(len(fake.seen), 4)

    def test_load_wait_is_bounded(self):
        fake = self.fake(lambda n: (200, {"gpu_in_use": True}))
        self.assertEqual(wait_for_gpu.main(fake.url, 0.05, poll=0.01), 1)

    def test_waiting_load_and_next_image_do_not_deadlock(self):
        # Strata answers busy while its before_load waits for the bridge.
        loading = threading.Event()
        loading.set()
        fake = self.fake(lambda n: (409, {"status": "busy"}) if loading.is_set()
                         else (200, {"status": "unloaded"}))
        turns = GpuTurns(fake.url, wait=5, poll=0.02, log=quiet)
        bridge = self.fake(lambda n: (200, {"gpu_in_use": turns.in_use}))

        def load():
            wait_for_gpu.main(bridge.url, 5, poll=0.013)
            loading.clear()

        started = time.monotonic()
        threading.Thread(target=load, daemon=True).start()
        with turns.turn():
            pass
        self.assertLess(time.monotonic() - started, 4)


if __name__ == "__main__":
    unittest.main()
