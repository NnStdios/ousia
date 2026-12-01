# Builds assets/test/test_tone.flac and test_tone_opus.opus: a short decaying
# two-note tone, for the audio tests. Needs ffmpeg with
# libopus. Run with
#   python3 assets/test/test_tone.py

import math
import struct
import subprocess
import tempfile
import wave
from pathlib import Path

FOLDER = Path(__file__).parent
RATE = 48000
SECONDS = 0.4
NOTES_HZ = (660, 880)
LOUDNESS = 0.5
DECAY_PER_SECOND = 6


def sample(index):
    seconds = index / RATE
    note = NOTES_HZ[0 if seconds < SECONDS / 2 else 1]
    envelope = LOUDNESS * math.exp(-DECAY_PER_SECOND * seconds)
    return envelope * math.sin(2 * math.pi * note * seconds)


def main():
    frames = b"".join(
        struct.pack("<h", round(sample(index) * 32767))
        for index in range(round(RATE * SECONDS))
    )
    with tempfile.TemporaryDirectory() as folder:
        source = Path(folder) / "tone.wav"
        with wave.open(str(source), "wb") as file:
            file.setnchannels(1)
            file.setsampwidth(2)
            file.setframerate(RATE)
            file.writeframes(frames)
        convert(source, FOLDER / "test_tone.flac", "-c:a", "flac")
        convert(source, FOLDER / "test_tone_opus.opus", "-c:a", "libopus", "-b:a", "48k")


def convert(source, target, *arguments):
    command = ["ffmpeg", "-y", "-loglevel", "error", "-i", str(source), *arguments]
    subprocess.run([*command, "-map_metadata", "-1", str(target)], check=True)


main()
