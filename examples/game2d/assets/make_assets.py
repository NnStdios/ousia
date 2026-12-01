# Builds this folder's images and sounds. Needs ffmpeg. Run with
#   python3 assets/make_assets.py

import math
import random
import struct
import subprocess
import tempfile
import wave
import zlib
from pathlib import Path

FOLDER = Path(__file__).parent
CELL = 16
RATE = 48000

CLEAR = (0, 0, 0, 0)


class Image:
    def __init__(self, width, height):
        self.width = width
        self.height = height
        self.pixels = [CLEAR] * (width * height)

    def set(self, x, y, color):
        if 0 <= x < self.width and 0 <= y < self.height:
            self.pixels[y * self.width + x] = color if len(color) == 4 else (*color, 255)

    def paste(self, other, left, top):
        for y in range(other.height):
            for x in range(other.width):
                self.set(left + x, top + y, other.pixels[y * other.width + x])

    def save(self, name):
        rows = b"".join(
            b"\0" + b"".join(bytes(p) for p in self.pixels[y * self.width : (y + 1) * self.width])
            for y in range(self.height)
        )

        def chunk(kind, data):
            return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

        header = struct.pack(">IIBBBBB", self.width, self.height, 8, 6, 0, 0, 0)
        png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(rows, 9)) + chunk(b"IEND", b"")
        (FOLDER / name).write_bytes(png)


def speckled(seed, colors, weights):
    rng = random.Random(seed)
    image = Image(CELL, CELL)
    for y in range(CELL):
        for x in range(CELL):
            image.set(x, y, rng.choices(colors, weights)[0])
    return image


def grass(seed):
    image = speckled(seed, [(64, 112, 62), (56, 100, 58), (74, 124, 66)], [8, 3, 2])
    rng = random.Random(seed + 100)
    for _ in range(4):
        x, y = rng.randrange(CELL), rng.randrange(1, CELL)
        image.set(x, y, (92, 146, 78))
        image.set(x, y - 1, (110, 164, 88))
    return image


def flowers(seed):
    image = grass(seed)
    rng = random.Random(seed + 200)
    for color in [(226, 188, 220), (240, 222, 150), (190, 200, 240)]:
        x, y = rng.randrange(2, CELL - 2), rng.randrange(2, CELL - 2)
        for dx, dy in [(1, 0), (-1, 0), (0, 1), (0, -1)]:
            image.set(x + dx, y + dy, color)
        image.set(x, y, (250, 236, 120))
    return image


def path(seed):
    image = speckled(seed, [(140, 126, 106), (128, 114, 98), (152, 138, 116)], [8, 3, 2])
    for x, y in [(3, 4), (4, 4), (11, 10), (12, 10), (7, 13)]:
        image.set(x, y, (110, 98, 86))
    return image


def hedge():
    rng = random.Random(7)
    image = Image(CELL, CELL)
    for y in range(CELL):
        for x in range(CELL):
            light = math.sin(x * 1.3 + 2 * math.sin(y * 0.9)) + math.sin(y * 1.1) + rng.uniform(-0.6, 0.6)
            base = (30, 66, 46) if light > 0.4 else (22, 52, 40) if light > -0.8 else (16, 40, 34)
            image.set(x, y, base)
    for x in range(CELL):
        image.set(x, 0, (44, 86, 54))
        image.set(x, CELL - 1, (10, 28, 26))
    return image


def ellipse(image, cx, cy, rx, ry, color):
    for y in range(CELL):
        for x in range(CELL):
            if ((x + 0.5 - cx) / rx) ** 2 + ((y + 0.5 - cy) / ry) ** 2 <= 1:
                image.set(x, y, color)


# Flies towards +X, so a rotation of 0 faces right.
def moth(spread):
    image = Image(CELL, CELL)
    for side in (-1, 1):
        ellipse(image, 7, 8 + side * spread, 3.6, spread * 0.9 + 0.6, (214, 190, 160))
        ellipse(image, 4.6, 8 + side * spread * 0.8, 2.4, spread * 0.6 + 0.5, (176, 148, 126))
        ellipse(image, 7.5, 8 + side * spread, 1.1, 1.1, (110, 80, 90))
    ellipse(image, 8, 8, 4.2, 1.3, (92, 76, 72))
    ellipse(image, 12, 8, 1.4, 1.4, (120, 100, 88))
    for side in (-1, 1):
        image.set(13, 7 if side < 0 else 8, (240, 230, 190))
        image.set(14, 8 + side * 2 - (side > 0), (150, 130, 110))
    return image


