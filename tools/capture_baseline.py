#!/usr/bin/env python3
"""Capture reference hardware/BIOS baselines from real UX21 ROMs via QuteBee-Debug.

Uses `./emu/qutebee_debug` (Headless FFI by default via `./emu/libqutebee_ffi.dylib`,
or GUI IPC with `--gui`).

Records:
  1) `itf_to_bios`: immediately after ITF disables the ITF ROM bank (port 0x043D)
     in its final trampoline and jumps into BIOS ROM (CS >= 0xE800):
       - BIOS work area (0000:0400 - 0000:05FF)
       - Interrupt Vector Table (0000:0000 - 0000:007F)
       - SystemSnapshot (CPU / GDC / CRTC / PIC / PIT / DMA / PPI / SysIO / C-Bus)
  2) `ipl_entry`: immediately upon BIOS handoff to the loaded IPL at 1FC0:0000:
       - CPU registers, stack pointer & stack bytes, boot device code (0000:0584)
       - Post-BIOS-init BIOS work area (0000:0400 - 0000:05FF)
       - Post-BIOS-init IVT (0000:0000 - 0000:007F)
       - Post-BIOS-init SystemSnapshot (GDC / CRTC / PIC / PIT / DMA / etc.)
"""

from __future__ import annotations

import argparse
import json
import struct
import sys
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools.qb_harness import (  # noqa: E402
    AccessKind,
    BaseSession,
    DEFAULT_REAL_ROM_DIR,
    DEFAULT_RTC_STR,
    StopReason,
    open_session,
    snapshot_to_dict,
)

DEFAULT_FD0 = REPO_ROOT / "emu" / "bin98" / "fd98_2hd.img"
DEFAULT_OUT = REPO_ROOT / "tests" / "baselines" / "ux21_v30_fd98_2hd.json"


