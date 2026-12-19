#!/usr/bin/env python3
"""Build a raw model partition: 4 KiB header followed by the GGUF."""
import argparse
import struct
from pathlib import Path

MAGIC = b"LPRAWMOD"
VERSION = 1
DATA_OFFSET = 4096


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("model")
    ap.add_argument("output")
    args = ap.parse_args()
    model = Path(args.model)
    size = model.stat().st_size
    if size == 0 or size > 15 * 1024 * 1024 * 1024:
        raise SystemExit("model size must be 1..15 GiB")
    header = struct.pack("<8sQQII", MAGIC, size, DATA_OFFSET, VERSION, 0)
    with open(args.output, "wb") as out:
        out.write(header)
        out.write(b"\0" * (DATA_OFFSET - len(header)))
        with model.open("rb") as src:
            while True:
                chunk = src.read(8 * 1024 * 1024)
                if not chunk:
                    break
                out.write(chunk)
    print(f"raw model: {args.output} ({size} bytes, data at {DATA_OFFSET})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
