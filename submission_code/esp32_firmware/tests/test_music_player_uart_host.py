import os
import pathlib
import json
import shutil
import subprocess


ROOT = pathlib.Path(__file__).resolve().parents[1]


def resolve_gcc() -> pathlib.Path:
    """HOST_GCC/GCC may point at gcc.exe; otherwise use the first gcc on PATH."""
    for name in ("HOST_GCC", "GCC"):
        value = os.environ.get(name)
        if not value:
            continue
        candidate = pathlib.Path(value)
        if candidate.is_file():
            return candidate
        located = shutil.which(value)
        if located:
            return pathlib.Path(located)
        raise SystemExit(f"{name} points to '{value}', but no gcc executable was found there")
    located = shutil.which("gcc")
    if not located:
        raise SystemExit("gcc not found: set HOST_GCC to the MinGW gcc.exe or add gcc to PATH")
    return pathlib.Path(located)


GCC = resolve_gcc()
BUILD = ROOT / "build" / "host-tests"
EXE = BUILD / "music_player_uart_host.exe"
VECTOR_HEADER = BUILD / "resource_prepare_v2_vectors_generated.h"


def main() -> None:
    if not GCC.is_file():
        raise FileNotFoundError(f"MinGW GCC not found: {GCC}")
    BUILD.mkdir(parents=True, exist_ok=True)
    project_root = ROOT.parent  # 工程包根，与 esp32_firmware 同级，包含 audio_library
    vectors = json.loads((project_root / "audio_library" / "protocol" / "resource_prepare_v2_vectors.json").read_text(encoding="utf-8"))["vectors"]
    rows = []
    for vector in vectors:
        octets = [int(part, 16) for part in vector["hex"].split()]
        rows.append("    {\"%s\",%d,%d,{%s}}," % (
            vector["name"], 1 if vector["direction"] == "response" else 0,
            len(octets), ",".join(f"0x{value:02x}" for value in octets)))
    VECTOR_HEADER.write_text(
        "#ifndef RESOURCE_PREPARE_V2_VECTORS_GENERATED_H\n"
        "#define RESOURCE_PREPARE_V2_VECTORS_GENERATED_H\n"
        "typedef struct { const char *name; unsigned response; size_t length; uint8_t bytes[240]; } test_resource_vector_t;\n"
        "static const test_resource_vector_t test_resource_vectors[] = {\n" + "\n".join(rows) +
        "\n};\n#endif\n", encoding="ascii")
    command = [str(GCC), "-std=c11", "-O2", "-ffunction-sections",
               "-fdata-sections", "-I", str(ROOT / "tests" / "stubs"),
               "-I", str(ROOT / "main"), "-I", str(BUILD),
               str(ROOT / "tests" / "test_music_player_uart_host.c"),
               "-Wl,--gc-sections", "-o", str(EXE)]
    subprocess.run(command, check=True)
    os.add_dll_directory(str(GCC.parent))
    subprocess.run([str(EXE)], check=True)


if __name__ == "__main__":
    main()
