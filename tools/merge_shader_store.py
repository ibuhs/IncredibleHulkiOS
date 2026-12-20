#!/usr/bin/env python3
"""Merge XeniOS shader stores (the driver's shareable/<TITLE>.xsh and <TITLE>.metal.xpso files).

The Metal driver records every shader and pipeline a title uses into these two append-only files.
Stores recorded on different machines (a Mac, a phone) cover different parts of a game; this joins
them, keeping each shader and each pipeline once, so the result can ship with an app.

    merge_shader_store.py OUT_DIR INPUT [INPUT ...]

Each INPUT is a store file or a folder of them: the driver's shaders/shareable folder, a copy of
it, or files a player sent from the app's Settings (Recorded Shaders, Share). A file is recognised
by its header, and its game by the title ID its name starts with, so copies renamed on arrival
("454109BA 2.xsh") still match. The output is <TITLE>.xsh and <TITLE>.metal.xpso. Inputs whose
header (format and version) differs from the first input of their kind are skipped with a warning,
since the driver would reject their entries anyway.
"""
import re
import struct
import sys
from pathlib import Path

SHADER_FILE_HEADER = 8  # 'XESH', version
SHADER_ENTRY_HEADER = 12  # ucode hash (u64), dword count (31 bits) and shader type (1 bit)
PIPELINE_FILE_HEADER = 12  # 'XEPS', API magic, version
PIPELINE_RECORD = 972  # description hash (u64) and the Metal PipelineDescription


def shader_entries(data):
    """(hash, bytes) for each whole entry of a .xsh file, in order."""
    entries, offset = [], SHADER_FILE_HEADER
    while offset + SHADER_ENTRY_HEADER <= len(data):
        ucode_hash, packed = struct.unpack_from("<QI", data, offset)
        end = offset + SHADER_ENTRY_HEADER + (packed & 0x7FFFFFFF) * 4
        if end > len(data):
            break
        entries.append((ucode_hash, data[offset:end]))
        offset = end
    return entries


def pipeline_entries(data):
    """(hash, bytes) for each whole record of a .xpso file, in order."""
    entries = []
    for offset in range(PIPELINE_FILE_HEADER, len(data) - PIPELINE_RECORD + 1, PIPELINE_RECORD):
        record = data[offset:offset + PIPELINE_RECORD]
        entries.append((struct.unpack_from("<Q", record)[0], record))
    return entries


def merge(name, inputs):
    header_size, split = ((SHADER_FILE_HEADER, shader_entries) if name.endswith(".xsh")
                          else (PIPELINE_FILE_HEADER, pipeline_entries))
    header, seen, out, counts = None, set(), [], []
    for path in inputs:
        data = path.read_bytes()
        if len(data) < header_size:
            continue
        if header is None:
            header = data[:header_size]
        elif data[:header_size] != header:
            print(f"warning: {path} has another format or version, skipped", file=sys.stderr)
            continue
        added = 0
        for key, entry in split(data):
            if key not in seen:
                seen.add(key)
                out.append(entry)
                added += 1
        counts.append(f"{path.name if path.parent.name in ('', '.') else path.parent.name + '/' + path.name}: +{added}")
    return (header + b"".join(out) if header else None), len(out), counts


def output_name(path):
    """<TITLE>.xsh or <TITLE>.metal.xpso for a store file, from its header and name; else None."""
    with path.open("rb") as stream:
        magic = stream.read(4)
    title = re.match(r"[0-9A-Fa-f]{8}", path.name)
    if magic not in (b"XESH", b"XEPS") or not title:
        return None
    return title.group(0).upper() + (".xsh" if magic == b"XESH" else ".metal.xpso")


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    out_dir = Path(sys.argv[1])
    files = []
    for arg in sys.argv[2:]:
        path = Path(arg)
        files += sorted(p for p in path.iterdir() if p.is_file()) if path.is_dir() else [path]
    groups = {}
    for path in files:
        if path.suffix in (".xsh", ".xpso"):
            name = output_name(path)
            if name is None:
                print(f"warning: {path} is not a store file named after its title, skipped",
                      file=sys.stderr)
                continue
            groups.setdefault(name, []).append(path)
    out_dir.mkdir(parents=True, exist_ok=True)
    for name, inputs in sorted(groups.items()):
        # The output folder's own file goes first, so a merge into it keeps its entries in order.
        inputs.sort(key=lambda p: p.resolve() != (out_dir / name).resolve())
        merged, total, counts = merge(name, inputs)
        if merged is None:
            continue
        (out_dir / name).write_bytes(merged)
        print(f"{name}: {total} entries ({', '.join(counts)})")


if __name__ == "__main__":
    main()
