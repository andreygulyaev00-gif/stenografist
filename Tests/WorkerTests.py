"""Offline frame validation tests. Only synthetic data, no model downloads."""
import importlib.util
import io
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("worker", Path(__file__).resolve().parents[1] / "Runtime/worker.py")
worker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(worker)


def packet(payload):
    return worker.HEADER.pack(len(payload)) + payload


class WorkerTests(unittest.TestCase):
    def exchange(self, data):
        response = io.BytesIO()
        worker.serve(io.BytesIO(data), response)
        return response.getvalue()

    def test_frames(self):
        for bad in (b"", b"x", packet(b"tno-name"), packet(b"sbad"), packet(b"unknown")):
            with self.subTest(bad=bad):
                self.assertEqual(self.exchange(bad), packet(b"-invalid") if len(bad) > 4 else b"")
        self.assertEqual(self.exchange(packet(b"sabc") + packet(b"x")), packet(b"-invalid") * 2)
        self.assertEqual(self.exchange(worker.HEADER.pack(worker.MAX_FRAME + 1)), b"")
        self.assertEqual(self.exchange(packet(b"xyz")[:-1]), b"")

    def test_optional_voice_and_integrity(self):
        self.addCleanup(setattr, worker, "WEIGHTS", worker.WEIGHTS)
        with tempfile.TemporaryDirectory() as folder:
            worker.WEIGHTS = Path(folder)
            message = packet(b"tbaya\0hello")
            self.assertEqual(self.exchange(message), packet(b"-missing_tts"))
            (worker.WEIGHTS / "v4_ru.pt").write_bytes(b"synthetic invalid file")
            self.assertEqual(self.exchange(message), packet(b"-integrity"))


if __name__ == "__main__":
    unittest.main()
