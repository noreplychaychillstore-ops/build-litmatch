"""Pack the Core ML models and local reference profile into a Mach-O section."""

import argparse
import math
import struct
from pathlib import Path


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("models", type=Path)
    parser.add_argument("profile", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()

    profile = args.profile.read_bytes()
    if len(profile) != 1024 or not all(math.isfinite(x) for x in struct.unpack("<256f", profile)):
        parser.error("expected 256 little-endian float32 reference features")
    files = []
    for name in ("OpenVoiceConvert.mlpackage", "OpenVoiceEmbed.mlpackage"):
        package = args.models / name
        if not (package / "Manifest.json").is_file():
            parser.error(f"Core ML package is missing: {name}")
        files.extend(sorted(path for path in package.rglob("*") if path.is_file()))
    with args.output.open("wb") as output:
        output.write(b"LMVOICE1" + struct.pack("<I", len(files)) + profile)
        for path in files:
            name = path.relative_to(args.models).as_posix().encode("utf-8")
            content = path.read_bytes()
            output.write(struct.pack("<II", len(name), len(content)))
            output.write(name)
            output.write(content)


if __name__ == "__main__":
    main()
