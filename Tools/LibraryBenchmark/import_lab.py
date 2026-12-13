#!/usr/bin/env python3
"""Test material for importing into v2 libraries in Muci Dev.

    import_lab.py setup              songs of every kind and two empty v2 libraries (in place, managed)
    import_lab.py open ref|managed|<name>
                                     make one the active library (quit Muci Dev first)

Everything lives in library-v2-bench/import-lab. `setup` rebuilds it, so songs
and libraries start clean; the other test libraries stay registered.
"""
import json, os, shutil, struct, subprocess, sys, wave, base64, math, array
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
BENCH = Path(os.environ.get("BENCH_ROOT", str(ROOT.parent / "library-v2-bench")))
LAB = BENCH / "import-lab"
REGISTRY = Path.home() / "Library/Application Support/kmgccc.player.dev/LibraryRegistry-v2.json"
LIBRARIES = {"ref": ("Import 原位", "referenced"), "managed": ("Import 收集", "managed")}


def tone(path: Path, seconds: float, hz: float) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    rate = 44_100
    samples = array.array("h", (int(6000 * math.sin(2 * math.pi * hz * i / rate)) for i in range(int(rate * seconds))))
    with wave.open(str(path), "wb") as out:
        out.setnchannels(1); out.setsampwidth(2); out.setframerate(rate)
        out.writeframes(samples.tobytes())


def ffmpeg(*args: str) -> None:
    subprocess.run(["ffmpeg", "-y", "-loglevel", "error", *args], check=True)


def ecb(data: bytes, key: bytes) -> bytes:
    return subprocess.run(["openssl", "enc", "-aes-128-ecb", "-K", key.hex()], input=data, capture_output=True, check=True).stdout


