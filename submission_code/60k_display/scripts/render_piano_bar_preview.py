"""Run the RTL shader test and render its sampled bar pixels as a PNG."""
import csv
from pathlib import Path
import shutil
import subprocess
import tempfile

from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
TOOLS = Path(r"D:\modelsim\win64")
SOURCES = [
    "src/hdmi_spectrum/spectrum/piano_map_rom.v",
    "src/hdmi_spectrum/spectrum/piano_bar_rom.v",
    "src/hdmi_spectrum/spectrum/status_panel.v",
    "src/hdmi_spectrum/spectrum/spectrum_render.v",
    "sim/tb_piano_bar_shader.sv",
]


def run(tool, *args, cwd):
    result = subprocess.run(
        [str(TOOLS / f"{tool}.exe"), *map(str, args)], cwd=cwd,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )
    if result.returncode:
        raise RuntimeError(f"{tool} failed:\n{result.stdout}")
    return result.stdout


def key_centers():
    words = [int(line, 16) for line in (ROOT / "piano_map.mem").read_text().splitlines() if line.strip()]
    centers = []
    black_notes = {1, 3, 6, 8, 10}
    for note in range(21, 109):
        if note % 12 in black_notes:
            xs = [x for x, word in enumerate(words[:1280]) if (word & 127) == note and (word & 128)]
        else:
            xs = [x for x, word in enumerate(words[:1280]) if ((word >> 9) & 127) == note]
        if not xs:
            raise ValueError(f"missing real piano geometry for note {note}")
        centers.append((xs[0] + xs[-1]) // 2)
    return centers


def main():
    with tempfile.TemporaryDirectory(prefix="piano_bar_shader_") as temp:
        scratch = Path(temp)
        shutil.copy2(TOOLS.parent / "modelsim.ini", scratch / "modelsim.ini")
        for name in ("piano_map.mem", "piano_bar_map.mem"):
            shutil.copy2(ROOT / name, scratch / name)
        run("vlib", "work", cwd=scratch)
        run("vmap", "work", "work", cwd=scratch)
        run("vlog", "-work", "work", "-sv",
            *(ROOT / name for name in SOURCES), cwd=scratch)
        output = run("vsim", "-c", "-quiet", "-lib", "work",
                     "tb_piano_bar_shader", "-do", "run -all; quit -f", cwd=scratch)
        marker = "TB_PIANO_BAR_SHADER_PASS notes=88 rows=570 samples=501600"
        if marker not in output:
            raise RuntimeError(f"shader TB did not pass:\n{output}")

        image = Image.new("RGB", (1280, 570), (11, 16, 25))
        image.paste((38, 54, 75), (0, 0, 1280, 1))
        centers = key_centers()
        with (scratch / "piano_bar_shader.csv").open(newline="") as f:
            for note, row, pos, color in csv.reader(f):
                x = centers[int(note)] - 5 + int(pos)
                y = int(row)
                rgb = tuple(int(color[i:i + 2], 16) for i in (0, 2, 4))
                image.putpixel((x, y), rgb)
        for y in range(570):
            image.putpixel((0, y), (38, 54, 75))
            image.putpixel((1279, y), (38, 54, 75))
        output_path = ROOT / "build/piano_bar_shader_preview.png"
        output_path.parent.mkdir(parents=True, exist_ok=True)
        image.save(output_path)
        print(f"{marker}; renderer pixels written to {output_path}")


if __name__ == "__main__":
    main()
