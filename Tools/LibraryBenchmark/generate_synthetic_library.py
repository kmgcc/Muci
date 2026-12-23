#!/usr/bin/env python3
"""Generate a deterministic synthetic music folder for library benchmarks.

Each track is a short, distinct MP3 (sine tone, mono, low bitrate) with a
hand-written ID3v2.3 tag: title, artist, album artist, album, track/disc
number, year, genre, synced lyrics (USLT) and an embedded album cover (APIC).
The folder layout is Artist/Album/NN Title.mp3.

The data is shaped to exercise the library rather than the decoder:
multilingual titles for search, Zipf-like artist sizes, featured artists,
compilations, multi-disc albums, singles without album, repeated titles
across artists. Requires ffmpeg on PATH; no Python packages.

    generate_synthetic_library.py --tracks 5000 --out /path/to/Synthetic-5k
"""

from __future__ import annotations

import argparse
import concurrent.futures as futures
import json
import os
import random
import struct
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path

# --- vocabulary ---------------------------------------------------------------

ZH_WORDS = ["夜空", "海边", "晚风", "星光", "旧梦", "雨季", "城市", "回声", "远方", "灯火",
            "春日", "白昼", "月台", "潮汐", "落叶", "微光", "长街", "心跳", "初雪", "黄昏",
            "钟声", "山谷", "河流", "飞鸟", "信号", "镜子", "沙漏", "风筝", "列车", "花园"]
JA_WORDS = ["夏の終わり", "星降る夜", "さよなら", "君の声", "青い空", "桜", "雨上がり", "ひかり",
            "まぼろし", "風の歌", "約束", "夜明け", "ふたり", "記憶", "花火", "遠い日"]
EN_WORDS = ["Midnight", "Echo", "Golden", "Silver", "River", "Highway", "Paper", "Neon",
            "Summer", "Winter", "Glass", "Ocean", "Signal", "Shadow", "Velvet", "Static",
            "Harbor", "Lantern", "Satellite", "Wildfire", "Mirror", "Gravity", "Horizon", "Ember"]
EN_TAILS = ["Dreams", "Lights", "Lines", "Hearts", "Roads", "Waves", "Skies", "Songs",
            "Days", "Nights", "Rain", "Fire", "Memory", "Machine", "Garden", "Season"]
ZH_SURNAMES = ["陈", "林", "周", "王", "张", "李", "黄", "吴", "刘", "许", "孙", "郭"]
ZH_GIVEN = ["一", "子", "安", "宇", "晴", "然", "若", "思", "辰", "珊", "白", "川", "言", "夏"]
JA_NAMES = ["あいみょん風", "ヨルシカ風", "藤原", "佐藤ミク", "高橋", "中村", "Aoi", "Haruka"]
EN_FIRST = ["Luna", "Max", "Ivy", "Noah", "Iris", "Felix", "Nora", "Leo", "Maya", "Owen", "Zoe", "Eli"]
EN_LAST = ["Hart", "Vale", "Stone", "Reed", "Frost", "Lane", "Cole", "Wren", "Moss", "Sky"]
BAND_A = ["The", "Neon", "Paper", "Static", "Velvet", "Glass", "Silver"]
BAND_B = ["Owls", "Tigers", "Signals", "Harbors", "Kites", "Rivers", "Engines", "Ghosts"]
GENRES = ["Pop", "Rock", "Indie", "Electronic", "Jazz", "Classical", "Hip-Hop", "R&B",
          "Folk", "Ambient", "Mandopop", "J-Pop", "Soundtrack", "Metal"]
LYRIC_LINES = ["风吹过安静的街道", "我们在夜里慢慢走", "灯光把影子拉得很长", "你说明天还会再见",
               "Hold on to the light we found", "Every road leads back to you",
               "君の名前を呼んでいる", "遠くで鐘が鳴っている", "雨停了天空更蓝",
               "I can hear the city breathe", "把心事写进旧信封", "Tonight the stars are close"]


@dataclass
class Track:
    index: int
    title: str
    artist: str
    album: str | None
    album_artist: str | None
    track_no: int
    track_total: int
    disc_no: int
    disc_total: int
    year: int
    genre: str
    duration: float
    frequency: float
    lyrics: str | None
    lyrics_lang: str
    cover_key: str | None
    path: Path = field(default=Path())


# --- data model ---------------------------------------------------------------

def make_artist_name(rng: random.Random, used: set[str]) -> tuple[str, str]:
    for _ in range(1000):
        kind = rng.random()
        if kind < 0.35:
            name, lang = rng.choice(ZH_SURNAMES) + rng.choice(ZH_GIVEN) + rng.choice(ZH_GIVEN), "chi"
        elif kind < 0.50:
            name, lang = rng.choice(JA_NAMES) + rng.choice(["", " Trio", "ユニット"]), "jpn"
        elif kind < 0.80:
            name, lang = f"{rng.choice(EN_FIRST)} {rng.choice(EN_LAST)}", "eng"
        else:
            name, lang = f"{rng.choice(BAND_A)} {rng.choice(BAND_B)}", "eng"
        if name not in used:
            used.add(name)
            return name, lang
    name = f"Artist {len(used) + 1}"
    used.add(name)
    return name, "eng"


