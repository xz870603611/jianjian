"""Install the local inference runtime and pinned model snapshots for JianJian."""
import concurrent.futures
import hashlib
import os
from pathlib import Path
import platform
import signal
import subprocess
import sys
import time

ROOT = Path.home() / "Library/Application Support/JianJian/analysis-v1"
MODELS = [
    ("whisper", "mlx-community/whisper-small-mlx", "45f3915923c7a79a5a5b5a7d909d39aeb0e5630e",
     ["config.json", "weights.npz"]),
    ("topics", "mlx-community/Qwen2.5-1.5B-Instruct-4bit", "8b403126fc14f14cfc99bb4cfa72ecbc129ea677",
     ["config.json", "model.safetensors", "model.safetensors.index.json", "tokenizer.json",
      "tokenizer_config.json", "special_tokens_map.json", "merges.txt", "vocab.json", "added_tokens.json"])
]


def terminate_with_children():
    # The desktop cancels one worker; stop its decoder or installer children too.
    if os.getpgrp() != os.getpid():
        os.setpgid(0, 0)
    def terminate(signum, _frame):
        signal.signal(signum, signal.SIG_DFL)
        os.killpg(os.getpgrp(), signum)
    signal.signal(signal.SIGTERM, terminate)


def fetch(spec):
    directory, repo, revision, name = spec
    target = ROOT / directory / name
    target.parent.mkdir(parents=True, exist_ok=True)
    checksums = {
        "UVR-MDX-NET-Voc_FT.onnx": "534b2070fcc7df514b13ef660dc8cbb328679c2374d04354a5c42bb14ecce111",
        "onnx/model_quantized.onnx": "fbae9257e1e05ffc727e951ef9b9c98418e6d79f1c9b6b13bd59f5c9028a1478",
        "voices/zf_xiaobei.bin": "5dde6e1c9c4f12c8b327bc29c0cee361a23b52b952c04636858ba637ec66e640",
        "voices/zf_xiaoxiao.bin": "03adb5d5e3ddd88b047954e974e651cb0a4b524c985057e5d872e962c7be1169",
        "voice/tokenizer.json": "77a02c8e164413299b4b4c403b14f8e0e1c1b727db4d46a09d6327b861060a34",
        "weights.npz": "55b6674c9b339702d486e2b1573839a66f8ec8f821ed2886993ef717a86b09f5",
        "model.safetensors": "0979f33d1bc58afcf696d13f57977644e7b11a6f0eec3e631d8e9463d18c0717"
    }
    expected = checksums.get(f"{directory}/{name}", checksums.get(name))
    def valid(path):
        if not path.is_file() or not path.stat().st_size:
            return False
        if not expected:
            return True
        with path.open("rb") as stream:
            return hashlib.file_digest(stream, "sha256").hexdigest() == expected
    if valid(target):
        return
    temp = target.with_suffix(target.suffix + ".part")
    url = f"https://huggingface.co/{repo}/resolve/{revision}/{name}?download=true&t={int(time.time())}"
    if name == "UVR-MDX-NET-Voc_FT.onnx":
        url = f"https://github.com/TRvlvr/model_repo/releases/download/all_public_uvr_models/{name}"
    subprocess.run(["/usr/bin/curl", "-fLsS", "--retry", "3", "--connect-timeout", "15",
                    "-o", str(temp), url], check=True)
    if not valid(temp):
        raise ValueError(f"模型文件校验失败：{name}，请重试。")
    os.replace(temp, target)


if __name__ == "__main__":
    if platform.machine() != "arm64" or sys.version_info[:2] != (3, 11):
        sys.exit("本地模型需要 Apple 芯片和 Python 3.11")
    terminate_with_children()
    import fcntl
    ROOT.mkdir(parents=True, exist_ok=True)
    lock = (ROOT / ".setup.lock").open("a")
    fcntl.flock(lock, fcntl.LOCK_EX)
    if not (ROOT / "venv/bin/python").exists():
        subprocess.run([sys.executable, "-m", "venv", str(ROOT / "venv")], check=True)
    subprocess.run([str(ROOT / "venv/bin/pip"), "install", "--disable-pip-version-check", "--no-cache-dir",
                    "mlx-whisper==0.4.3", "mlx-lm==0.28.3", "imageio-ffmpeg==0.6.0"], check=True)
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        list(pool.map(fetch, [(d, r, v, f) for d, r, v, files in MODELS for f in files]))
    (ROOT / "ready").touch()
