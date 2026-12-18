#!/usr/bin/env python3
"""
Tiny text-to-speech server for the ComputerCraft AO3 reader (ao3.lua).

POST /tts   body = plain text  ->  DFPWM audio (48 kHz mono) for the CC:Tweaked Speaker
GET  /health

Needs: python3, ffmpeg (with the dfpwm encoder, ffmpeg >= 5.1) and ONE speech engine:
  * piper      set PIPER_MODEL=/path/to/voice.onnx          (best quality, offline)
  * espeak-ng  installed and on PATH                         (robotic but zero setup)
  * anything   set TTS_CMD='your-tts --stdin --wav-to-stdout' (reads text on stdin, writes WAV to stdout)

Env: TTS_HOST (0.0.0.0)  TTS_PORT (8808)  TTS_TOKEN (optional shared secret, send as X-Token)
     ESPEAK_VOICE (en-us)  ESPEAK_SPEED (160)
"""
import hashlib
import os
import shlex
import shutil
import subprocess
import tempfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOST = os.environ.get("TTS_HOST", "0.0.0.0")
PORT = int(os.environ.get("PORT") or os.environ.get("TTS_PORT", "8808"))
TOKEN = os.environ.get("TTS_TOKEN", "")
MAX_CHARS = 1500
CACHE_DIR = os.path.join(tempfile.gettempdir(), "cc_tts_cache")
os.makedirs(CACHE_DIR, exist_ok=True)


def pick_engine():
    if os.environ.get("TTS_CMD"):
        return "cmd"
    if os.environ.get("PIPER_MODEL") and shutil.which("piper"):
        return "piper"
    if shutil.which("espeak-ng"):
        return "espeak-ng"
    if shutil.which("espeak"):
        return "espeak"
    return None


ENGINE = pick_engine()


def synth_wav(text: str) -> bytes:
    data = text.encode("utf-8")
    if ENGINE == "cmd":
        return subprocess.run(shlex.split(os.environ["TTS_CMD"]), input=data,
                              capture_output=True, check=True, timeout=60).stdout
    if ENGINE == "piper":
        with tempfile.TemporaryDirectory() as d:
            out = os.path.join(d, "out.wav")
            subprocess.run(["piper", "--model", os.environ["PIPER_MODEL"], "--output_file", out],
                           input=data, capture_output=True, check=True, timeout=60)
            with open(out, "rb") as f:
                return f.read()
    exe = "espeak-ng" if ENGINE == "espeak-ng" else "espeak"
    return subprocess.run(
        [exe, "--stdout", "-v", os.environ.get("ESPEAK_VOICE", "en-us"),
         "-s", os.environ.get("ESPEAK_SPEED", "160"), "--stdin"],
        input=data, capture_output=True, check=True, timeout=60).stdout


def wav_to_dfpwm(wav: bytes) -> bytes:
    return subprocess.run(
        ["ffmpeg", "-loglevel", "error", "-i", "pipe:0", "-ac", "1", "-ar", "48000", "-f", "dfpwm", "pipe:1"],
        input=wav, capture_output=True, check=True, timeout=60).stdout


def speak(text: str) -> bytes:
    key = hashlib.sha1(f"{ENGINE}|{os.environ.get('PIPER_MODEL', '')}|{text}".encode()).hexdigest()
    path = os.path.join(CACHE_DIR, key + ".dfpwm")
    if os.path.exists(path):
        with open(path, "rb") as f:
            return f.read()
    audio = wav_to_dfpwm(synth_wav(text))
    with open(path, "wb") as f:
        f.write(audio)
    return audio


class Handler(BaseHTTPRequestHandler):
    def _send(self, code, body=b"", ctype="text/plain"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/health"):
            self._send(200, f"ok engine={ENGINE}\n".encode())
        else:
            self._send(404, b"not found\n")

    def do_POST(self):
        if not self.path.startswith("/tts"):
            return self._send(404, b"not found\n")
        if TOKEN and self.headers.get("X-Token") != TOKEN:
            return self._send(403, b"bad token\n")
        length = int(self.headers.get("Content-Length") or 0)
        text = self.rfile.read(min(length, 20000)).decode("utf-8", "replace").strip()[:MAX_CHARS]
        if not text:
            return self._send(400, b"empty text\n")
        try:
            self._send(200, speak(text), "application/octet-stream")
        except Exception as e:  # noqa: BLE001
            print("TTS error:", e)
            self._send(500, f"tts failed: {e}\n".encode())

    def log_message(self, fmt, *args):
        print("%s - %s" % (self.address_string(), fmt % args))


if __name__ == "__main__":
    if not ENGINE:
        raise SystemExit("No speech engine found. Install espeak-ng, or set PIPER_MODEL / TTS_CMD.")
    if not shutil.which("ffmpeg"):
        raise SystemExit("ffmpeg not found (needed to make DFPWM audio).")
    print(f"AO3 TTS server on {HOST}:{PORT} using {ENGINE}"
          + (" (token required)" if TOKEN else ""))
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()
