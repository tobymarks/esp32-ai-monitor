"""Exercise skin switches with real LVGL screens and fixed usage data."""
from hashlib import sha256
from pathlib import Path
import subprocess
import sys
import tempfile


def verify(renderer, directory):
    output = Path(directory) / "screen.ppm"
    skins = ["classic", "neon-coast", "office-98"]
    examples = ["chatgpt", "claude", "claude-full", "notice", "clock", "standby", "plugin"]
    for width, height in [(240, 320), (320, 240), (480, 480)]:
        for theme in ["0", "1"]:
            for example in examples:
                args = [renderer, str(width), str(height), example, theme, str(output)]

                def render(*sequence):
                    subprocess.run([*args, *sequence], check=True, timeout=15)
                    header = f"P6\n{width} {height}\n255\n".encode()
                    data = output.read_bytes()
                    assert data.startswith(header) and len(data) == len(header) + 3 * width * height
                    return sha256(data).digest()

                frames = {skin: render(skin) for skin in skins}
                # Plugins own the whole screen, including their palette.
                expected = 1 if example == "plugin" else len(skins)
                assert len(set(frames.values())) == expected, (width, height, theme, example)
                # Exercise full cycles (including recreation of clock overlays)
                # without receiving another frame from the simulated companion.
                for i, skin in enumerate(skins):
                    path = skins[i + 1:] + skins[:i + 1]
                    assert render(*path) == frames[skin], (width, height, theme, example, path)
        print(f"{width}×{height}: skin changes and data restoration passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        verify(sys.argv[1], directory)
