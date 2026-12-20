#!/usr/bin/env python3
"""Stage the verified The Incredible Hulk executables for local ReXGlue code generation."""

import argparse
import hashlib
import json
from pathlib import Path
import sys
import tempfile


PROJECT = Path(__file__).resolve().parent
sys.path.insert(0, str(PROJECT / "tools"))
from verify_disc import DiscImage, verify


def write_if_changed(path: Path, data: bytes) -> None:
    if path.is_file() and path.read_bytes() == data:
        return
    with tempfile.TemporaryDirectory(dir=path.parent) as scratch:
        staged = Path(scratch) / path.name
        staged.write_bytes(data)
        staged.replace(path)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="an ISO or a folder containing one ISO")
    parser.add_argument("--work-dir", type=Path, default=PROJECT / "local")
    args = parser.parse_args()
    source = args.source

    try:
        if source.is_dir():
            images = [
                path for path in source.iterdir()
                if path.is_file() and path.suffix.lower() == ".iso" and not path.name.startswith(".")
            ]
            if len(images) != 1:
                raise ValueError("expected one ISO in the source folder")
            source = images[0]

        manifest = json.loads((PROJECT / "disc-manifest.json").read_text(encoding="utf-8"))
        disc = verify(source, manifest)
        executables = {}
        with source.open("rb") as stream:
            image = DiscImage(stream, source.stat().st_size)
            for name, expected in manifest["discs"][str(disc)]["executables"].items():
                entry = image.find_file(name)
                executables[name] = image.read(entry.offset, entry.length)
                if hashlib.sha256(executables[name]).hexdigest() != expected:
                    raise ValueError(f"{name} changed after disc verification")

        work_dir = args.work_dir.resolve()
        work_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        (work_dir / "input").mkdir(exist_ok=True)
        for name, executable in executables.items():
            (work_dir / "input" / name).parent.mkdir(parents=True, exist_ok=True)
            write_if_changed(work_dir / "input" / name, executable)
        write_if_changed(
            work_dir / "hulk_manifest.toml",
            (PROJECT / "hulk_manifest.toml").read_bytes(),
        )
        template = Path("templates/codegen/register_cpp.inja")
        (work_dir / template.parent).mkdir(parents=True, exist_ok=True)
        write_if_changed(work_dir / template, (PROJECT / template).read_bytes())
        (work_dir / "src").mkdir(exist_ok=True)
        write_if_changed(work_dir / "CMakeLists.txt", (PROJECT / "mac-app/CMakeLists.txt").read_bytes())
        write_if_changed(work_dir / "src/main.cpp", (PROJECT / "mac-app/main.cpp").read_bytes())
        write_if_changed(work_dir / "src/input_script.cpp", (PROJECT / "mac-app/input_script.cpp").read_bytes())
        write_if_changed(work_dir / "src/test_commands.cpp", (PROJECT / "mac-app/test_commands.cpp").read_bytes())
        write_if_changed(work_dir / "src/game_fixes.cpp", (PROJECT / "game_fixes.cpp").read_bytes())
        write_if_changed(work_dir / "src/renderer_options.h", (PROJECT / "renderer_options.h").read_bytes())
        for overrides in sorted(PROJECT.glob("overrides*.toml")):
            write_if_changed(work_dir / overrides.name, overrides.read_bytes())
    except (OSError, ValueError) as exc:
        parser.exit(1, f"FAIL The Incredible Hulk: {exc}\n")

    print(f"Staged verified executables and ReXGlue inputs in {work_dir}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