def decode_ivt(raw_128: bytes) -> dict[str, str]:
    """Decode 128-byte IVT (INT 00h..1Fh) into { 'INT 00h': 'SEG:OFF', ... }."""
    table: dict[str, str] = {}
    for vec in range(len(raw_128) // 4):
        off, seg = struct.unpack_from("<HH", raw_128, vec * 4)
        table[f"INT {vec:02X}h"] = f"{seg:04X}:{off:04X}"
    return table


def format_hex_lines(data: bytes, base_addr: int, width: int = 16) -> list[str]:
    lines: list[str] = []
    for off in range(0, len(data), width):
        chunk = data[off : off + width]
        hex_str = " ".join(f"{b:02X}" for b in chunk)
        lines.append(f"{base_addr + off:04X}: {hex_str}")
    return lines


def capture_checkpoint(emu: BaseSession, *, include_ipl: bool = False) -> dict[str, Any]:
    snap = emu.snapshot()
    snap_dict = snapshot_to_dict(snap)
    ivt_raw = emu.mem.read_phys(0x000000, 0x80)
    work_raw = emu.mem.read_phys(0x000400, 0x200)
    boot_dev = work_raw[0x0584 - 0x0400]

    ss = int(snap.cpu.ss)
    sp = int(snap.cpu.sp)
    stack_raw = emu.mem.read_bytes(ss, sp, 64)

    out: dict[str, Any] = {
        "pc": f"{int(snap.cpu.cs):04X}:{int(snap.cpu.ip):04X}",
        "phys_pc": f"0x{int(snap.cpu.phys_pc):05X}",
        "boot_device_0584": f"0x{boot_dev:02X}",
        "registers": {
            k: f"0x{v:04X}"
            for k, v in snap_dict["cpu"].items()
            if k in ("ax", "bx", "cx", "dx", "sp", "bp", "si", "di", "es", "cs", "ss", "ds", "ip", "flags", "msw")
        },
        "stack": {
            "ss": f"0x{ss:04X}",
            "sp": f"0x{sp:04X}",
            "bytes_hex": stack_raw.hex().upper(),
        },
        "ivt_0000_007f": {
            "raw_hex": ivt_raw.hex().upper(),
            "vectors": decode_ivt(ivt_raw),
        },
        "bios_work_area_0400_05ff": {
            "raw_hex": work_raw.hex().upper(),
            "hex_lines": format_hex_lines(work_raw, 0x0400),
            "key_fields": {
                "MEMB_EXPMMSZ_0401": f"0x{work_raw[0x01]:02X}",
                "MEMB_BIOS_FLAG0_0500": f"0x{work_raw[0x100]:02X}",
                "MEMB_BIOS_FLAG1_0501": f"0x{work_raw[0x101]:02X}",
                "MEMB_PRXCRT_054C": f"0x{work_raw[0x14C]:02X}",
                "MEMB_PRXDUPD_054D": f"0x{work_raw[0x14D]:02X}",
                "MEMB_DISK_EQUIP_055C": f"0x{struct.unpack_from('<H', work_raw, 0x15C)[0]:04X}",
                "MEMB_DISK_BOOT_0584": f"0x{boot_dev:02X}",
                "MEMD_F2DD_PTR_05CC": (
                    f"{struct.unpack_from('<H', work_raw, 0x1CE)[0]:04X}:"
                    f"{struct.unpack_from('<H', work_raw, 0x1CC)[0]:04X}"
                ),
                "MEMD_F2HD_PTR_05F8": (
                    f"{struct.unpack_from('<H', work_raw, 0x1FA)[0]:04X}:"
                    f"{struct.unpack_from('<H', work_raw, 0x1F8)[0]:04X}"
                ),
            },
        },
        "snapshot": snap_dict,
    }
    if include_ipl:
        ipl_raw = emu.mem.read_bytes(0x1FC0, 0x0000, 64)
        out["ipl_1fc0_0000_head"] = ipl_raw.hex().upper()
    return out


def capture_baseline(
    *,
    bios_rom: Path,
    itf_rom: Path,
    font_rom: Path,
    sound_rom: Path,
    fd0: Path | None,
    hd0: Path | None,
    cpu: str,
    ext_mem_kb: int,
    deterministic_rtc: str,
    use_gui: bool | None = None,
    max_frames: int = 1200,
) -> dict[str, Any]:
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=fd0,
        hd0=hd0,
        cpu=cpu,
        ext_mem_kb=ext_mem_kb,
        deterministic_rtc=deterministic_rtc,
        use_gui=use_gui,
    ) as emu:
        # 1) Capture ITF -> BIOS handoff:
        # Real itf_ux.rom temporarily disables itf_bank (port 0x043D) in RAM (0000:0000)
        # to checksum bios.rom and then re-enables itf_bank. The true handoff executes
        # `OUT 043Dh, 12h` in the 0000:04F8 trampoline and jumps into BIOS ROM (CS >= 0xE800)
        # within a few instructions while itf_bank remains 0.
        io_bp = emu.breakpoints.add_io(0x043D, 0x043D, access=AccessKind.WRITE)
        itf_switched = False
        for _ in range(64):
            res = emu.run_until_break(max_frames=max_frames, render=False)
            if res.stop_reason != StopReason.OBSERVER_BREAK:
                raise RuntimeError(
                    f"Did not hit final ITF->BIOS port 0x043D switch within {max_frames} frames "
                    f"(stop_reason={res.stop_reason.name})"
                )
            for _step in range(16):
                emu.step_instruction()
                snap = emu.snapshot()
                if int(snap.sys_io.itf_bank) != 0:
                    break
                if int(snap.cpu.cs) >= 0xE800:
                    itf_switched = True
                    break
            if itf_switched:
                break
        emu.breakpoints.remove(io_bp)
        if not itf_switched:
            raise RuntimeError("Never observed ITF->BIOS handoff (itf_bank=0 with CS>=0xE800)")

        itf_to_bios_cp = capture_checkpoint(emu, include_ipl=False)

        # 2) Capture BIOS -> IPL handoff at 1FC0:0000 (physical 0x1FC00)
        emu.breakpoints.add_exec_phys(0x1FC00, temporary=True)
        res = emu.run_until_break(max_frames=max_frames, render=False)
        if res.stop_reason != StopReason.OBSERVER_BREAK:
            snap = emu.snapshot()
            raise RuntimeError(
                f"Did not reach IPL entry (0x1FC00) within {max_frames} frames "
                f"(stop_reason={res.stop_reason.name}, pc={snap.cpu.cs:04X}:{snap.cpu.ip:04X})"
            )
        emu.breakpoints.clear()
        ipl_entry_cp = capture_checkpoint(emu, include_ipl=True)

    return {
        "meta": {
            "bios_rom": str(bios_rom),
            "itf_rom": str(itf_rom),
            "font_rom": str(font_rom),
            "sound_rom": str(sound_rom),
            "fd0": str(fd0) if fd0 else None,
            "hd0": str(hd0) if hd0 else None,
            "cpu": cpu,
            "ext_mem_kb": ext_mem_kb,
            "deterministic_rtc": deterministic_rtc,
        },
        "checkpoints": {
            "itf_to_bios": itf_to_bios_cp,
            "ipl_entry": ipl_entry_cp,
        },
    }


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Capture PC-9801UX21 reference baseline via QuteBee-Debug."
    )
    parser.add_argument("--bios", type=Path, default=DEFAULT_REAL_ROM_DIR / "bios_ux.rom")
    parser.add_argument("--itf", type=Path, default=DEFAULT_REAL_ROM_DIR / "itf_ux.rom")
    parser.add_argument("--font", type=Path, default=DEFAULT_REAL_ROM_DIR / "font_ux.rom")
    parser.add_argument("--sound", type=Path, default=DEFAULT_REAL_ROM_DIR / "sound_ux.rom")
    parser.add_argument("--fd0", type=Path, default=DEFAULT_FD0)
    parser.add_argument("--hd0", type=Path, default=None)
    parser.add_argument("--cpu", choices=("v30", "i286"), default="v30")
    parser.add_argument("--ext-mem-kb", type=int, default=0)
    parser.add_argument("--rtc", default=DEFAULT_RTC_STR)
    parser.add_argument("--max-frames", type=int, default=1200)
    parser.add_argument(
        "--gui",
        action="store_true",
        help="Use GUI IPC mode (`./emu/qutebee-debug`) instead of Headless FFI",
    )
    parser.add_argument("--out", "-o", type=Path, default=DEFAULT_OUT)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    data = capture_baseline(
        bios_rom=args.bios,
        itf_rom=args.itf,
        font_rom=args.font,
        sound_rom=args.sound,
        fd0=args.fd0,
        hd0=args.hd0,
        cpu=args.cpu,
        ext_mem_kb=args.ext_mem_kb,
        deterministic_rtc=args.rtc,
        use_gui=True if args.gui else None,
        max_frames=args.max_frames,
    )
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    itf_cp = data["checkpoints"]["itf_to_bios"]
    ipl_cp = data["checkpoints"]["ipl_entry"]
    print(f"Baseline written to: {args.out}")
    print(
        f"  [itf_to_bios] PC={itf_cp['pc']} (phys {itf_cp['phys_pc']}) "
        f"itf_bank={itf_cp['snapshot']['sys_io']['itf_bank']} "
        f"cycles={itf_cp['snapshot']['total_cycles']}"
    )
    print(
        f"  [ipl_entry]   PC={ipl_cp['pc']} (phys {ipl_cp['phys_pc']}) "
        f"boot_dev(0584)={ipl_cp['boot_device_0584']} "
        f"SS:SP={ipl_cp['stack']['ss']}:{ipl_cp['stack']['sp']} "
        f"cycles={ipl_cp['snapshot']['total_cycles']}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
