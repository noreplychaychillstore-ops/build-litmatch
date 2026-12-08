"""Reuse the model archive from a previously verified, pinned iOS dylib."""

import argparse
from hashlib import sha256
from pathlib import Path
import struct


def archived_models(binary):
    magic, cpu, _, kind, count, command_bytes, _, _ = struct.unpack_from("<8I", binary)
    if (magic, cpu, kind) != (0xFEEDFACF, 0x0100000C, 6) or command_bytes > len(binary) - 32:
        raise ValueError("expected a thin arm64 Mach-O dylib")

    offset = 32
    end = offset + command_bytes
    for _ in range(count):
        if offset + 8 > end:
            break
        command, length = struct.unpack_from("<II", binary, offset)
        if length < 8 or offset + length > end:
            break
        if command == 0x19 and length >= 72:
            section_count, = struct.unpack_from("<I", binary, offset + 64)
            if 72 + 80 * section_count > length:
                break
            for index in range(section_count):
                entry = offset + 72 + index * 80
                section, segment, _, size, start = struct.unpack_from("<16s16sQQI", binary, entry)
                if section.rstrip(b"\0") == b"__lm_openvoice" and segment.rstrip(b"\0") == b"__DATA":
                    pack = binary[start:start + size]
                    if len(pack) == size and pack.startswith(b"LMVOICE1"):
                        return pack
        offset += length
    raise ValueError("OpenVoice model archive is missing or invalid")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dylib", type=Path)
    parser.add_argument("sha256")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    binary = args.dylib.read_bytes()
    if sha256(binary).hexdigest() != args.sha256.lower():
        parser.error("the baseline dylib does not match the pinned checksum")
    args.output.write_bytes(archived_models(binary))


if __name__ == "__main__":
    main()
