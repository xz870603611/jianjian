"""Extract stereo vocals with the UVR MDX-Net Voc_FT model."""
import fcntl
import subprocess
from pathlib import Path

import imageio_ffmpeg
import numpy as np
from setup import ROOT, fetch

RATE = 44100
FFT = 7680
HOP = 1024
BINS = 3072
FRAMES = 256
MODEL = "UVR-MDX-NET-Voc_FT.onnx"


def separate(source, start, duration, destination):
    import onnxruntime as ort
    from scipy.signal import stft, istft

    with (ROOT / "voice/install.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        fetch(("voice", "TRvlvr/model_repo", "all_public_uvr_models", MODEL))
    options = ort.SessionOptions()
    options.intra_op_num_threads = 4
    model = ort.InferenceSession(str(ROOT / "voice" / MODEL), options, providers=["CPUExecutionProvider"])
    raw = subprocess.check_output([
        imageio_ffmpeg.get_ffmpeg_exe(), "-v", "error", "-ss", str(start), "-i", str(source),
        "-t", str(duration), "-map", "0:a:0", "-ac", "2", "-ar", str(RATE), "-f", "f32le", "-"
    ])
    audio = np.frombuffer(raw, dtype="<f4").reshape(-1, 2).T
    if not audio.size:
        raise ValueError("选中片段没有可分离的声音。")
    # Keep the centre of each window so model edges never meet audible cuts.
    margin = 20 * HOP
    width = (FRAMES - 1) * HOP
    step = width - 2 * margin
    padded = np.pad(audio, ((0, 0), (margin, width)))
    result = np.empty_like(audio)
    for offset in range(0, audio.shape[1], step):
        block = padded[:, offset:offset+width]
        _, _, spectrum = stft(block, nperseg=FFT, noverlap=FFT-HOP, padded=False)
        # MDX expects unnormalised real/imaginary channels interleaved per ear.
        spectrum *= FFT / 2
        features = np.stack((spectrum.real, spectrum.imag), axis=1).reshape(1, 4, -1, FRAMES)
        features[:, :, :3] = 0
        output = model.run(None, {model.get_inputs()[0].name: features[:, :, :BINS]})[0][0]
        spectrum.fill(0)
        spectrum[:, :BINS] = (output[::2] + 1j * output[1::2]) * (1.021 / (FFT / 2))
        _, vocals = istft(spectrum, nperseg=FFT, noverlap=FFT-HOP)
        count = min(step, audio.shape[1] - offset)
        result[:, offset:offset+count] = vocals[:, margin:margin+count]
    if not np.isfinite(result).all() or np.max(np.abs(result)) < 0.0001:
        raise ValueError("没有提取到清晰人声，请关闭原声分离后重试。")
    Path(destination).write_bytes(result.T.astype("<f4").tobytes())