def ncm(path: Path, audio: bytes, title: str, artists: list, album: str) -> None:
    """A file NCMConverter decrypts back to `audio`."""
    core, modify = b"hzHRAmso5kInbaxW", b"#14ljk_!\\]&0U<'("
    key = b"import-lab-key"
    meta = {"musicName": title, "artist": [[a] for a in artists], "album": album, "albumPic": "",
            "format": "flac", "bitrate": 900000, "duration": 20000}
    sealed_key = bytes(b ^ 0x64 for b in ecb(b"neteasecloudmusic" + key, core))
    body = b"163 key(Don't modify):" + base64.b64encode(ecb(b"music:" + json.dumps(meta).encode(), modify))
    sealed_meta = bytes(b ^ 0x63 for b in body)
    box, last = list(range(256)), 0
    for i in range(256):
        last = (box[i] + last + key[i % len(key)]) & 0xFF
        box[i], box[last] = box[last], box[i]
    stream = bytes(box[(box[j] + box[(box[j] + j) & 0xFF]) & 0xFF] for j in ((i + 1) & 0xFF for i in range(256)))
    mask = (stream * (len(audio) // 256 + 1))[:len(audio)]
    sealed = (int.from_bytes(audio, "little") ^ int.from_bytes(mask, "little")).to_bytes(len(audio), "little")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b"CTENFDAM" + b"\0\0" + struct.pack("<I", len(sealed_key)) + sealed_key
                     + struct.pack("<I", len(sealed_meta)) + sealed_meta + b"\0" * 13 + sealed)


def cue(path: Path, audio: str, album: str, artist: str, titles: list, step: int = 10) -> None:
    lines = [f'PERFORMER "{artist}"', f'TITLE "{album}"', f'FILE "{audio}" WAVE']
    for n, title in enumerate(titles):
        lines += [f"  TRACK {n + 1:02} AUDIO", f'    TITLE "{title}"', f"    INDEX 01 {n * step // 60:02}:{n * step % 60:02}:00"]
    path.write_text("\n".join(lines) + "\n")


def songs(music: Path) -> None:
    source = BENCH / "sources/s500"
    # 1: an ordinary tagged folder, two albums.
    shutil.copytree(source / "Owen Hart", music / "1 普通文件夹/Owen Hart")
    # 2: single files: tagged, untagged with "artist - title", a broken one.
    single = music / "2 单个文件"
    single.mkdir(parents=True)
    shutil.copy(next((source / "Aoi/桜").glob("05*.mp3")), single)
    tone(single / "阿木 - 夜航.wav", 20, 330)
    (single / "坏文件.mp3").write_bytes(b"this is not audio" * 400)
    # 3: one long file with a CUE sheet.
    disc = music / "3 CUE 整轨"
    tone(disc / "live.wav", 40, 220)
    cue(disc / "live.cue", "live.wav", "现场录音", "海岸乐队", ["开场", "潮汐", "灯塔", "返航"])
    # 4: two sheets for one file ask which to use.
    two = music / "4 两份 CUE"
    tone(two / "mix.wav", 30, 262)
    cue(two / "mix.cue", "mix.wav", "混音 A", "海岸乐队", ["A1", "A2", "A3"])
    cue(two / "mix-alt.cue", "mix.wav", "混音 B", "海岸乐队", ["B1", "B2"], step=15)
    # 5: imported whole first; the sheet waits beside it to be moved in later.
    later = music / "5 后加 CUE"
    tone(later / "whole.wav", 30, 294)
    cue(LAB / "whole.cue（测试时移进 5 后加 CUE）", "whole.wav", "补上的曲目", "海岸乐队", ["上半", "下半"], step=15)
    # 6: NCM.
    flac = LAB / "plain.flac"
    wav = LAB / "plain.wav"
    tone(wav, 20, 392)
    ffmpeg("-i", str(wav), str(flac))
    ncm(music / "6 NCM/night.ncm", flac.read_bytes(), "夜行", ["安", "博"], "旅途")
    flac.unlink(); wav.unlink()
    # 7: a video with sound.
    video = music / "7 视频"
    video.mkdir(parents=True)
    ffmpeg("-f", "lavfi", "-i", "color=c=teal:s=640x640:r=24:d=12", "-f", "lavfi", "-i", "sine=frequency=440:duration=12",
           "-shortest", "-pix_fmt", "yuv420p", "-c:a", "aac", "-metadata", "title=水面", "-metadata", "artist=安", str(video / "水面.mp4"))
    # 8: the same song as in 1 under another name and place, byte for byte.
    copy = music / "8 重复文件"
    copy.mkdir(parents=True)
    shutil.copy(next((source / "Owen Hart").rglob("01 *.mp3")), copy / "同一首歌.mp3")
    # 9: nested folders, one to exclude.
    nested = music / "9 多层文件夹"
    tone(nested / "留下/a.wav", 8, 500); tone(nested / "排除我/b.wav", 8, 520); tone(nested / "排除我/更深/c.wav", 8, 540)
    # 10: enough songs to watch progress and cancel.
    for name in ["李宇若", "藤原 Trio", "Aoi", "Paper Tigers"]:
        shutil.copytree(source / name, music / "10 较多歌曲" / name)


def setup() -> None:
    if LAB.exists(): shutil.rmtree(LAB)
    LAB.mkdir(parents=True)
    songs(LAB / "Music")
    package = ROOT / "Dependencies/MuciLibraryStore"
    subprocess.run(["swift", "build", "--product", "muci-library"], cwd=package, check=True, capture_output=True)
    tool = package / ".build/debug/muci-library"
    registry = json.loads(REGISTRY.read_text())
    registry["entries"] = [e for e in registry["entries"] if not e["path"].startswith(str(LAB))]
    for name, mode in LIBRARIES.values():
        path = LAB / "Libraries" / name
        out = subprocess.run([str(tool), "create", str(path), name, mode], check=True, capture_output=True, text=True).stdout
        library, instance = out.split()
        registry["entries"].append({"displayName": name, "format": "v2", "id": library, "instanceID": instance, "path": str(path)})
    save(registry)
    print(LAB)


def activate(name: str) -> None:
    name = LIBRARIES.get(name, (name,))[0]
    registry = json.loads(REGISTRY.read_text())
    entry = next((e for e in registry["entries"] if e["displayName"] == name), None)
    if entry is None: raise SystemExit(f"{name} is not one of {[e['displayName'] for e in registry['entries']]}")
    registry["activeLibraryID"] = entry["id"]
    save(registry)
    print(entry["path"])


def save(registry: dict) -> None:
    if "Muci Dev.app/Contents/MacOS" in subprocess.run(["ps", "-axo", "command="], capture_output=True, text=True).stdout:
        raise SystemExit("quit Muci Dev first")
    temporary = REGISTRY.with_suffix(".json.lab-tmp")
    temporary.write_text(json.dumps(registry, ensure_ascii=False, indent=2, sort_keys=True))
    os.replace(temporary, REGISTRY)


if __name__ == "__main__":
    match sys.argv[1:]:
        case ["setup"]: setup()
        case ["open", name]: activate(name)
        case _: raise SystemExit(__doc__)
