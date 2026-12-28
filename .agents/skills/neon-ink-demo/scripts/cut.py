# /// script
# dependencies = ["pillow>=10", "imageio-ffmpeg>=0.5"]
# ///
"""Cut stills and screen recordings into a silent picture edit or a scored MP4."""
import argparse
import json
from pathlib import Path
import re
import subprocess
import tempfile

from imageio_ffmpeg import get_ffmpeg_exe
from PIL import Image

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("shots", type=Path)
parser.add_argument("output", type=Path)
parser.add_argument("--music", type=Path, help="WAV, M4A or original trailer with AAC audio")
parser.add_argument("--wide", action="store_true", help="1920x1080 at 60 fps instead of 1440x1080 at 30")
args = parser.parse_args()
width, height, fps = (1920, 1080, 60) if args.wide else (1440, 1080, 30)
shots = json.loads(args.shots.read_text())
ff = [get_ffmpeg_exe(), "-loglevel", "error", "-nostdin"]
if args.output.exists():
    parser.error("Choose a new output path")


def move(image, shot, index, count):
    # Centers and crop width use source pixels. Clamp at edges instead of adding bars.
    w, h = image.size
    start = shot.get("from", [w/2, h/2, min(w, h*width/height)])
    end = shot.get("to", start)
    hold = round(shot.get("hold", 0)*fps)
    settle = round(shot.get("settle", 0)*fps)
    if min(hold, settle) < 0 or hold + settle >= count:
        raise ValueError("Hold and settle must fit inside the shot")
    t = min(1, max(0, (index-hold)/max(1, count-hold-settle-1)))
    ease = t**3 * (10 - 15*t + 6*t*t)
    x, y, size = [a + ease*(b-a) for a, b in zip(start, end, strict=True)]
    if size <= 0:
        raise ValueError("Crop width must be positive")
    size = min(size, w, h*width/height)
    high = min(h, size*height/width)
    left = max(0, min(x-size/2, w-size))
    top = max(0, min(y-high/2, h-high))
    return image.resize((width, height), Image.Resampling.BICUBIC,
                        box=(left, top, min(w, left+size), min(h, top+high)))


def frames(shot, count):
    path = Path(shot["file"])
    if path.suffix.lower() in (".jpg", ".jpeg", ".png", ".webp"):
        with Image.open(path) as source:
            still = source.convert("RGB")
        for _ in range(count):
            yield still
        return
    # Read a fixed-rate PPM stream to preserve the original input dimensions.
    command = ff + ["-ss", str(shot.get("in", 0)), "-i", str(path), "-an",
                    "-vf", f"fps={fps}", "-frames:v", str(count),
                    "-f", "image2pipe", "-vcodec", "ppm", "-"]
    with subprocess.Popen(command, stdout=subprocess.PIPE) as decoder:
        try:
            for _ in range(count):
                if decoder.stdout.readline() != b"P6\n":
                    raise ValueError(f"Clip ended early or failed to decode: {path}")
                w, h = map(int, decoder.stdout.readline().split())
                if decoder.stdout.readline() != b"255\n":
                    raise ValueError("Expected 8-bit video")
                yield Image.frombytes("RGB", (w, h), decoder.stdout.read(w*h*3))
        finally:
            decoder.stdout.close()
    if decoder.returncode:
        raise RuntimeError(f"Could not read {path}")


def audio_options(path):
    # imageio-ffmpeg bundles FFmpeg without ffprobe. Inspect only the mapped
    # output stream and fall back to encoding if its description is unfamiliar.
    probe = subprocess.run(
        [ff[0], "-nostdin", "-hide_banner", "-i", str(path), "-map", "0:a:0",
         "-c:a", "copy", "-t", "0", "-f", "null", "-"],
        stderr=subprocess.PIPE,
    )
    if probe.returncode:
        parser.error(f"Could not read the first audio track in {path}")
    output = probe.stderr.partition(b"Output #0, null,")[2]
    if re.search(rb"Stream #0:0[^\n]*: Audio: aac\b[^\n]* Hz, stereo,", output):
        return ["-c:a", "copy"]
    return ["-c:a", "aac", "-ac", "2", "-b:a", "192k"]


command = ff + ["-n", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{width}x{height}",
                "-r", str(fps), "-i", "-"]
if args.music:
    duration = sum(round(s["seconds"] * fps) for s in shots) / fps
    command += ["-i", str(args.music), "-map", "0:v", "-map", "1:a:0",
                *audio_options(args.music), "-t", str(duration)]
command += ["-c:v", "libx264", "-preset", "fast", "-crf", "16", "-pix_fmt", "yuv420p",
            "-movflags", "+faststart"]
with tempfile.TemporaryDirectory(dir=args.output.parent) as folder:
    movie = Path(folder) / args.output.name
    with subprocess.Popen([*command, str(movie)], stdin=subprocess.PIPE) as encoder:
        with encoder.stdin:
            for shot in shots:
                count = round(shot["seconds"]*fps)
                if count < 1:
                    raise ValueError("Each shot needs at least one frame")
                for i, frame in enumerate(frames(shot, count)):
                    encoder.stdin.write(move(frame, shot, i, count).tobytes())
    if encoder.returncode:
        raise SystemExit(encoder.returncode)
    # Publish only a finished edit, without replacing a concurrent export.
    args.output.hardlink_to(movie)
