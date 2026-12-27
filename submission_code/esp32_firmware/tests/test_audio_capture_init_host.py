import os
import pathlib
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
EXE = BUILD / "audio_capture_init_host.exe"


def main() -> None:
    if not GCC.is_file():
        raise FileNotFoundError(f"MinGW GCC not found: {GCC}")
    BUILD.mkdir(parents=True, exist_ok=True)
    command = [str(GCC), "-std=c11", "-O2", "-ffunction-sections",
               "-fdata-sections", "-I", str(ROOT / "tests" / "stubs"),
               "-I", str(ROOT / "main"),
               str(ROOT / "tests" / "test_audio_capture_init_host.c"),
               "-Wl,--gc-sections", "-o", str(EXE)]
    subprocess.run(command, check=True)
    os.add_dll_directory(str(GCC.parent))
    subprocess.run([str(EXE)], check=True)


if __name__ == "__main__":
    main()