def make_title(rng: random.Random, lang: str) -> str:
    if lang == "chi":
        return rng.choice(ZH_WORDS) + rng.choice(["", "的" + rng.choice(ZH_WORDS), "之歌", "（Live）", ""])
    if lang == "jpn":
        return rng.choice(JA_WORDS) + rng.choice(["", "に", "と" + rng.choice(JA_WORDS), ""])
    return f"{rng.choice(EN_WORDS)} {rng.choice(EN_TAILS)}" + rng.choice(["", "", " (Remix)", " Pt. II"])


def make_lyrics(rng: random.Random, duration: float) -> str:
    lines = []
    count = rng.randint(24, 48)
    step = duration / count
    for n in range(count):
        t = n * step
        lines.append(f"[{int(t // 60):02d}:{t % 60:05.2f}]{rng.choice(LYRIC_LINES)}")
    return "\n".join(lines)


def build_tracks(total: int, seed: int) -> list[Track]:
    rng = random.Random(seed)
    used_names: set[str] = set()
    artist_count = max(3, total // 35)
    artists = [make_artist_name(rng, used_names) for _ in range(artist_count)]
    # Zipf-like weights: a few artists own most tracks.
    weights = [1.0 / (rank + 1) ** 0.9 for rank in range(artist_count)]

    tracks: list[Track] = []
    while len(tracks) < total:
        artist, lang = rng.choices(artists, weights=weights)[0]
        roll = rng.random()
        remaining = total - len(tracks)
        if roll < 0.08:
            # Single without album tag.
            size, album, album_artist, discs = 1, None, None, 1
        elif roll < 0.14:
            # Compilation: per-track artists, album artist "Various Artists".
            size = min(remaining, rng.randint(12, 20))
            album, album_artist, discs = f"{make_title(rng, lang)} 精选集", "Various Artists", 1
        else:
            size = min(remaining, rng.randint(8, 14))
            album, album_artist = make_title(rng, lang), artist
            discs = 2 if size >= 12 and rng.random() < 0.15 else 1
        year = rng.randint(1975, 2026)
        genre = rng.choice(GENRES)
        cover_key = f"c{len(tracks):06d}" if album else (f"c{len(tracks):06d}" if rng.random() < 0.5 else None)
        per_disc = (size + discs - 1) // discs
        for n in range(size):
            index = len(tracks)
            track_artist = artist
            if album_artist == "Various Artists":
                track_artist = rng.choice(artists)[0]
            elif rng.random() < 0.07:
                other = rng.choice(artists)[0]
                track_artist = f"{artist} feat. {other}" if rng.random() < 0.6 else f"{artist} & {other}"
            duration = round(rng.uniform(5.0, 9.0), 2)
            tracks.append(Track(
                index=index,
                title=make_title(rng, lang),
                artist=track_artist,
                album=album,
                album_artist=album_artist,
                track_no=n % per_disc + 1,
                track_total=per_disc,
                disc_no=n // per_disc + 1,
                disc_total=discs,
                year=year,
                genre=genre,
                duration=duration,
                # Distinct content per track so content-based duplicate checks never collide.
                frequency=round(110.0 + (index * 7.919) % 1700.0 + rng.random(), 3),
                lyrics=make_lyrics(rng, duration) if rng.random() < 0.7 else None,
                lyrics_lang=lang,
                cover_key=cover_key,
            ))
    return tracks


def safe(name: str) -> str:
    cleaned = "".join("_" if c in '/:\\\0' else c for c in name).strip().strip(".")
    return cleaned[:80] or "_"


def assign_paths(tracks: list[Track], root: Path) -> None:
    taken: set[Path] = set()
    for t in tracks:
        folder_artist = t.album_artist or t.artist
        folder_album = t.album or "Singles"
        stem = f"{t.disc_no}-{t.track_no:02d} {t.title}" if t.disc_total > 1 else f"{t.track_no:02d} {t.title}"
        path = root / safe(folder_artist) / safe(folder_album) / f"{safe(stem)}.mp3"
        n = 2
        while path in taken:
            path = path.with_name(f"{safe(stem)} ({n}).mp3")
            n += 1
        taken.add(path)
        t.path = path


# --- ID3v2.3 ------------------------------------------------------------------

def _syncsafe(n: int) -> bytes:
    return bytes([(n >> 21) & 0x7F, (n >> 14) & 0x7F, (n >> 7) & 0x7F, n & 0x7F])


def _frame(frame_id: str, payload: bytes) -> bytes:
    return frame_id.encode("ascii") + struct.pack(">I", len(payload)) + b"\x00\x00" + payload


def _text(frame_id: str, value: str) -> bytes:
    return _frame(frame_id, b"\x01" + value.encode("utf-16"))


def build_id3(t: Track, cover: bytes | None) -> bytes:
    frames = [
        _text("TIT2", t.title),
        _text("TPE1", t.artist),
        _text("TRCK", f"{t.track_no}/{t.track_total}"),
        _text("TYER", str(t.year)),
        _text("TCON", t.genre),
    ]
    if t.album:
        frames.append(_text("TALB", t.album))
    if t.album_artist:
        frames.append(_text("TPE2", t.album_artist))
    if t.disc_total > 1:
        frames.append(_text("TPOS", f"{t.disc_no}/{t.disc_total}"))
    if t.lyrics:
        payload = b"\x01" + t.lyrics_lang.encode("ascii") + "".encode("utf-16") + b"\x00\x00" + t.lyrics.encode("utf-16")
        frames.append(_frame("USLT", payload))
    if cover:
        frames.append(_frame("APIC", b"\x00image/jpeg\x00\x03\x00" + cover))
    body = b"".join(frames)
    return b"ID3\x03\x00\x00" + _syncsafe(len(body)) + body


# --- rendering ----------------------------------------------------------------

def render_cover(key: str, out_dir: Path, rng_seed: int) -> Path:
    rng = random.Random(f"{rng_seed}-{key}")
    c0, c1 = (f"0x{rng.randrange(0x1000000):06x}" for _ in range(2))
    path = out_dir / f"{key}.jpg"
    # Coarse noise upscaled to 480 px: textured like a real cover but ~40 KB.
    graph = (f"gradients=s=24x24:c0={c0}:c1={c1}:x0=0:y0=0:x1=24:y1={rng.randint(4, 24)}:d=1,"
             f"noise=alls=40:allf=u,scale=480:480:flags=bicubic")
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", graph,
                    "-frames:v", "1", "-q:v", "6", str(path)], check=True)
    return path