def ember(phase):
    image = Image(CELL, CELL)
    size = 3.4 + 0.5 * math.sin(phase * math.tau)
    ellipse(image, 8, 8, size, size, (232, 104, 40))
    ellipse(image, 8, 8 - 0.4, size * 0.7, size * 0.7, (250, 178, 72))
    ellipse(image, 8, 8 - 0.6, size * 0.35, size * 0.35, (255, 246, 200))
    for i in range(3):
        angle = (phase + i / 3) * math.tau
        image.set(int(8 + 5.5 * math.cos(angle)), int(8 + 5.5 * math.sin(angle)), (255, 190, 90))
    return image


def drop(phase):
    image = Image(CELL, CELL)
    stretch = 1 + 0.12 * math.sin(phase * math.tau)
    ellipse(image, 8, 8, 5 * stretch, 5 / stretch, (58, 98, 170))
    ellipse(image, 8, 8, 4 * stretch, 4 / stretch, (88, 138, 208))
    ellipse(image, 6.5, 6.5, 1.4, 1.4, (214, 234, 255))
    return image


def save_atlas():
    rows = [
        [grass(1), grass(2), flowers(3), path(4), hedge()],
        [moth(s) for s in (4.0, 3.4, 2.2, 3.0)],
        [ember(i / 4) for i in range(4)],
        [drop(i / 4) for i in range(4)],
    ]
    atlas = Image(CELL * 8, CELL * 4)
    for row, cells in enumerate(rows):
        for column, cell in enumerate(cells):
            atlas.paste(cell, column * CELL, row * CELL)
    atlas.save("garden.png")


def save_glow():
    size = 64
    image = Image(size, size)
    for y in range(size):
        for x in range(size):
            distance = math.hypot(x + 0.5 - size / 2, y + 0.5 - size / 2) / (size / 2)
            image.set(x, y, (255, 255, 255, round(255 * max(0, 1 - distance) ** 3)))
    image.save("glow.png")


def save_sound(name, seconds, sample):
    count = int(RATE * seconds)
    frames = b"".join(struct.pack("<h", round(max(-1, min(1, sample(i / RATE))) * 32767)) for i in range(count))
    with tempfile.TemporaryDirectory() as folder:
        source = Path(folder) / "sound.wav"
        with wave.open(str(source), "wb") as file:
            file.setnchannels(1)
            file.setsampwidth(2)
            file.setframerate(RATE)
            file.writeframes(frames)
        subprocess.run(["ffmpeg", "-y", "-loglevel", "error", "-i", str(source), str(FOLDER / name)], check=True)


def bell(hz, seconds, decay):
    return math.exp(-decay * seconds) * (math.sin(math.tau * hz * seconds) + 0.35 * math.sin(math.tau * hz * 2.01 * seconds))


def collect(seconds):
    return 0.25 * (bell(660, seconds, 9) + (bell(990, seconds - 0.06, 9) if seconds > 0.06 else 0))


def splash(seconds):
    pitch = 420 * math.exp(-5 * seconds)
    return 0.4 * math.exp(-9 * seconds) * math.sin(math.tau * pitch * seconds) + 0.08 * math.exp(-20 * seconds) * random.uniform(-1, 1)


def win(seconds):
    notes = [(0, 523), (0.14, 659), (0.28, 784), (0.42, 1047)]
    return 0.2 * sum(bell(hz, seconds - start, 3.5) for start, hz in notes if seconds >= start)


def main():
    random.seed(1)
    save_atlas()
    save_glow()
    save_sound("collect.flac", 0.5, collect)
    save_sound("splash.flac", 0.5, splash)
    save_sound("win.flac", 1.8, win)


main()
