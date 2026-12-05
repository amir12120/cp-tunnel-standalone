#!/usr/bin/env python3
"""Extract the remote helper scripts that auto-install.sh sends over SSH and
make sure each one is valid bash before it ever reaches a server."""
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
SOURCE = ROOT / "auto-install.sh"

BLOCK_RE = re.compile(r"<<'(\w+)'.*?\n(.*?)\n\1\n", re.S)


def main() -> int:
    text = SOURCE.read_text(encoding="utf-8")
    blocks = BLOCK_RE.findall(text)
    if not blocks:
        print("no remote here-docs found", file=sys.stderr)
        return 1
    failed = 0
    for index, (name, body) in enumerate(blocks, 1):
        with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False, encoding="utf-8") as handle:
            handle.write(body)
            path = handle.name
        result = subprocess.run(["bash", "-n", path], capture_output=True, text=True)
        status = "ok" if result.returncode == 0 else "FAIL"
        print(f"remote block {index} ({name}): {status}")
        if result.returncode != 0:
            print(result.stderr.strip(), file=sys.stderr)
            failed += 1
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
