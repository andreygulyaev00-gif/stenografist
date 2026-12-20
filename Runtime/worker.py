"""One private worker per app. Inference uses only local files and standard streams."""
import hashlib
import io
import os
from pathlib import Path
import struct
import sys
import wave

BASE = Path(__file__).resolve().parent
WEIGHTS = BASE / "weights"
GIGA_REV = "323ca6982c2238f9a7dd728e769dce09e1bcb908"
GIGA_SHA256 = "ebf5be9583bca7f1da466497be1c389f1d0a1b21e20c14ef0fe0ebab06acdea5"
GIGA = "https://cdn.chatwm.opensmodel.sberdevices.ru/GigaAM/"
SILERO = "https://models.silero.ai/models/tts/ru/v4_ru.pt"
HASHES = {
    "v4_rnnt.ckpt": "3b44d3f09af3619e5a36efa86debc2807158e077457d41f683b9155ca7bd5f19",
    "v4_rnnt_raw_tokenizer.model": "dcbe2598d1b374065091832970593a06065d498a43fbb1787de73e180d0556bc",
    "v4_rnnt_e2e_tokenizer.model": "f547bcb38e071694ef1ddb25d9d40c86b4ab88cd0b16ab9fd52f27dd52c48e39",
    "v4_ru.pt": "896ab96347d5bd781ab97959d4fd6885620e5aab52405d3445626eb7c1414b00",
}
MAX_FRAME = 1 + 44 + 2 * 16000 * 120
HEADER = struct.Struct(">I")


class WorkerError(Exception):
    pass


def verify(path, expected):
    if path.is_symlink() or not path.is_file():
        raise WorkerError("integrity")
    with path.open("rb") as f:
        digest = hashlib.sha256()
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(chunk)
        if digest.hexdigest() != expected:
            raise WorkerError("integrity")


def download(root, voice):
    """Called only by setup.sh. Do not fetch anything during speech processing."""
    import subprocess
    import tempfile

    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    for name, digest in HASHES.items():
        if name == "v4_ru.pt" and not voice:
            continue
        target = root / name
        if target.exists():
            try:
                verify(target, digest)
                continue
            except WorkerError:
                print("Файл не прошёл проверку, загружаю заново", name, flush=True)
        url = SILERO if name == "v4_ru.pt" else GIGA + name
        print("Загрузка", name, flush=True)
        with tempfile.NamedTemporaryFile(dir=root, delete=False) as f:
            temp = Path(f.name)
        try:
            subprocess.run(["/usr/bin/curl", "-q", "--fail", "--location", "--proto", "=https",
                            "--retry", "3", "--connect-timeout", "20", "--progress-bar",
                            "--output", str(temp), url], check=True)
            verify(temp, digest)
            os.replace(temp, target)
        finally:
            temp.unlink(missing_ok=True)


