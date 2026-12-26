#!/usr/bin/env python3
"""Verify PC-9801 ROM image sizes for QB-BIOS Rom Set.

Expected sizes (from bios_rom_plan.txt):
  - font  (qb_font.rom)  : 0x46800 (288,768 bytes)
  - sound (qb_sound.rom) : 0x04000 ( 16,384 bytes)
  - itf   (qb_itf.rom)   : 0x08000 ( 32,768 bytes)
  - bios  (qb_bios.rom)  : 0x18000 ( 98,304 bytes)
"""

from __future__ import annotations

import argparse
import sys
from dataclasses import dataclass
from pathlib import Path

EXPECTED_ROM_SIZES: dict[str, int] = {
    "font": 0x46800,   # 288,768 bytes (V98 format CG-ROM)
    "sound": 0x04000,  #  16,384 bytes (0xCC000-0xCFFFF)
    "itf": 0x08000,    #  32,768 bytes (0xF8000-0xFFFFF overlay)
    "bios": 0x18000,   #  98,304 bytes (0xE8000-0xFFFFF)
}

DEFAULT_NAMES: dict[str, str] = {
    "font": "qb_font.rom",
    "sound": "qb_sound.rom",
    "itf": "qb_itf.rom",
    "bios": "qb_bios.rom",
}

REAL_UX_NAMES: dict[str, str] = {
    "font": "font_ux.rom",
    "sound": "sound_ux.rom",
    "itf": "itf_ux.rom",
    "bios": "bios_ux.rom",
}

REPO_ROOT = Path(__file__).resolve().parent.parent


@dataclass(frozen=True)
class RomCheckResult:
    kind: str
    path: Path
    expected: int
    actual: int | None
    ok: bool
    status: str


def verify_rom_file(kind: str, path: Path, *, allow_missing: bool = False) -> RomCheckResult:
    if kind not in EXPECTED_ROM_SIZES:
        raise ValueError(f"Unknown ROM kind: {kind!r}")
    expected = EXPECTED_ROM_SIZES[kind]
    if not path.is_file():
        if allow_missing:
            return RomCheckResult(kind, path, expected, None, True, "SKIP (missing)")
        return RomCheckResult(kind, path, expected, None, False, "FAIL (missing)")
    actual = path.stat().st_size
    if actual == expected:
        return RomCheckResult(kind, path, expected, actual, True, "PASS")
    diff = actual - expected
    return RomCheckResult(kind, path, expected, actual, False, f"FAIL (diff {diff:+d} B)")


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Verify exact byte sizes of QB-BIOS ROM images."
    )
    parser.add_argument(
        "--dir",
        type=Path,
        default=REPO_ROOT / "build",
        help="Directory containing ROM files (default: ./build)",
    )
    parser.add_argument(
        "--real-ux",
        action="store_true",
        help="Verify real UX21 reference ROMs in ./emu/roms98/mixed/*_ux.rom",
    )
    parser.add_argument("--font", type=Path, help="Explicit path to font ROM")
    parser.add_argument("--sound", type=Path, help="Explicit path to sound ROM")
    parser.add_argument("--itf", type=Path, help="Explicit path to ITF ROM")
    parser.add_argument("--bios", type=Path, help="Explicit path to BIOS ROM")
    parser.add_argument(
        "--allow-missing",
        action="store_true",
        help="Treat missing ROM files as skipped instead of failing",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)

    explicit = {
        "font": args.font,
        "sound": args.sound,
        "itf": args.itf,
        "bios": args.bios,
    }
    any_explicit = any(v is not None for v in explicit.values())

    targets: list[tuple[str, Path]] = []
    if any_explicit:
        for kind in ("font", "sound", "itf", "bios"):
            if explicit[kind] is not None:
                targets.append((kind, explicit[kind]))
    elif args.real_ux:
        base_dir = REPO_ROOT / "emu" / "roms98" / "mixed"
        for kind, name in REAL_UX_NAMES.items():
            targets.append((kind, base_dir / name))
    else:
        for kind, name in DEFAULT_NAMES.items():
            targets.append((kind, args.dir / name))

    results = [
        verify_rom_file(kind, path, allow_missing=args.allow_missing)
        for kind, path in targets
    ]

    for r in results:
        actual_str = (
            f"{r.actual:>7d} (0x{r.actual:05X})"
            if r.actual is not None
            else f"{'N/A':>17s}"
        )
        expected_str = f"{r.expected:>7d} (0x{r.expected:05X})"
        print(
            f"[{r.status:<22s}] {r.kind:<5s}  actual={actual_str}  "
            f"expected={expected_str}  path={r.path}"
        )

    all_ok = all(r.ok for r in results)
    if all_ok:
        print("ROM size verification PASSED.")
        return 0
    print("ROM size verification FAILED.", file=sys.stderr)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
