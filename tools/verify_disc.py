#!/usr/bin/env python3
"""Check known Xbox 360 disc revisions without extracting the game."""

import argparse
import hashlib
import json
import struct
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO


SECTOR_SIZE = 2048
GDFX_MAGIC = b"MICROSOFT*XBOX*MEDIA"
GDFX_PARTITION_OFFSETS = (0, 0xFB20, 0x20600, 0x2080000, 0xFD90000)
XEX_EXECUTION_INFO = 0x00040006
DIRECTORY_ENTRY = struct.Struct("<HHIIBB")


@dataclass(frozen=True)
class Entry:
    offset: int
    length: int
    directory: bool


class DiscImage:
    def __init__(self, stream: BinaryIO, size: int):
        self.stream = stream
        self.size = size
        for offset in GDFX_PARTITION_OFFSETS:
            descriptor_offset = offset + 32 * SECTOR_SIZE
            if descriptor_offset + 28 > size:
                continue
            descriptor = self.read(descriptor_offset, 28)
            if descriptor.startswith(GDFX_MAGIC):
                root_sector, root_length = struct.unpack_from("<II", descriptor, 20)
                self.partition = offset
                self.root = Entry(offset + root_sector * SECTOR_SIZE, root_length, True)
                return
        raise ValueError("Xbox game partition not found")

    def read(self, offset: int, length: int) -> bytes:
        if not 0 <= offset <= offset + length <= self.size:
            raise ValueError("disc entry extends outside the image")
        self.stream.seek(offset)
        data = self.stream.read(length)
        if len(data) != length:
            raise ValueError("short read from disc image")
        return data

    def read_directory(self, directory: Entry) -> dict[str, Entry]:
        if not directory.directory or not 0 < directory.length <= 32 * 1024 * 1024:
            raise ValueError("invalid Xbox disc directory")
        table = self.read(directory.offset, directory.length)
        entries = {}
        pending = [0]
        visited = set()
        while pending:
            offset = pending.pop()
            if offset in visited or offset + DIRECTORY_ENTRY.size > len(table):
                continue
            visited.add(offset)
            left, right, sector, length, flags, name_length = DIRECTORY_ENTRY.unpack_from(
                table, offset
            )
            if left == 0xFFFF:
                if offset % SECTOR_SIZE:
                    pending.append((offset // SECTOR_SIZE + 1) * SECTOR_SIZE)
                continue

            name_start = offset + DIRECTORY_ENTRY.size
            name_end = name_start + name_length
            if not name_length or name_end > len(table):
                raise ValueError("invalid Xbox disc file name")
            name = table[name_start:name_end].lower().decode("latin-1")
            entry = Entry(
                self.partition + sector * SECTOR_SIZE, length, bool(flags & 0x10)
            )
            if not 0 <= entry.offset <= entry.offset + length <= self.size:
                raise ValueError(f"{name} extends outside the disc image")
            entries[name] = entry
            pending.extend(child * 4 for child in (left, right) if child)
        return entries

    def find_file(self, path: str) -> Entry:
        entry = self.root
        for name in path.lower().split("/"):
            entry = self.read_directory(entry).get(name)
            if entry is None:
                raise ValueError(f"missing disc file: {path}")
        if entry.directory:
            raise ValueError(f"expected a file: {path}")
        return entry

    def sha256(self, entry: Entry) -> str:
        digest = hashlib.sha256()
        end = entry.offset + entry.length
        for offset in range(entry.offset, end, 1024 * 1024):
            digest.update(self.read(offset, min(1024 * 1024, end - offset)))
        return digest.hexdigest()


def execution_info(image: DiscImage, entry: Entry) -> tuple[str, str, str, int, int]:
    header = image.read(entry.offset, min(24, entry.length))
    if len(header) != 24 or header[:4] != b"XEX2":
        raise ValueError("default.xex is not an Xbox 360 XEX2 executable")
    header_size = struct.unpack_from(">I", header, 8)[0]
    count = struct.unpack_from(">I", header, 20)[0]
    table_size = count * 8
    if not 24 + table_size <= header_size <= entry.length or table_size > 1024 * 1024:
        raise ValueError("invalid XEX header size")

    headers = dict(struct.iter_unpack(">II", image.read(entry.offset + 24, table_size)))
    offset = headers.get(XEX_EXECUTION_INFO, 0)
    if not 24 + table_size <= offset <= header_size - 24:
        raise ValueError("missing or invalid XEX execution info")

    info = image.read(entry.offset + offset, 24)
    media, value, _, title, _, _, disc, count, _ = struct.unpack(">IIIIBBBBI", info)
    version = f"{value >> 28}.{(value >> 24) & 15}.{(value >> 8) & 65535}.{value & 255}"
    if disc == 0 and count == 0:
        # Early executables (2005 launch titles such as NFS Most Wanted) leave the disc fields,
        # and the media ID, zero: a single-disc game.
        disc, count = 1, 1
    return f"{title:08X}", f"{media:08X}", version, disc, count


def verify(image_path: Path, manifest: dict) -> int:
    with image_path.open("rb") as stream:
        image = DiscImage(stream, image_path.stat().st_size)
        title, media, version, number, count = execution_info(
            image, image.find_file("default.xex")
        )
        disc = manifest["discs"].get(str(number))
        if (
            disc is None
            or title != manifest["title_id"]
            or media != disc["media_id"]
            or version != manifest["version"]
            or count != len(manifest["discs"])
        ):
            raise ValueError(
                f"unexpected revision: {title}, media {media}, "
                f"version {version}, disc {number}/{count}"
            )

        for path, expected in disc["executables"].items():
            if image.sha256(image.find_file(path)) != expected:
                raise ValueError(f"SHA-256 mismatch for {path}")
        for path, expected in disc.get("required_files", {}).items():
            if image.find_file(path).length != expected:
                raise ValueError(f"unexpected size for {path}")

    print(
        f"PASS {image_path.name}: title {title}, media {media}, "
        f"version {version}, disc {number}/{count}"
    )
    return number


def main() -> int:
    manifest_path = Path(__file__).resolve().parents[1] / "disc-manifest.json"
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="an ISO file or a folder containing all disc ISOs")
    args = parser.parse_args()
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    images = [args.source]
    if args.source.is_dir():
        images = sorted(
            path for path in args.source.iterdir()
            if path.is_file() and path.suffix.lower() == ".iso" and not path.name.startswith(".")
        )

    seen = set()
    try:
        for path in images:
            number = verify(path, manifest)
            if number in seen:
                raise ValueError(f"duplicate disc {number}")
            seen.add(number)
        missing = sorted(set(map(int, manifest["discs"])) - seen)
        if missing:
            raise ValueError(f"missing disc(s): {', '.join(map(str, missing))}")
    except (OSError, ValueError) as exc:
        print(f"FAIL {manifest['title']}: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