class Engine:
    recognizer = None
    synth = None

    def load(self, voice=False):
        if voice and not (WEIGHTS / "v4_ru.pt").is_file():
            raise WorkerError("missing_tts")
        for name, sha in HASHES.items():
            if name.endswith(".pt") == voice:
                verify(WEIGHTS / name, sha)
        import torch
        torch.set_num_threads(min(4, os.cpu_count() or 1))
        if voice:
            from torch.package import PackageImporter
            self.synth = PackageImporter(str(WEIGHTS / "v4_ru.pt")).load_pickle("tts_models", "model")
        else:
            # Use Python's zip importer for the upstream inference package.
            # Its offline PyTorch path needs neither ONNX export nor ONNX Runtime.
            package = BASE / "gigaam.zip"
            verify(package, GIGA_SHA256)
            sys.path.insert(0, str(package / ("GigaAM-" + GIGA_REV)))
            import gigaam
            self.recognizer = gigaam.load_model(str(WEIGHTS / "v4_rnnt.ckpt"), device="cpu",
                                              download_root=str(WEIGHTS), fp16_encoder=False)

    def recognize(self, data):
        try:
            with wave.open(io.BytesIO(data), "rb") as f:
                frames = f.getnframes()
                if (f.getnchannels(), f.getsampwidth(), f.getframerate()) != (1, 2, 16000):
                    raise WorkerError("invalid")
                pcm = bytearray(f.readframes(frames))
                if not 1600 <= frames <= 120 * 16000 or len(pcm) != frames * 2:
                    raise WorkerError("invalid")
        except (wave.Error, EOFError):
            raise WorkerError("invalid") from None
        if self.recognizer is None:
            self.load()
        import torch
        parts = []
        with torch.inference_mode():
            audio = torch.frombuffer(pcm, dtype=torch.int16).float().div_(32768)
            # The app normally supplies individual phrases of at most 11 seconds.
            for chunk in audio.split(24 * 16000):
                if chunk.numel() < 4000:
                    chunk = torch.nn.functional.pad(chunk, (0, 4000 - chunk.numel()))
                output = self.recognizer(chunk.unsqueeze(0), torch.tensor([chunk.numel()]))
                texts = self.recognizer.decode(*output)
                parts.append(texts["e2e"][0].strip() or texts["raw"][0].strip())
        return " ".join(parts).strip().encode("utf-8")

    def speak(self, data):
        name, sep, payload = data.partition(b"\0")
        if not sep or name not in (b"aidar", b"baya", b"kseniya", b"xenia", b"eugene") or len(payload) > 4800:
            raise WorkerError("invalid")
        text = " ".join(payload.decode("utf-8").split())
        if not 1 <= len(text) <= 1200 or "\0" in text:
            raise WorkerError("invalid")
        if self.synth is None:
            self.load(voice=True)
        import torch
        import textwrap
        result = io.BytesIO()
        with torch.inference_mode(), wave.open(result, "wb") as out:
            out.setparams((1, 2, 48000, 0, "NONE", "NONE"))
            for line in textwrap.wrap(text, width=220):
                signal = self.synth.apply_tts(text=line, speaker=name.decode("ascii"), sample_rate=48000)
                if out.tell() + signal.numel() > 120 * 48000:
                    raise WorkerError("invalid")
                out.writeframesraw((signal * 32768).clamp(-32768, 32767).short().numpy().tobytes())
        return result.getvalue()


def serve(source, destination):
    engine = Engine()
    while True:
        header = source.read(HEADER.size)
        if len(header) != HEADER.size:
            return
        size, = HEADER.unpack(header)
        if not 1 <= size <= MAX_FRAME:
            return
        body = source.read(size)
        if len(body) != size:
            return
        op = body[:1]
        try:
            if op == b"s":
                data = engine.recognize(body[1:])
            elif op == b"t":
                data = engine.speak(body[1:])
            else:
                raise WorkerError("invalid")
            reply = b"+" + data
        except WorkerError as error:
            reply = b"-" + str(error).encode("ascii")
        except (UnicodeError, ValueError):
            reply = b"-invalid"
        except ImportError:
            reply = b"-unavailable"
        except Exception:
            reply = b"-stt" if op == b"s" else b"-tts"
        destination.write(HEADER.pack(len(reply)) + reply)
        destination.flush()
        body = data = reply = None


if __name__ == "__main__":
    if sys.argv[1:2] == ["--download"]:
        download(Path(sys.argv[2]), "--with-silero" in sys.argv[3:])
    elif sys.argv[1:2] == ["--check"]:
        worker = Engine()
        worker.load()
        if "--with-silero" in sys.argv[2:]:
            worker.load(voice=True)
        print("Модели загружены и проверены.")
    elif len(sys.argv) == 1:
        # Keep import-time messages from native libraries off the protocol pipe.
        with os.fdopen(os.dup(1), "wb") as stream:
            os.dup2(2, 1)
            serve(sys.stdin.buffer, stream)
    else:
        sys.exit(2)
