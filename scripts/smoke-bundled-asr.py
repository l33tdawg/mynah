"""Run the packaged speech recognizer independently of any running server."""
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time
import wave

contents = Path(sys.argv[1]).resolve() / "Contents"
helper = contents / "MacOS/argmax-cli"
model = "large-v3-v20240930_626MB"
assets = contents / "Resources/WhisperKit" / ("openai_whisper-" + model)
with tempfile.TemporaryDirectory() as tmp:
    with wave.open(tmp + "/warmup.wav", "wb") as silence:
        silence.setparams((1, 2, 16000, 20000, "NONE", "NONE"))
        silence.writeframes(bytes(40000))
    subprocess.run(["say", "-v", "Samantha", "-o", tmp + "/test.aiff",
                    "Please bring the purple umbrella tomorrow morning."], check=True)
    subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1",
                    tmp + "/test.aiff", tmp + "/test.wav"], check=True)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = str(sock.getsockname()[1])
    url = "http://127.0.0.1:" + port
    start = time.monotonic()
    server = subprocess.Popen([
        helper, "serve", "--host", "127.0.0.1", "--port", port, "--language", "en",
        "--skip-special-tokens", "--no-speech-threshold", "0.25", "--chunking-strategy", "none",
        "--audio-encoder-compute-units", "cpuAndGPU", "--text-decoder-compute-units", "cpuAndGPU",
        "--model-path", assets], cwd=tmp, env=dict(os.environ, HF_HOME=tmp,
        HF_HUB_OFFLINE="1", XDG_CACHE_HOME=tmp, TMPDIR=tmp))
    try:
        while server.poll() is None and time.monotonic() - start < 35:
            if subprocess.run(["curl", "-fs", "--max-time", "2", url + "/health"],
                              stdout=subprocess.DEVNULL).returncode == 0:
                break
            time.sleep(.2)
        else:
            raise RuntimeError("Bundled recognizer did not start")
        print("Startup: %.2fs" % (time.monotonic() - start))
        for sample in ("warmup", "test"):
            begin = time.monotonic()
            result = subprocess.check_output([
                "curl", "-fsS", "--max-time", "45", url + "/v1/audio/transcriptions",
                "-F", "file=@" + tmp + "/" + sample + ".wav", "-F", "model=" + model,
                "-F", "language=en", "-F", "response_format=json"])
            transcript = json.loads(result)["text"]
            print("%s %.2fs: %s" % (sample, time.monotonic() - begin, transcript))
            if server.poll() is not None or (sample == "test" and "purple umbrella" not in transcript.lower()):
                raise RuntimeError("Bundled speech recognition failed")
    finally:
        server.terminate()
        try:
            server.wait(timeout=5)
        except subprocess.TimeoutExpired:
            server.kill()
            server.wait()
