#!/usr/bin/env python3
"""Run the input validators from auto-install.sh against a table of cases so a
bad regex cannot silently let wrong IPs, domains or ports through."""
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
SOURCE = ROOT / "auto-install.sh"
FUNCTIONS = ["valid_ipv4", "valid_domain", "valid_port", "split_list"]

CASES = [
    ("valid_ipv4", "45.90.12.34", True),
    ("valid_ipv4", "45.90.12", False),
    ("valid_ipv4", "example.com", False),
    ("valid_ipv4", "", False),
    ("valid_domain", "up.example.com", True),
    ("valid_domain", "my-up.example.co.uk", True),
    ("valid_domain", "nota_domain", False),
    ("valid_domain", "-bad.example.com", False),
    ("valid_port", "443", True),
    ("valid_port", "65535", True),
    ("valid_port", "0", False),
    ("valid_port", "70000", False),
    ("valid_port", "abc", False),
    ("valid_port", "", False),
]


def extract(text: str, name: str) -> str:
    match = re.search(rf"^{name}\(\) \{{.*?^\}}\n", text, re.S | re.M)
    if not match:
        raise SystemExit(f"{name} not found in auto-install.sh")
    return match.group(0)


def main() -> int:
    text = SOURCE.read_text(encoding="utf-8")
    parts = "\n".join(extract(text, name) for name in FUNCTIONS)

    checks = []
    for func, value, expected in CASES:
        want = "0" if expected else "1"
        checks.append(
            f'if "{func}" "{value}"; then got=0; else got=1; fi\n'
            f'if [ "$got" != "{want}" ]; then echo "FAIL {func}({value!r}) expected {want} got $got"; fail=1; '
            f'else echo "ok   {func}({value!r})"; fi'
        )

    checks.append(
        "expected=$'19101\\n19102\\n2053'\n"
        'got=$(split_list "19101, 19102,,2053")\n'
        'if [ "$got" != "$expected" ]; then echo "FAIL split_list\n$got"; fail=1; '
        'else echo "ok   split_list"; fi'
    )

    script = "fail=0\n" + parts + "\n" + "\n".join(checks) + "\nexit $fail\n"
    with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False, encoding="utf-8") as handle:
        handle.write(script)
        path = handle.name

    result = subprocess.run(["bash", path], capture_output=True, text=True)
    print(result.stdout, end="")
    if result.stderr.strip():
        print(result.stderr.strip(), file=sys.stderr)
    return result.returncode


if __name__ == "__main__":
    sys.exit(main())
