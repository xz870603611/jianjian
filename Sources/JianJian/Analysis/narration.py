"""Local Mandarin speech for short hooks."""
import fcntl
import json
import subprocess
import sys
import wave

import numpy as np
from setup import ROOT, fetch

VOICE = ROOT / "voice"
REVISION = "1939ad2a8e416c0acfeecc08a694d14ef25f2231"
SPEAKERS = ("zf_xiaoxiao", "zf_xiaobei")
RATE = 24000


def prepare(speaker):
    VOICE.mkdir(exist_ok=True)
    with (VOICE / "install.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        marker = VOICE / "runtime-v1"
        if not marker.exists():
            subprocess.run([sys.executable, "-m", "pip", "install", "--disable-pip-version-check",
                            "onnxruntime==1.22.1", "misaki[zh]==0.9.4"], check=True)
            marker.touch()
        for name in ("onnx/model_quantized.onnx", "tokenizer.json", f"voices/{speaker}.bin"):
            fetch(("voice", "onnx-community/Kokoro-82M-v1.0-ONNX", REVISION, name))


def narrate(path, text, speaker, speed=1.0):
    if speaker not in SPEAKERS:
        speaker = SPEAKERS[0]
    prepare(speaker)
    import onnxruntime as ort
    from misaki.zh import ZHG2P

    phones, _ = ZHG2P()(text)
    vocab = json.loads((VOICE / "tokenizer.json").read_text())["model"]["vocab"]
    tokens = [vocab[c] for c in phones if c in vocab]
    if not tokens or len(tokens) > 509:
        raise ValueError("口播文案无法转换为有效发音。")
    styles = np.fromfile(VOICE / f"voices/{speaker}.bin", dtype=np.float32).reshape(-1, 256)
    session = ort.InferenceSession(str(VOICE / "onnx/model_quantized.onnx"), providers=["CPUExecutionProvider"])
    inputs = {"input_ids": np.array([[0, *tokens, 0]], dtype=np.int64),
              "style": styles[[len(tokens)]], "speed": np.array([speed], dtype=np.float32)}
    samples = session.run(None, inputs)[0].reshape(-1)
    active = np.flatnonzero(np.abs(samples) > 0.008)
    if not len(active):
        raise ValueError("未生成有效的口播声音。")
    samples = samples[max(0, active[0]-720):active[-1]+2160]
    pcm = (samples * (27000 / np.max(np.abs(samples)))).astype("<i2")
    with wave.open(str(path), "wb") as audio:
        audio.setparams((1, 2, RATE, 0, "NONE", ""))
        audio.writeframes(pcm.tobytes())
    return pcm.astype(np.int32), RATE
