#!/usr/bin/env python3
"""Makes the app icon and the extension icons from App/Icon/logo.png. Needs Pillow and macOS."""
import subprocess, tempfile
from pathlib import Path
from PIL import Image, ImageChops, ImageDraw

root = Path(__file__).resolve().parent.parent
logo = Image.open(root / "App/Icon/logo.png").convert("RGBA")
# The artwork is a little wider than tall: take the centred square inside its border.
cx, cy, half = 627, 623, 482
art = logo.crop((cx - half, cy - half, cx + half, cy + half))

def tile(size, content):
    """The artwork with clean rounded corners, `content` pixels wide on a transparent canvas."""
    k = 4
    mask = Image.new("L", (content * k, content * k), 0)
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, content * k - 1, content * k - 1), radius=content * k * 0.2245, fill=255)
    image = art.resize((content, content), Image.LANCZOS)
    image.putalpha(ImageChops.multiply(image.getchannel("A"), mask.resize((content, content), Image.LANCZOS)))
    canvas = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    canvas.alpha_composite(image, ((size - content) // 2, (size - content) // 2))
    return canvas

with tempfile.TemporaryDirectory() as folder:
    iconset = Path(folder) / "AppIcon.iconset"
    iconset.mkdir()
    for points in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            size = points * scale
            # Apple's grid: 824 of 1024.
            suffix = "@2x" if scale == 2 else ""
            tile(size, round(size * 824 / 1024 / 2) * 2).save(iconset / f"icon_{points}x{points}{suffix}.png")
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", root / "App/Icon/AppIcon.icns"], check=True)
for size, content in ((16, 16), (32, 30), (48, 44), (128, 116)):
    tile(size, content).save(root / f"Extension/icons/{size}.png", optimize=True)
