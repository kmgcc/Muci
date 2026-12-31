#!/usr/bin/env python3
"""Makes the files the audio baseline decodes, from fixed synthetic audio.

usage: make_input.py FOLDER [SONG ...]

Encoders differ between versions, so make the files once and keep them: both
sides of a comparison must read the same ones. SONG files, ten seconds of
each, go through the effects as well; they stay on this machine.
"""
import array
import hashlib
import json
import math
import random
import struct
import subprocess
import sys
import wave
from pathlib import Path

RATE, SECONDS = 44_100, 8


def tone(time, channel):
    sweep = math.sin(2 * math.pi * (40 * time + 60 * (channel + 1) * time * time))
    return 0.3 * sweep + 0.2 * math.sin(2 * math.pi * (330 + 110 * channel) * time)


def write_wav(path):
    noise = random.Random(7)
    samples = array.array("h")
    for frame in range(RATE * SECONDS):
        for channel in range(2):
            samples.append(round((tone(frame / RATE, channel) + noise.uniform(-0.05, 0.05)) * 32767))
    with wave.open(str(path), "wb") as file:
        file.setnchannels(2)
        file.setsampwidth(2)
        file.setframerate(RATE)
        file.writeframes(samples.tobytes())


def write_dsf(path, seconds=2):
    """DSD64, two channels, by a second-order one-bit modulator."""
    rate, block = 2_822_400, 4096
    count = rate * seconds
    channels = []
    for channel in range(2):
        bits, first, second, last = bytearray(count // 8), 0.0, 0.0, 1.0
        for index in range(count):
            first += tone(index / rate, channel) * 0.8 - last
            second += first - last
            last = 1.0 if second >= 0 else -1.0
            if last > 0:
                bits[index >> 3] |= 1 << (index & 7)
        bits += bytes(-len(bits) % block)
        channels.append(bits)
    data = b"".join(side[start:start + block] for start in range(0, len(channels[0]), block) for side in channels)
    layout = struct.pack("<4sQIIIIIIQII", b"fmt ", 52, 1, 0, 2, 2, rate, 1, count, block, 0)
    body = layout + struct.pack("<4sQ", b"data", 12 + len(data)) + data
    path.write_bytes(struct.pack("<4sQQQ", b"DSD ", 28, 28 + len(body), 0) + body)


def ffmpeg(*arguments):
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", *map(str, arguments)], check=True)


def main():
    root = Path(sys.argv[1])
    decode, music = root / "decode", root / "music"
    if decode.exists():
        sys.exit(f"{decode} already exists")
    decode.mkdir(parents=True)
    music.mkdir()
    source = decode / "pcm16.wav"
    write_wav(source)
    for name, options in {
        "mp3.mp3": ["-c:a", "libmp3lame", "-b:a", "192k"],
        "aac.m4a": ["-c:a", "aac", "-b:a", "192k"],
        "flac.flac": ["-c:a", "flac"],
        "flac24-96k.flac": ["-c:a", "flac", "-ar", "96000", "-sample_fmt", "s32", "-bits_per_raw_sample", "24"],
        "alac.m4a": ["-c:a", "alac"],
        "opus.opus": ["-c:a", "libopus", "-ar", "48000", "-b:a", "128k"],
        "wavpack.wv": ["-c:a", "wavpack"],
        "mono.wav": ["-ac", "1"],
    }.items():
        ffmpeg("-i", source, *options, decode / name)
    write_dsf(decode / "dsd64.dsf")
    for number, song in enumerate(sys.argv[2:], 1):
        ffmpeg("-ss", 60, "-t", 10, "-i", song, "-map", "0:a:0", "-map_metadata", -1, "-c:a", "pcm_s24le", music / f"song{number}.wav")
    checksums = {str(file.relative_to(root)): hashlib.sha256(file.read_bytes()).hexdigest()
                 for file in sorted(root.rglob("*")) if file.is_file()}
    (root / "checksums.json").write_text(json.dumps(checksums, indent=2) + "\n")


main()
