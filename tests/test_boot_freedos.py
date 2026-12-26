#!/usr/bin/env python3
"""Automated FreeDOS(98) boot test via `./emu/qutebee_debug`.

Uses Headless FFI (`./emu/libqutebee_ffi.dylib`) by default for fast offscreen
execution, or GUI IPC (`./emu/qutebee-debug`) when `--gui` is passed.

Usage:
    python3 tests/test_boot_freedos.py
    python3 tests/test_boot_freedos.py --gui
    python3 tests/test_boot_freedos.py --font build/qb_font.rom
    python3 tests/test_boot_freedos.py --cpu i286 --ext-mem-kb 2048
"""

from __future__ import annotations

import argparse
import os
import re
import sys
import time
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools.qb_harness import (  # noqa: E402
    DEFAULT_REAL_ROM_DIR,
    DEFAULT_RTC_STR,
    open_session,
    wait_for_dos_prompt,
)

DEFAULT_FD0 = REPO_ROOT / "emu" / "bin98" / "fd98_2hd.img"
FREEDOS_PROMPT_RE = re.compile(r"^[A-Z]:\\?[^\n]*>\s*$")


def run_freedos_boot_test(
    *,
    bios_rom: Path,
    itf_rom: Path,
    font_rom: Path,
    sound_rom: Path,
    fd0: Path,
    cpu: str = "v30",
    ext_mem_kb: int = 0,
    deterministic_rtc: str = DEFAULT_RTC_STR,
    use_gui: bool | None = None,
    boot_timeout_frames: int = 3600,
    cmd_timeout_frames: int = 1200,
    command: str = "VER",
) -> None:
    for label, p in (
        ("bios_rom", bios_rom),
        ("itf_rom", itf_rom),
        ("font_rom", font_rom),
        ("sound_rom", sound_rom),
        ("fd0", fd0),
    ):
        if not p.is_file():
            raise FileNotFoundError(f"Missing {label}: {p}")

    t0 = time.perf_counter()
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=fd0,
        cpu=cpu,
        ext_mem_kb=ext_mem_kb,
        deterministic_rtc=deterministic_rtc,
        use_gui=use_gui,
    ) as emu:
        boot_screen, prompt_line, boot_frames = wait_for_dos_prompt(
            emu,
            prompt_re=FREEDOS_PROMPT_RE,
            timeout_frames=boot_timeout_frames,
            settle_frames=10,
            render=bool(use_gui),
        )
        boot_dev = emu.mem.read_phys(0x000584, 1)[0]
        mode_label = "GUI-IPC" if type(emu).__name__ == "GuiSession" else "Headless-FFI"
        print(
            f"[BOOT] ({mode_label}) Prompt {prompt_line!r} reached at frame {boot_frames} "
            f"(boot_dev=0x{boot_dev:02X}, {time.perf_counter() - t0:.2f}s)"
        )

        if command:
            emu.type_text(f"{command}\r", hold_frames=2, interval_frames=2, render=False)
            cmd_screen, after_prompt, cmd_frames = wait_for_dos_prompt(
                emu,
                prompt_re=FREEDOS_PROMPT_RE,
                timeout_frames=cmd_timeout_frames,
                settle_frames=10,
                previous_screen=boot_screen,
                render=bool(use_gui),
            )
            if "FreeCom" not in cmd_screen and "FreeDOS" not in cmd_screen and "DOS" not in cmd_screen:
                raise AssertionError(
                    f"Command {command!r} did not produce expected FreeDOS version output:\n"
                    f"{cmd_screen}"
                )
            print(
                f"[CMD ] {command!r} completed in {cmd_frames} frames "
                f"(prompt={after_prompt!r})"
            )
            final_screen = cmd_screen
        else:
            final_screen = boot_screen

    print("PASS: FreeDOS(98) boot test succeeded.")
    non_empty = [line.rstrip() for line in final_screen.splitlines() if line.strip()]
    print("--- Screen excerpt (last 10 non-empty lines) ---")
    for line in non_empty[-10:]:
        print(f"  {line}")


def _env_path(env_key: str, default: Path) -> Path:
    val = os.environ.get(env_key, "").strip()
    return Path(val) if val else default


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Boot FreeDOS(98) on QuteBee-Debug.")
    parser.add_argument(
        "--bios",
        type=Path,
        default=_env_path("QB_BIOS_ROM", DEFAULT_REAL_ROM_DIR / "bios_ux.rom"),
    )
    parser.add_argument(
        "--itf",
        type=Path,
        default=_env_path("QB_ITF_ROM", DEFAULT_REAL_ROM_DIR / "itf_ux.rom"),
    )
    parser.add_argument(
        "--font",
        type=Path,
        default=_env_path("QB_FONT_ROM", DEFAULT_REAL_ROM_DIR / "font_ux.rom"),
    )
    parser.add_argument(
        "--sound",
        type=Path,
        default=_env_path("QB_SOUND_ROM", DEFAULT_REAL_ROM_DIR / "sound_ux.rom"),
    )
    parser.add_argument(
        "--fd0",
        type=Path,
        default=_env_path("QB_FREEDOS_FD0", DEFAULT_FD0),
    )
    parser.add_argument("--cpu", choices=("v30", "i286"), default="v30")
    parser.add_argument("--ext-mem-kb", type=int, default=0)
    parser.add_argument("--rtc", default=DEFAULT_RTC_STR)
    parser.add_argument("--boot-timeout", type=int, default=3600)
    parser.add_argument("--cmd-timeout", type=int, default=1200)
    parser.add_argument("--command", default="VER")
    parser.add_argument(
        "--gui",
        action="store_true",
        help="Use GUI IPC mode (`./emu/qutebee-debug`) instead of Headless FFI",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    run_freedos_boot_test(
        bios_rom=args.bios,
        itf_rom=args.itf,
        font_rom=args.font,
        sound_rom=args.sound,
        fd0=args.fd0,
        cpu=args.cpu,
        ext_mem_kb=args.ext_mem_kb,
        deterministic_rtc=args.rtc,
        use_gui=True if args.gui else None,
        boot_timeout_frames=args.boot_timeout,
        cmd_timeout_frames=args.cmd_timeout,
        command=args.command,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
