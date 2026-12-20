"""Run with uv run --no-project --python 3.12 tools/amphion_live/setup.py."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

ROOT = Path(os.environ["LOCALAPPDATA"]) / "BrightForge" / "AmphionLive"
SOURCE = ROOT / "upstream"
REVISION = "49e48cc838116ecb9f689a948df797dd7669ceaf"
MODELS = {
    "amphionlive-1.7b": ("AmphionLive/AmphionLive-1.0-1.7B",
                         "f56b44f3ab2666d3b071cd62fcdb23f3e83cbd67"),
    "nemotron": ("nvidia/nemotron-3.5-asr-streaming-0.6b",
                 "ea30d66debe3740a08b573244286791d423d6b3e"),
}


def install_weights():
    manifest = json.loads(Path(__file__).with_name("weights.json").read_text())
    for folder, (repo, revision) in MODELS.items():
        directory = ROOT / "weights" / folder
        directory.mkdir(parents=True, exist_ok=True)
        for name, expected in manifest[folder].items():
            path = directory / name
            candidate = path if path.exists() else directory / (name + ".partial")
            if candidate != path:
                subprocess.check_call([
                    "curl.exe", "--retry", "3", "--fail", "--location", "-C", "-",
                    "-o", candidate, f"https://huggingface.co/{repo}/resolve/{revision}/{name}",
                ])
            with candidate.open("rb") as data:
                if hashlib.file_digest(data, "sha256").hexdigest() != expected:
                    sys.exit(f"SHA-256 mismatch. Check {candidate} before retrying.")
            if candidate != path:
                candidate.rename(path)
        print(f"Verified {repo} at {revision}", flush=True)


def main():
    ROOT.mkdir(parents=True, exist_ok=True)
    git = ["git", "-C", SOURCE]
    if not SOURCE.exists():
        subprocess.check_call(["git", "init", SOURCE])
        subprocess.check_call(git + ["fetch", "--depth", "1",
                                     "https://github.com/AmphionTeam/AmphionLive.git", REVISION])
        subprocess.check_call(git + ["checkout", "--detach", "FETCH_HEAD"])
    if subprocess.check_output(git + ["rev-parse", "HEAD"], text=True).strip() != REVISION:
        sys.exit(f"Unexpected upstream checkout in {SOURCE}")

    python = ROOT / ".venv" / "Scripts" / "python.exe"
    if not python.exists():
        subprocess.check_call(["uv", "venv", "--python", "3.12", ROOT / ".venv"])
    install = ["uv", "pip", "install", "--python", python]
    subprocess.check_call(install + [
        "--index", "https://download.pytorch.org/whl/cpu",
        "torch==2.16.0+cpu", "torchaudio==2.11.1+cpu",
    ])
    subprocess.check_call(install + [
        "transformers==5.27.1", "safetensors==0.8.0", "numpy==2.3.5", "scipy==1.18.1",
        "soundfile==0.14.0", "pyyaml==6.0.5", "onnxruntime==1.32.0", "sounddevice==0.5.6",
        "silero-vad==6.3",
    ])
    subprocess.check_call(["uv", "pip", "check", "--python", python])
    install_weights()
    print(f"Installed in {ROOT}")


if __name__ == "__main__":
    main()
