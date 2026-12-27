"""Locate the installed Gowin IDE for simulation primitive models."""
from __future__ import annotations

import os
from pathlib import Path


def _ide_from_home(home: Path) -> Path:
    """Accept either an IDE directory or its installation directory."""
    home = home.expanduser()
    return home if home.name.casefold() == "ide" else home / "IDE"


def gowin_ide() -> Path:
    """Return Gowin IDE root, honoring GOWIN_SH then GOWIN_HOME."""
    gowin_sh = os.environ.get("GOWIN_SH")
    if gowin_sh:
        tool = Path(gowin_sh).expanduser()
        if not tool.is_file():
            raise FileNotFoundError(f"GOWIN_SH does not exist: {tool}")
        return tool.parent.parent

    gowin_home = os.environ.get("GOWIN_HOME")
    if gowin_home:
        ide = _ide_from_home(Path(gowin_home))
        if not (ide / "simlib/gw5a/prim_sim.v").is_file():
            raise FileNotFoundError(f"GOWIN_HOME has no GW5A simulation library: {ide}")
        return ide

    candidates = (
        Path(r"D:/Gowin/Gowin_V1.9.12.04_x64/IDE"),
        Path(r"D:/Gowin/compiler/Gowin/Gowin_V1.9.12.04_x64/IDE"),
    )
    for ide in candidates:
        if (ide / "simlib/gw5a/prim_sim.v").is_file():
            return ide
    searched = ", ".join(str(path) for path in candidates)
    raise FileNotFoundError(f"Gowin GW5A primitive library not found; set GOWIN_HOME or GOWIN_SH. Searched: {searched}")


def primitive_sim_library() -> Path:
    return gowin_ide() / "simlib/gw5a/prim_sim.v"