def render_group(group: list[Track], covers: dict[str, bytes], tmp: Path) -> int:
    """Encode several tracks in one ffmpeg process, then prepend each tag."""
    cmd = ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y"]
    for t in group:
        cmd += ["-f", "lavfi", "-i", f"sine=frequency={t.frequency}:duration={t.duration}:sample_rate=22050"]
    raw_paths = []
    for i, t in enumerate(group):
        raw = tmp / f"{t.index}.mp3"
        raw_paths.append(raw)
        cmd += ["-map", f"{i}:a", "-c:a", "libmp3lame", "-b:a", "32k", "-ac", "1",
                "-write_id3v2", "0", "-write_xing", "1", str(raw)]
    subprocess.run(cmd, check=True)
    for t, raw in zip(group, raw_paths):
        t.path.parent.mkdir(parents=True, exist_ok=True)
        tag = build_id3(t, covers.get(t.cover_key) if t.cover_key else None)
        with open(t.path, "wb") as out:
            out.write(tag)
            out.write(raw.read_bytes())
        raw.unlink()
    return len(group)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--tracks", type=int, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--seed", type=int, default=20261206)
    parser.add_argument("--jobs", type=int, default=os.cpu_count() or 4)
    args = parser.parse_args()

    out: Path = args.out
    if out.exists() and any(out.iterdir()):
        print(f"refusing to write into non-empty {out}", file=sys.stderr)
        return 1
    out.mkdir(parents=True, exist_ok=True)

    tracks = build_tracks(args.tracks, args.seed)
    assign_paths(tracks, out)

    with tempfile.TemporaryDirectory(prefix="synthlib-") as tmp_name:
        tmp = Path(tmp_name)
        keys = sorted({t.cover_key for t in tracks if t.cover_key})
        with futures.ThreadPoolExecutor(args.jobs) as pool:
            cover_paths = list(pool.map(lambda k: render_cover(k, tmp, args.seed), keys))
        covers = {k: p.read_bytes() for k, p in zip(keys, cover_paths)}

        groups = [tracks[i:i + 12] for i in range(0, len(tracks), 12)]
        done = 0
        with futures.ThreadPoolExecutor(args.jobs) as pool:
            for count in pool.map(lambda g: render_group(g, covers, tmp), groups):
                done += count
                if done % 1000 < count:
                    print(f"{done}/{len(tracks)}", flush=True)

    manifest = {
        "seed": args.seed,
        "tracks": len(tracks),
        "albums": len({(t.album_artist, t.album) for t in tracks if t.album}),
        "artists": len({t.artist for t in tracks}),
        "withLyrics": sum(1 for t in tracks if t.lyrics),
        "withCover": sum(1 for t in tracks if t.cover_key),
    }
    (out / "synthetic-library.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=2))
    print(json.dumps(manifest, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
