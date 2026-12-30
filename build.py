#!/usr/bin/env python3
"""Cross-platform master build & verification script for QB-BIOS Rom Set.

Builds all 4 clean-room PC-9801VX/UX compatible ROM images into `build/` and
verifies their exact binary sizes. Optionally runs the full test suite.

Usage:
  python3 build.py            # Build all 4 ROMs and verify sizes
  python3 build.py --test     # Build, verify sizes, and run all automated tests
  python3 build.py --clean    # Remove generated ROM files in build/
"""

from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent
BUILD_DIR = REPO_ROOT / "build"

ROM_FILES = (
    BUILD_DIR / "qb_font.rom",
    BUILD_DIR / "qb_sound.rom",
    BUILD_DIR / "qb_itf.rom",
    BUILD_DIR / "qb_bios.rom",
)


def _run(cmd: list[str]) -> None:
    print(f"+ {' '.join(cmd)}")
    subprocess.run(cmd, cwd=REPO_ROOT, check=True)


def build_all(nasm: str) -> None:
    if shutil.which(nasm) is None:
        raise RuntimeError(f"NASM assembler not found on PATH: {nasm!r}")
    BUILD_DIR.mkdir(parents=True, exist_ok=True)

    _run([sys.executable, "font/gen_font_rom.py"])
    _run([nasm, "-f", "bin", "-I", "sound/", "sound/sound.asm", "-o", "build/qb_sound.rom"])
    _run([nasm, "-f", "bin", "-I", "itf/", "itf/itf.asm", "-o", "build/qb_itf.rom"])
    _run([nasm, "-f", "bin", "-I", "bios/", "bios/bios.asm", "-o", "build/qb_bios.rom"])
    _run([sys.executable, "tools/verify_rom_sizes.py"])


def run_tests() -> None:
    test_cmds = [
        [sys.executable, "tests/test_font.py"],
        [sys.executable, "tests/test_sound.py"],
        [sys.executable, "tests/test_dospatch.py"],
        [sys.executable, "tests/test_itf.py"],
        [sys.executable, "tests/test_bios_boot.py"],
        [sys.executable, "tests/test_bios_int.py"],
        [sys.executable, "tests/test_lio.py"],
        [
            sys.executable,
            "tests/test_boot_freedos.py",
            "--bios",
            "build/qb_bios.rom",
            "--itf",
            "build/qb_itf.rom",
            "--font",
            "build/qb_font.rom",
            "--sound",
            "build/qb_sound.rom",
            "--cpu",
            "i286",
            "--ext-mem-kb",
            "4096",
        ],
        [sys.executable, "tests/test_boot_msdos.py"],
        [sys.executable, "tests/test_n88basic.py"],
    ]
    for cmd in test_cmds:
        _run(cmd)


def clean() -> None:
    for p in ROM_FILES:
        if p.exists():
            p.unlink()
            print(f"Removed {p.relative_to(REPO_ROOT)}")


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Build and verify QB-BIOS Rom Set.")
    parser.add_argument("--nasm", default="nasm", help="Path to NASM executable (default: nasm)")
    parser.add_argument("--test", action="store_true", help="Run full verification suite after build")
    parser.add_argument("--clean", action="store_true", help="Remove built ROM files and exit")
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if args.clean:
        clean()
        return 0
    build_all(args.nasm)
    if args.test:
        run_tests()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
