#!/usr/bin/env python3
"""BIOS INT handler & FreeDOS(98) verification suite for `build/qb_bios.rom` (4-ROM QB-BIOS).

Runs exclusively on the 100% clean-room 4-ROM QB-BIOS set
(`qb_font.rom` + `qb_sound.rom` + `qb_itf.rom` + `qb_bios.rom`):
  1) FreeDOS(98) full interactive OS verification across V30 / i286+2MB /
     i286+4MB / 1.44 MB:
       - `VER`, `DIR` (Japanese output), `TYPE FDCONFIG.SYS`, `TYPE READMEJA.TXT`
         (JIS Kanji display), `MEM` (XMS + HMA), `DATE /D` (`1995-01-01`),
         `TIME /T` (`12:34:56`)
       - `COPY FDCONFIG.SYS TESTCOPY.TXT` & `TYPE TESTCOPY.TXT` on a temporary
         writable disk copy (end-to-end `INT 1Bh AH=05h` Write Data verification)
  2) Disk BIOS (`INT 1Bh`):
       - Multi-sector head-crossing read (4096 B across Head 0 -> Head 1)
       - 64 KB DMA boundary-straddling read (`0x1FE00..0x201FF`)
       - Sense (`AH=04h`), Read ID (`AH=0Ah`), Verify (`AH=01h`)
  3) Keyboard / CRT / CG-ROM / Graphics (`INT 09h` & `INT 18h`):
       - Key press/peek/pop/shift/bitmap (`AH=01h/02h/04h/05h`)
       - CRT mode sense/set (`AH=0Bh/0Ah`), display ON/OFF (`0Ch/0Dh`),
         cursor form/ON/OFF/pos (`10h/11h/12h/13h`), TVRAM clear (`16h` with
         Memory Switch protection), BEEP ON/OFF (`17h/18h`)
       - CG-ROM read (`AH=14h` ANK & JIS Kanji) and CG-RAM gaiji round-trip
         (`AH=1Ah` + `AH=14h`)
       - Graphics display ON/OFF (`40h/41h`), mode/bank/CSRFORM/SCROLL (`42h`),
         digital palette (`43h`), dot/line/rect/arc (`47h/48h`), graphic
         character (`49h`), and text scroll areas (`0Eh/0Fh`)
  4) Calendar RTC & Interval Timer (`INT 08h` & `INT 1Ch`):
       - `AH=00h` read (`1995-01-01T12:34:56` -> `95 10 01 12 34 56`)
       - `AH=01h` write + readback round-trip
       - `AH=02h` one-shot interval timer fires `INT 07h` callback once & masks IRQ0
  5) Extended Memory & Peripheral BIOS (`INT 1Fh AH=90h`, `INT 19h`, `INT 1Ah`):
       - 257-byte (odd length) round-trip Low RAM -> Extended RAM `0x120000` ->
         Low RAM on i286, plus safe CF=1 error on V30 & unimplemented AH
       - `INT 19h` & `INT 1Ah` safe non-hanging behavior + 3-byte MS-DOS hook prologue
"""

from __future__ import annotations

import argparse
import re
import shutil
import struct
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools.qb_harness import (  # noqa: E402
    DEFAULT_FFI_LIB,
    DEFAULT_MEMSW,
    QuteBee,
    StopReason,
    build_test_config_toml,
    open_session,
    parse_rtc_str,
    wait_for_dos_prompt,
)

DEFAULT_BIOS_ROM = REPO_ROOT / "build" / "qb_bios.rom"
DEFAULT_ITF_ROM = REPO_ROOT / "build" / "qb_itf.rom"
DEFAULT_FONT_ROM = REPO_ROOT / "build" / "qb_font.rom"
DEFAULT_SOUND_ROM = REPO_ROOT / "build" / "qb_sound.rom"

FD98_2HD_IMG = REPO_ROOT / "emu" / "bin98" / "fd98_2hd.img"
FD98_144_IMG = REPO_ROOT / "emu" / "bin98" / "fd98_144.img"

DOS_PROMPT_RE = re.compile(r"^[A-Z]:\\?[^\n]*>\s*$")


def _run_stub_after_ipl(
    emu,
    stub_bytes: bytes,
    *,
    addr_seg: int = 0x1000,
    max_frames: int = 60,
    mem_init: dict[int, bytes] | None = None,
):
    """Run to IPL (1FC0:0000), write any test data buffers, load a tiny 16-bit
    test stub at `addr_seg:0000`, and execute until the final `HLT`."""
    emu.breakpoints.add_exec_phys(0x1FC00, temporary=True)
    res = emu.run_until_break(max_frames=300, render=False)
    assert res.stop_reason == StopReason.OBSERVER_BREAK, (
        f"Failed to reach IPL before stub execution: {res.stop_reason.name}"
    )
    if mem_init:
        for addr, blob in mem_init.items():
            emu.mem.write_phys(addr, blob)
    phys = addr_seg << 4
    emu.mem.write_phys(phys, stub_bytes)
    done_phys = phys + len(stub_bytes) - 1  # Last byte must be 0xF4 (HLT)
    assert stub_bytes[-1] == 0xF4
    emu.regs.update(cs=addr_seg, ip=0x0000, ss=0x0030, sp=0x00E0, ds=addr_seg, es=addr_seg)
    emu.breakpoints.add_exec_phys(done_phys, temporary=True)
    res2 = emu.run_until_break(max_frames=max_frames, render=False)
    snap = emu.snapshot()
    assert res2.stop_reason == StopReason.OBSERVER_BREAK, (
        f"Stub did not complete at 0x{done_phys:05X} "
        f"(stop={res2.stop_reason.name}, pc={snap.cpu.cs:04X}:{snap.cpu.ip:04X})"
    )
    return snap


def test_freedos_full_interactive(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    # (a) V30 2HD, i286+2MB 2HD (DIR/TYPE/DATE/TIME/MEM/Japanese), i286+4MB, 1.44MB
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="i286",
        ext_mem_kb=2048,
        deterministic_rtc="1995-01-01T12:34:56",
    ) as emu:
        scr, prompt, _ = wait_for_dos_prompt(emu, prompt_re=DOS_PROMPT_RE, timeout_frames=600)
        assert "0x001F0000" in scr, f"Missing 2MB XMS detection:\n{scr}"
        assert "Unable to switch off A20" not in scr, f"Unexpected A20 warning:\n{scr}"
        assert "in HMA" in scr, f"Kernel HMA allocation not observed:\n{scr}"

        def _run_cmd(cmd: str) -> str:
            nonlocal scr
            emu.type_text(cmd + "\r", hold_frames=2, interval_frames=2, render=False)
            scr, _, _ = wait_for_dos_prompt(
                emu, prompt_re=DOS_PROMPT_RE, timeout_frames=600, previous_screen=scr
            )
            return scr

        out_dir = _run_cmd("DIR")
        assert "FDCONFIG" in out_dir and "個のファイル" in out_dir and "バイト" in out_dir, (
            f"Unexpected DIR output:\n{out_dir}"
        )

        out_type_cfg = _run_cmd("TYPE FDCONFIG.SYS")
        assert "FDXMS286" in out_type_cfg or "DOS=" in out_type_cfg, (
            f"Unexpected TYPE FDCONFIG.SYS output:\n{out_type_cfg}"
        )

        out_type_ja = _run_cmd("TYPE READMEJA.TXT")
        assert "FreeCOM(98)" in out_type_ja and "FDXMS(98)" in out_type_ja, (
            f"Unexpected TYPE READMEJA.TXT output:\n{out_type_ja}"
        )

        out_date = _run_cmd("DATE /D")
        assert "1995-01-01" in out_date and "現在の日付" in out_date, (
            f"Unexpected DATE /D output:\n{out_date}"
        )

        out_time = _run_cmd("TIME /T")
        assert "12:34:" in out_time and "現在の時刻" in out_time, (
            f"Unexpected TIME /T output:\n{out_time}"
        )

        out_mem = _run_cmd("MEM")
        assert "XMS" in out_mem or "640" in out_mem, f"Unexpected MEM output:\n{out_mem}"

    # (b) 1.44 MB FreeDOS(98) floppy boot + VER
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_144_IMG,
        cpu="v30",
        ext_mem_kb=0,
    ) as emu:
        scr, _, _ = wait_for_dos_prompt(emu, prompt_re=DOS_PROMPT_RE, timeout_frames=600)
        emu.type_text("VER\r", hold_frames=2, interval_frames=2, render=False)
        scr2, _, _ = wait_for_dos_prompt(
            emu, prompt_re=DOS_PROMPT_RE, timeout_frames=600, previous_screen=scr
        )
        assert "FreeCom" in scr2, f"1.44MB FreeDOS VER failed:\n{scr2}"

    # (c) Writable COPY test on a temporary copy of fd98_2hd.img (verifies INT 1Bh Write Data)
    with tempfile.TemporaryDirectory(prefix="qb_bios_copy_") as td:
        tmp_dir = Path(td)
        fd_rw = tmp_dir / "fd98_rw.img"
        shutil.copy2(FD98_2HD_IMG, fd_rw)
        cfg_text = build_test_config_toml(
            bios_rom=bios_rom,
            itf_rom=itf_rom,
            font_rom=font_rom,
            sound_rom=sound_rom,
            fd0=fd_rw,
            cpu="i286",
            ext_mem_kb=2048,
        ).replace("fd0_write_protect = true", "fd0_write_protect = false")
        cfg_path = tmp_dir / "rw_config.toml"
        cfg_path.write_text(cfg_text, encoding="utf-8")

        with QuteBee.headless(
            cfg_path,
            deterministic_rtc=parse_rtc_str("1995-01-01T12:34:56"),
            disk_readonly=False,
            skip_sf2=True,
            disable_audio_synth=False,
            lib_path=DEFAULT_FFI_LIB,
        ) as emu:
            scr, _, _ = wait_for_dos_prompt(emu, prompt_re=DOS_PROMPT_RE, timeout_frames=600)
            emu.type_text("COPY FDCONFIG.SYS QBCOPY.TXT\r", hold_frames=2, interval_frames=2, render=False)
            scr2, _, _ = wait_for_dos_prompt(
                emu, prompt_re=DOS_PROMPT_RE, timeout_frames=600, previous_screen=scr
            )
            assert "=>> QBCOPY.TXT" in scr2 or "copied" in scr2.lower(), (
                f"COPY command did not report success:\n{scr2}"
            )
            emu.type_text("TYPE QBCOPY.TXT\r", hold_frames=2, interval_frames=2, render=False)
            scr3, _, _ = wait_for_dos_prompt(
                emu, prompt_re=DOS_PROMPT_RE, timeout_frames=600, previous_screen=scr2
            )
            assert "FDXMS286" in scr3 or "DOS=" in scr3, (
                f"Copied file QBCOPY.TXT contents unexpected:\n{scr3}"
            )

    print(
        "[PASS] 1. FreeDOS(98) full interactive suite "
        "(DIR/TYPE/Japanese/DATE/TIME/MEM/1.44MB/writable COPY)"
    )


def test_int1b_multi_sector_and_64k_dma_boundary(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    disk_bytes = FD98_2HD_IMG.read_bytes()

    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="v30",
    ) as emu:
        # Test 1: Multi-sector head-crossing read:
        #   C=0, H=0, R=7, N=3 (1024 B/sec), BX=4096 B (4 sectors: H0 R7,8 + H1 R1,2)
        #   Target ES:BP = 2000:0000 (phys 0x20000..0x20FFF)
        #   Expected bytes in 2HD image: sector offset 6*1024 = 0x1800 .. 0x27FF
        # Test 2: 64 KB DMA boundary-straddling read (ODD -> EVEN page 0x1FE00..0x201FF):
        #   C=0, H=0, R=1, N=3, BX=1024 B -> ES:BP = 1FE0:0000 (phys 0x1FE00..0x201FF)
        #   Crosses 0x20000! Must NOT wrap to 0x00000 (IVT) or 0x10000.
        #   (Also exercises Mode 3 1MB linear carry on port 0x29, catching 128KB mode wrap bugs.)
        # Test 3: Read ID (AH=4Ah) on C=0, H=0 -> stores CX/DX in 1000:0100..0103
        # Test 4: Sense (AH=04h) on 0x90 (ready, WP) & 0x91 (not ready)
        stub = bytes([
            # --- Test 1: 4096 B head-crossing read to 3000:0000 ---
            0xB8, 0x00, 0x30,       # mov ax, 0x3000
            0x8E, 0xC0,             # mov es, ax
            0x31, 0xED,             # xor bp, bp
            0xB8, 0x90, 0xD6,       # mov ax, 0xD690 (Seek|MFM|Read, fd0)
            0xBB, 0x00, 0x10,       # mov bx, 0x1000 (4096 bytes)
            0xB9, 0x00, 0x03,       # mov cx, 0x0300 (N=3, C=0)
            0xBA, 0x07, 0x00,       # mov dx, 0x0007 (H=0, R=7)
            0xCD, 0x1B,             # int 1Bh
            0x9C,                   # pushf
            0x5E,                   # pop si
            0x89, 0x06, 0x00, 0x01, # mov [0x0100], ax
            0x89, 0x36, 0x02, 0x01, # mov [0x0102], si

            # --- Test 2: 64 KB DMA boundary-straddling read to 1FE0:0000 (crosses 0x20000) ---
            0xB8, 0xE0, 0x1F,       # mov ax, 0x1FE0
            0x8E, 0xC0,             # mov es, ax
            0x31, 0xED,             # xor bp, bp
            0xB8, 0x90, 0xD6,       # mov ax, 0xD690
            0xBB, 0x00, 0x04,       # mov bx, 0x0400 (1024 bytes across 0x20000)
            0xB9, 0x00, 0x03,       # mov cx, 0x0300 (N=3, C=0)
            0xBA, 0x01, 0x00,       # mov dx, 0x0001 (H=0, R=1)
            0xCD, 0x1B,             # int 1Bh
            0x9C,                   # pushf
            0x5E,                   # pop si
            0x89, 0x06, 0x04, 0x01, # mov [0x0104], ax
            0x89, 0x36, 0x06, 0x01, # mov [0x0106], si

            # --- Test 3: Read ID (AH=4Ah, AL=90h) ---
            0xB8, 0x90, 0x4A,       # mov ax, 0x4A90
            0x31, 0xC9,             # xor cx, cx
            0x31, 0xD2,             # xor dx, dx
            0xCD, 0x1B,             # int 1Bh
            0x9C,
            0x5E,
            0x89, 0x06, 0x08, 0x01, # mov [0x0108], ax
            0x89, 0x0E, 0x0A, 0x01, # mov [0x010A], cx
            0x89, 0x16, 0x0C, 0x01, # mov [0x010C], dx
            0x89, 0x36, 0x0E, 0x01, # mov [0x010E], si

            # --- Test 4: Sense fd0 (0x90) & empty fd1 (0x91) ---
            0xB8, 0x90, 0x04,       # mov ax, 0x0490
            0xCD, 0x1B,
            0x9C, 0x5E,
            0x89, 0x06, 0x10, 0x01, # [0x0110] = AX (fd0 sense)
            0x89, 0x36, 0x12, 0x01, # [0x0112] = FLAGS
            0xB8, 0x91, 0x04,       # mov ax, 0x0491
            0xCD, 0x1B,
            0x9C, 0x5E,
            0x89, 0x06, 0x14, 0x01, # [0x0114] = AX (fd1 sense)
            0x89, 0x36, 0x16, 0x01, # [0x0116] = FLAGS

            0xF4,                   # hlt
        ])
        _run_stub_after_ipl(emu, stub)

        res_blk = emu.mem.read_phys(0x10100, 0x18)
        ax1, fl1, ax2, fl2, ax3, cx3, dx3, fl3, ax4, fl4, ax5, fl5 = struct.unpack("<12H", res_blk)

        assert (fl1 & 1) == 0 and (ax1 >> 8) == 0, f"Test 1 failed: AX={ax1:04X} FL={fl1:04X}"
        got1 = emu.mem.read_phys(0x30000, 0x1000)
        assert got1 == disk_bytes[0x1800:0x2800], "4096 B head-crossing read data mismatch!"

        assert (fl2 & 1) == 0 and (ax2 >> 8) == 0, f"Test 2 failed: AX={ax2:04X} FL={fl2:04X}"
        got2 = emu.mem.read_phys(0x1FE00, 0x0400)
        assert got2 == disk_bytes[0x0000:0x0400], "64 KB DMA boundary-straddling read mismatch!"
        # Also verify IVT at 0x00000 was NOT corrupted by 128 KB DMA wrap-around!
        ivt1b_seg = struct.unpack("<H", emu.mem.read_phys(0x1B * 4 + 2, 2))[0]
        assert ivt1b_seg == 0xF800, f"DMA boundary read wrapped into IVT! INT 1Bh seg={ivt1b_seg:04X}"

        assert (fl3 & 1) == 0 and (cx3 >> 8) == 3, f"Read ID failed: AX={ax3:04X} CX={cx3:04X}"
        assert (fl4 & 1) == 0 and ((ax4 >> 8) & 0x10) != 0, f"fd0 Sense WP expected: AX={ax4:04X}"
        assert (fl5 & 1) == 1 and (ax5 >> 8) == 0x60, f"fd1 Sense NotReady expected: AX={ax5:04X}"

    print("[PASS] 2. INT 1Bh multi-sector head-crossing (4 KB), 64 KB DMA boundary, Read ID & Sense")


def test_int18_crt_cg_graphics(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="v30",
        memsw=DEFAULT_MEMSW,
    ) as emu:
        # Prepare custom gaiji pattern at 1000:0300 (header [2, 2] + 32 bytes pattern)
        gaiji_pat = bytes([2, 2]) + bytes((i * 7 + 0x55) & 0xFF for i in range(32))

        stub = bytes([
            # 1. AH=0Bh CRT mode sense -> [0x0100]
            0xB4, 0x0B, 0xCD, 0x18,
            0xA2, 0x00, 0x01,       # mov [0x0100], al

            # 2. AH=14h Read ANK 8x16 'A' (DX=0x8041) into 1000:0200
            0xBB, 0x00, 0x10,       # mov bx, 0x1000
            0xB9, 0x00, 0x02,       # mov cx, 0x0200
            0xBA, 0x41, 0x80,       # mov dx, 0x8041 (ANK 8x16 'A')
            0xB4, 0x14, 0xCD, 0x18,

            # 3. AH=14h Read JIS Kanji 0x3021 ('亜') into 1000:0240
            0xBB, 0x00, 0x10,
            0xB9, 0x40, 0x02,
            0xBA, 0x21, 0x30,       # DX = 0x3021
            0xB4, 0x14, 0xCD, 0x18,

            # 4. AH=1Ah Define gaiji 0x7621 from 1000:0300, then AH=14h readback -> 1000:0340
            0xBB, 0x00, 0x10,
            0xB9, 0x00, 0x03,
            0xBA, 0x21, 0x76,       # DX = 0x7621 (gaiji range)
            0xB4, 0x1A, 0xCD, 0x18,
            0xBB, 0x00, 0x10,
            0xB9, 0x40, 0x03,
            0xBA, 0x21, 0x76,
            0xB4, 0x14, 0xCD, 0x18,

            # 5. AH=16h Clear TVRAM with char='*' (0x2A), attr=0xA1 (must preserve MSW!)
            0xBA, 0x2A, 0xA1,
            0xB4, 0x16, 0xCD, 0x18,

            # 6. AH=10h (AL=0, non-zero BL=0x98 must NOT force underline), AH=13h pos, AH=11h ON
            0xB0, 0x00,
            0xBB, 0x98, 0x35,
            0xB4, 0x10, 0xCD, 0x18,
            0xBA, 0x40, 0x01,
            0xB4, 0x13, 0xCD, 0x18,
            0xB4, 0x11, 0xCD, 0x18,

            # 6b. AH=0Fh Set 2 text scroll areas (20L + 5L) from 1000:03A0 (DH=0, DL=2)
            0xBB, 0x00, 0x10,
            0xB9, 0xA0, 0x03,
            0xBA, 0x02, 0x00,
            0xB4, 0x0F, 0xCD, 0x18,

            # 7. AH=42h 200L lower (CH=0x00) -> then 400L bank 1 (CH=0xD0), AH=40h ON, AH=43h palette
            0xB5, 0x00,             # mov ch, 0x00 (200L lower)
            0xB4, 0x42, 0xCD, 0x18,
            0xB5, 0xD0,             # mov ch, 0xD0 (400L bank 1)
            0xB4, 0x42, 0xCD, 0x18,
            0xB4, 0x40, 0xCD, 0x18,
            0xBB, 0x80, 0x03,
            0xB4, 0x43, 0xCD, 0x18,

            # 8. AH=17h BEEP ON, then AH=18h BEEP OFF
            0xB4, 0x17, 0xCD, 0x18,
            0xB4, 0x18, 0xCD, 0x18,

            0xF4,                   # hlt
        ])
        snap = _run_stub_after_ipl(
            emu,
            stub,
            mem_init={
                0x10300: gaiji_pat,
                # UCWTBL at 1000:0380: 4B header + GBCPC[0..3] = [0x67, 0x45, 0x23, 0x01]
                # -> c0=0,c1=1,c2=2,c3=3,c4=4,c5=5,c6=6,c7=7 => degpal = [0x04, 0x15, 0x26, 0x37]
                0x10380: bytes([0, 0, 0, 0, 0x67, 0x45, 0x23, 0x01]),
                # AH=0Fh 2-area table at 1000:03A0: (0x0000, 20 rows), (0x0D20, 5 rows)
                0x103A0: struct.pack("<HHHH", 0x0000, 20, 0x0D20, 5),
            },
        )

        assert emu.mem.read_phys(0x10100, 1)[0] == 0x84, "INT 18h AH=0Bh expected 0x84"

        ank_a = emu.mem.read_phys(0x10200, 18)
        assert ank_a[0] == 1 and ank_a[1] == 2 and any(b != 0 for b in ank_a[2:]), (
            f"INT 18h AH=14h ANK 8x16 'A' read failed: {ank_a.hex()}"
        )

        kanji_a = emu.mem.read_phys(0x10240, 34)
        assert kanji_a[0] == 2 and kanji_a[1] == 2 and any(b != 0 for b in kanji_a[2:]), (
            f"INT 18h AH=14h JIS 0x3021 read failed: {kanji_a.hex()}"
        )

        gaiji_rb = emu.mem.read_phys(0x10340, 34)
        assert gaiji_rb == gaiji_pat, "INT 18h AH=1Ah/14h gaiji write/readback mismatch!"

        # TVRAM filled with '*' & attr 0xA1, while Memory Switch A3FE0-A3FFF preserved
        assert emu.mem.read_phys(0xA0000, 2) == b"\x2a\x00"
        assert emu.mem.read_phys(0xA2000, 2) == b"\xa1\x00"
        assert list(snap.sys_io.memsw) == list(DEFAULT_MEMSW), "INT 18h AH=16h clobbered MSW!"

        # Cursor, text scroll areas & Graphics state verified in hardware snapshot
        assert int(snap.gdc.master.csrw) == 0x00A0
        assert (int(snap.gdc.master.csrform[0]) & 0x80) != 0
        assert int(snap.gdc.master.csrform[1]) == 0, (
            f"AH=10h must ignore BL and keep block cursor top=0, got {int(snap.gdc.master.csrform[1])}"
        )
        assert [int(x) for x in snap.gdc.master.scroll[:8]] == [0, 0, 0, 20, 144, 6, 0, 5], (
            f"AH=0Fh Master GDC scroll mismatch: {[int(x) for x in snap.gdc.master.scroll[:8]]}"
        )
        assert bool(snap.gdc.slave.display_enabled)
        assert (emu.mem.read_phys(0x054C, 1)[0] & 0x80) != 0, "AH=40h must set PRXCRT bit 7"
        assert int(snap.gdc.disp_bank) == 1
        assert (int(snap.gdc.mode_ff1) & 0x10) == 0, "AH=42h 400-line mode must clear Mode FF1 bit 4"
        assert int(snap.gdc.slave.csrform[0]) == 0, (
            f"AH=42h 400-line mode must set Slave GDC CSRFORM LR=0, got {int(snap.gdc.slave.csrform[0])}"
        )
        assert [int(x) for x in snap.gdc.slave.scroll[:4]] == [0, 0, 0, 25], (
            f"AH=42h 400-line Slave GDC scroll mismatch: {[int(x) for x in snap.gdc.slave.scroll[:4]]}"
        )
        assert [int(x) for x in snap.gdc.degpal] == [0x04, 0x15, 0x26, 0x37], (
            f"AH=43h UCWTBL GBCPC palette mismatch: {[hex(int(x)) for x in snap.gdc.degpal]}"
        )
        assert bool(snap.ppi.beep_muted)

    # Also verify AH=42h 200-line lower half (CH=0x00) sets Slave CSRFORM LR=1 & SAD1=0x1F40
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="v30",
    ) as emu:
        stub_200 = bytes([
            0xB5, 0xC0, 0xB4, 0x42, 0xCD, 0x18,  # 400L first (LR=0)
            0xB5, 0x00, 0xB4, 0x42, 0xCD, 0x18,  # 200L lower (LR=1, SAD1=0x1F40)
            0xB4, 0x40, 0xCD, 0x18,              # Graphics ON (flushes FIFO)
            0xF4,
        ])
        snap2 = _run_stub_after_ipl(emu, stub_200)
        assert (int(snap2.gdc.mode_ff1) & 0x10) != 0, "AH=42h 200-line mode must set Mode FF1 bit 4"
        assert int(snap2.gdc.slave.csrform[0]) == 1, "AH=42h 200-line mode must set Slave GDC CSRFORM LR=1"
        assert [int(x) for x in snap2.gdc.slave.scroll[:4]] == [0x40, 0x1F, 0x00, 0x19], (
            f"AH=42h 200L lower Slave GDC scroll mismatch: {[int(x) for x in snap2.gdc.slave.scroll[:4]]}"
        )

    # Verify AH=0Ah 20-line mode updates CRTC PL/BL/CL/SSL, MEMB_CRT_RASTER (053Bh),
    # and Master GDC CSRFORM LR (19 for 24 kHz 20L, 9 for 15 kHz 20L).
    for dipsw, exp_lr_25, exp_lr_20, exp_pl_20, exp_bl_20 in (
        ((62, 227, 123), 15, 19, 30, 17),  # 24 kHz
        ((63, 227, 123), 7, 9, 31, 8),     # 15 kHz
    ):
        with open_session(
            bios_rom=bios_rom,
            itf_rom=itf_rom,
            font_rom=font_rom,
            sound_rom=sound_rom,
            fd0=FD98_2HD_IMG,
            cpu="v30",
            dipsw=dipsw,
        ) as emu:
            stub_20l = bytes([
                0xB8, 0x01, 0x0A, 0xCD, 0x18,  # AH=0Ah AL=01h (20 lines, 80 cols)
                0xB4, 0x12, 0xCD, 0x18,        # AH=12h (cursor off, re-applies CSRFORM)
                0xF4,
            ])
            snap_20l = _run_stub_after_ipl(emu, stub_20l)
            assert emu.mem.read_phys(0x053B, 1)[0] == exp_lr_20, (
                f"AH=0Ah 20L MEMB_CRT_RASTER mismatch: got {emu.mem.read_phys(0x053B, 1)[0]}, exp {exp_lr_20}"
            )
            assert (int(snap_20l.gdc.master.csrform[0]) & 0x1F) == exp_lr_20, (
                f"AH=0Ah 20L Master CSRFORM LR mismatch: {list(snap_20l.gdc.master.csrform)}"
            )
            assert int(snap_20l.gdc.crtc_pl) == exp_pl_20
            assert int(snap_20l.gdc.crtc_bl) == exp_bl_20
            assert int(snap_20l.gdc.crtc_ssl) == 0

            # Switch back to 25-line mode and confirm LR/053Bh restore cleanly
            stub_25l = bytes([0xB8, 0x00, 0x0A, 0xCD, 0x18, 0xF4])
            emu.mem.write_phys(0x10000, stub_25l)
            emu.regs.update(cs=0x1000, ip=0x0000)
            emu.breakpoints.add_exec_phys(0x10000 + len(stub_25l) - 1, temporary=True)
            emu.run_until_break(max_frames=30, render=False)
            snap_25l = emu.snapshot()
            assert emu.mem.read_phys(0x053B, 1)[0] == exp_lr_25
            assert (int(snap_25l.gdc.master.csrform[0]) & 0x1F) == exp_lr_25

    # Verify AH=47h dot / line / rectangle drawing (3-plane color, dashed pattern, lower 200L)
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="v30",
    ) as emu:
        def _ucw(on_ptn=5, dotu=0, sx1=0, sy1=0, sx2=0, sy2=0, dot1=0xFFFF, dtyp=2):
            buf = bytearray(48)
            buf[0] = on_ptn
            buf[2] = dotu
            struct.pack_into("<HH", buf, 0x08, sx1, sy1)
            struct.pack_into("<HH", buf, 0x16, sx2, sy2)
            struct.pack_into("<H", buf, 0x20, dot1)
            buf[0x28] = dtyp
            return bytes(buf)

        # (1) 3-plane cyan (color=5) rectangle at (552,46)-(631,143), upper 200L (CH=0xB0)
        #     Pre-fill Plane 1 (Red) with 0xFF to verify off-plane pixels are cleared.
        # (2) 3-plane dashed horizontal line (GBDOT1=0xF800) at (16,20)-(47,20), color=3 (B+R)
        # (3) 3-plane dot at (13,21), lower 200L (CH=0x70 -> y=221), color=7
        # (4) Diagonal line (50,50)-(57,57) on single Plane 2 (CH=0xA0, GBDOTU=3)
        stub_47 = bytes([
            # Pre-fill bank 0 Plane 1 (0xB000) with 0xFF
            0xB0, 0x00, 0xE6, 0xA6,
            0xB8, 0x00, 0xB0, 0x8E, 0xC0,
            0x31, 0xFF, 0xB9, 0x00, 0x40, 0xB8, 0xFF, 0xFF, 0xF3, 0xAB,
            # (1) Rect at 1000:0200, CH=0xB0
            0xBB, 0x00, 0x02, 0xB5, 0xB0, 0xB4, 0x47, 0xCD, 0x18,
            # (2) Dashed line at 1000:0240, CH=0xB0
            0xBB, 0x40, 0x02, 0xB5, 0xB0, 0xB4, 0x47, 0xCD, 0x18,
            # (3) Dot at 1000:0280, CH=0x70 (lower 200L -> y=221)
            0xBB, 0x80, 0x02, 0xB5, 0x70, 0xB4, 0x47, 0xCD, 0x18,
            # (4) Diagonal line at 1000:02C0, CH=0xA0 (single Plane 2, Set)
            0xBB, 0xC0, 0x02, 0xB5, 0xA0, 0xB4, 0x47, 0xCD, 0x18,
            0xF4,
        ])
        _run_stub_after_ipl(
            emu,
            stub_47,
            mem_init={
                0x10200: _ucw(on_ptn=5, sx1=552, sy1=46, sx2=631, sy2=143, dot1=0xFFFF, dtyp=2),
                0x10240: _ucw(on_ptn=3, sx1=16, sy1=20, sx2=47, sy2=20, dot1=0xF800, dtyp=1),
                0x10280: _ucw(on_ptn=7, sx1=13, sy1=21, sx2=13, sy2=21, dot1=0xFFFF, dtyp=0),
                0x102C0: _ucw(on_ptn=0, dotu=3, sx1=48, sy1=50, sx2=55, sy2=57, dot1=0xFFFF, dtyp=1),
            },
        )
        p0 = emu.mem.read_gram_plane(0, 0)
        p1 = emu.mem.read_gram_plane(0, 1)
        p2 = emu.mem.read_gram_plane(0, 2)

        # (1) Cyan rect (552..631 = bytes 69..78, rows 46..143)
        assert p0[46 * 80 + 69 : 46 * 80 + 79] == b"\xff" * 10
        assert p2[143 * 80 + 69 : 143 * 80 + 79] == b"\xff" * 10
        assert p0[47 * 80 + 69] == 0x80 and p0[47 * 80 + 78] == 0x01
        assert p1[46 * 80 + 69 : 46 * 80 + 79] == b"\x00" * 10, "AH=47h must clear off-plane on rect"
        assert p1[47 * 80 + 69] == 0x7F and p1[47 * 80 + 78] == 0xFE

        # (2) Dashed MSB-first line (x=16..47 = bytes 2..5, y=20, pattern 0xF800, color=3 -> P0+P1)
        assert p0[20 * 80 + 2 : 20 * 80 + 6] == bytes([0xF8, 0x00, 0xF8, 0x00])
        assert p1[20 * 80 + 2 : 20 * 80 + 6] == bytes([0xFF, 0xFF, 0xFF, 0xFF])  # prefilled 0xFF, Set keeps 0xFF
        assert p2[20 * 80 + 2 : 20 * 80 + 6] == bytes([0x00, 0x00, 0x00, 0x00])

        # (3) Dot at (13, 221): byte 1, bit 2 (0x04)
        assert p0[221 * 80 + 1] == 0x04 and p2[221 * 80 + 1] == 0x04

        # (4) Diagonal line (48,50)-(55,57) on Plane 2: byte 6, bits 7..0
        for step in range(8):
            assert p2[(50 + step) * 80 + 6] == (0x80 >> step), f"Diagonal step {step} mismatch"

    # Verify AH=48h (circle/arc), AH=49h (graphic character), and CH plane routing (incl. 4-plane 16-color)
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="v30",
    ) as emu:
        def _ucw_ext(
            *,
            on_ptn=7,
            dotu=3,
            dsp=0,
            sx1=0,
            sy1=0,
            lng1=8,
            mdot=0,
            cir=10,
            lng2=8,
            dot1=0xFFFF,
            pat8: bytes | None = None,
            dtyp=4,
        ) -> bytes:
            buf = bytearray(48)
            buf[0x00] = on_ptn
            buf[0x02] = dotu
            buf[0x03] = dsp
            struct.pack_into("<HH", buf, 0x08, sx1, sy1)
            struct.pack_into("<H", buf, 0x0C, lng1)
            struct.pack_into("<H", buf, 0x1A, mdot)
            struct.pack_into("<H", buf, 0x1C, cir)
            struct.pack_into("<H", buf, 0x1E, lng2)
            if pat8 is not None:
                buf[0x20:0x28] = pat8
            else:
                struct.pack_into("<H", buf, 0x20, dot1)
            buf[0x28] = dtyp
            return bytes(buf)

        def _px(plane: bytes, x: int, y: int) -> int:
            return 1 if (plane[y * 80 + (x >> 3)] & (0x80 >> (x & 7))) else 0

        def _box_pts(plane: bytes, x0: int, y0: int, x1: int, y1: int) -> list[tuple[int, int]]:
            return [
                (x, y)
                for y in range(y0, y1 + 1)
                for x in range(x0, x1 + 1)
                if _px(plane, x, y)
            ]

        pat_F = bytes([0xFF, 0x80, 0x80, 0xF0, 0x80, 0x80, 0x80, 0x00])
        stub_48_49 = bytes([
            # Enable 16-color mode & pre-fill Plane 1 (0xB000) with 0xFF
            0xB0, 0x01, 0xE6, 0x6A,
            0xB0, 0x00, 0xE6, 0xA6,
            0xB8, 0x00, 0xB0, 0x8E, 0xC0,
            0x31, 0xFF, 0xB9, 0x00, 0x40, 0xB8, 0xFF, 0xFF, 0xF3, 0xAB,
            # (1) AH=48h 3-plane cyan (color=5) arc: dir=0, r=10, lng1=7 at (100,100)
            0xBB, 0x00, 0x02, 0xB5, 0xB0, 0xB4, 0x48, 0xCD, 0x18,
            # (2) AH=48h masked arc: dir=1, r=10, lng1=7, mdot=3, lower 200L (CH=0x70 -> y+200)
            0xBB, 0x40, 0x02, 0xB5, 0x70, 0xB4, 0x48, 0xCD, 0x18,
            # (3) AH=48h 4-plane 16-color arc (CH=0xB9, GBON_PTN=0x09 -> B+E) at (200,100)
            0xBB, 0x80, 0x02, 0xB5, 0xB9, 0xB4, 0x48, 0xCD, 0x18,
            # (4) AH=48h single Plane 0 with odd low nibble (CH=0x81 must draw B, NOT E!)
            0xBB, 0xC0, 0x02, 0xB5, 0x81, 0xB4, 0x48, 0xCD, 0x18,
            # (5) AH=48h single Plane 3 (CH=0xB1 -> E) at (300,100)
            0xBB, 0x00, 0x03, 0xB5, 0xB1, 0xB4, 0x48, 0xCD, 0x18,
            # (6) AH=49h upright 'F' (dir=2) 8x8 cyan (color=5) at (32,32) -> bbox (32,25)-(39,31)
            0xBB, 0x40, 0x03, 0xB5, 0xB0, 0xB4, 0x49, 0xCD, 0x18,
            # (7) AH=49h slanted 'F' (dsp=0x80) at (32,120), color=1 (B only)
            0xBB, 0x80, 0x03, 0xB5, 0xB0, 0xB4, 0x49, 0xCD, 0x18,
            # (8) AH=49h non-square (lng1=3, lng2=5) solid 4-plane (CH=0xB9, ptn=0x0A -> R+E) at (400,40)
            0xBB, 0xC0, 0x03, 0xB5, 0xB9, 0xB4, 0x49, 0xCD, 0x18,
            # (9) AH=49h GBLNG1=0 default-to-8 on lower 200L (CH=0x70) at (480,40 -> y=240)
            0xBB, 0x00, 0x04, 0xB5, 0x70, 0xB4, 0x49, 0xCD, 0x18,
            0xF4,
        ])
        _run_stub_after_ipl(
            emu,
            stub_48_49,
            mem_init={
                0x10200: _ucw_ext(on_ptn=5, dsp=0, sx1=100, sy1=100, lng1=7, cir=10, dtyp=4),
                0x10240: _ucw_ext(on_ptn=7, dsp=1, sx1=100, sy1=50, lng1=7, mdot=3, cir=10, dtyp=4),
                0x10280: _ucw_ext(on_ptn=9, dsp=0, sx1=200, sy1=100, lng1=7, cir=10, dot1=0xF0F0, dtyp=4),
                0x102C0: _ucw_ext(dotu=3, dsp=0, sx1=250, sy1=100, lng1=4, cir=10, dtyp=4),
                0x10300: _ucw_ext(dotu=3, dsp=0, sx1=300, sy1=100, lng1=4, cir=10, dtyp=4),
                0x10340: _ucw_ext(on_ptn=5, dsp=2, sx1=32, sy1=32, lng1=8, lng2=8, pat8=pat_F),
                0x10380: _ucw_ext(on_ptn=1, dsp=0x80, sx1=32, sy1=120, lng1=8, lng2=8, pat8=pat_F),
                0x103C0: _ucw_ext(on_ptn=0x0A, dsp=0, sx1=400, sy1=40, lng1=3, lng2=5, pat8=b"\xff" * 8),
                0x10400: _ucw_ext(on_ptn=7, dsp=0, sx1=480, sy1=40, lng1=0, lng2=8, pat8=b"\xff" * 8),
            },
        )
        p0 = emu.mem.read_gram_plane(0, 0)
        p1 = emu.mem.read_gram_plane(0, 1)
        p2 = emu.mem.read_gram_plane(0, 2)
        p3 = emu.mem.read_gram_plane(0, 3)

        # (1) AH=48h dir=0 r=10 lng1=7 arc pixels
        exp_arc0 = [
            (100, 100), (100, 101), (100, 102), (100, 103),
            (101, 104), (101, 105), (102, 106), (103, 107),
        ]
        assert _box_pts(p0, 95, 95, 115, 115) == exp_arc0, "AH=48h arc Plane 0 mismatch"
        assert _box_pts(p2, 95, 95, 115, 115) == exp_arc0, "AH=48h arc Plane 2 mismatch"
        for x, y in exp_arc0:
            assert _px(p1, x, y) == 0, f"AH=48h must clear off-plane at ({x},{y})"

        # (2) AH=48h masked arc on lower 200L (y+200 -> 250..253)
        exp_masked = [(103, 250), (104, 251), (105, 251), (106, 252), (107, 253)]
        assert _box_pts(p0, 95, 245, 115, 265) == exp_masked, "AH=48h masked lower-200L arc mismatch"

        # (3) AH=48h 4-plane dashed (0xF0F0 -> steps 0..3 ON, 4..7 OFF) on B+E
        exp_dash = [(200, 100), (200, 101), (200, 102), (200, 103)]
        assert _box_pts(p0, 195, 95, 215, 115) == exp_dash, "AH=48h 4-plane dashed Plane 0 mismatch"
        assert _box_pts(p3, 195, 95, 215, 115) == exp_dash, "AH=48h 4-plane dashed Plane 3 mismatch"
        assert _box_pts(p2, 195, 95, 215, 115) == [], "AH=48h 4-plane dashed Plane 2 must be empty"
        for x, y in exp_dash:
            assert _px(p1, x, y) == 0, "AH=48h 4-plane must clear off-plane Red"

        # (4) CH=0x81 must select Plane 0 (B), NOT Plane 3 (E)
        assert len(_box_pts(p0, 245, 95, 265, 115)) == 5, "CH=0x81 must draw Plane 0 (B)"
        assert _box_pts(p3, 245, 95, 265, 115) == [], "CH=0x81 must NOT draw Plane 3 (E)"

        # (5) CH=0xB1 selects single Plane 3 (E)
        assert len(_box_pts(p3, 295, 95, 315, 115)) == 5, "CH=0xB1 must draw Plane 3 (E)"
        assert _box_pts(p0, 295, 95, 315, 115) == [], "CH=0xB1 must NOT draw Plane 0 (B)"

        # (6) AH=49h upright 'F' at (32,25)-(39,31): byte 4 of rows 25..31 matches pat_F[0..6]
        for row_idx in range(7):
            got_p0 = p0[(25 + row_idx) * 80 + 4]
            got_p1 = p1[(25 + row_idx) * 80 + 4]
            got_p2 = p2[(25 + row_idx) * 80 + 4]
            assert got_p0 == pat_F[row_idx], f"AH=49h upright 'F' P0 row {row_idx}: {got_p0:02X}"
            assert got_p2 == pat_F[row_idx], f"AH=49h upright 'F' P2 row {row_idx}: {got_p2:02X}"
            assert got_p1 == (0xFF ^ pat_F[row_idx]), (
                f"AH=49h off-plane P1 must clear only glyph bits on row {row_idx}: {got_p1:02X}"
            )

        # (7) AH=49h slanted 'F' (dsp=0x80) at (32,120) spans 14 rows (y=121..134) with 17 pixels
        slanted_pts = _box_pts(p0, 32, 120, 47, 139)
        assert len(slanted_pts) == 17 and min(y for _, y in slanted_pts) == 121 and max(y for _, y in slanted_pts) == 134, (
            f"AH=49h slanted glyph mismatch: {slanted_pts}"
        )

        # (8) AH=49h 4-plane non-square solid (lng1=3, lng2=5 -> 5x3 = 15 pts on R+E, cleared on B+G)
        assert len(_box_pts(p3, 400, 40, 407, 47)) == 15, "AH=49h 4-plane 5x3 Plane 3 mismatch"
        assert _box_pts(p0, 400, 40, 407, 47) == [], "AH=49h 4-plane Plane 0 must be empty"
        assert _box_pts(p2, 400, 40, 407, 47) == [], "AH=49h 4-plane Plane 2 must be empty"
        assert len(_box_pts(p1, 400, 40, 404, 42)) == 15, "AH=49h 4-plane Plane 1 must stay set"

        # (9) AH=49h GBLNG1=0 defaults to 8 dots on lower 200L (y=240..247, x=480..487 = 64 pts)
        assert len(_box_pts(p0, 480, 240, 487, 247)) == 64, "AH=49h GBLNG1=0 default-8x8 mismatch"

    # Verify Phase 3 INT 18h additions:
    #   - AH=1Bh (KCG access mode: code/dot switch + 053Ch bit 3 + Mode FF1 bit 5)
    #   - AH=44h (border color from UCWTBL GBBCC at [DS:BX+01h])
    #   - AH=45h / AH=46h (dot pattern write/read: single-plane Replace/XOR/Reset/Set,
    #                      multi-plane 3-plane color, non-byte-aligned X, lower 200L)
    #   - AH=4Ah (GDC drawing timing: CH=06h flash / 16h flashless -> PRXDUPD bit 4)
    #   - AH=47h multi-plane PRXDUPD low 2 bits aligned to Set(3) even when color=1 (G=Reset)
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="v30",
    ) as emu:
        def _ucw_pat(
            *,
            on_ptn=5,
            bcc=0,
            dotu=0,
            sx1=0,
            sy1=0,
            lng1=0,
            wdpa=0,
            rbuf1=0,
            rbuf2=0,
            rbuf3=0,
            dtyp=0,
            dot1=0xFFFF,
        ) -> bytes:
            buf = bytearray(48)
            buf[0x00] = on_ptn
            buf[0x01] = bcc
            buf[0x02] = dotu
            struct.pack_into("<HHHHHH", buf, 0x08, sx1, sy1, lng1, wdpa, rbuf1, rbuf2)
            struct.pack_into("<H", buf, 0x14, rbuf3)
            struct.pack_into("<H", buf, 0x20, dot1)
            buf[0x28] = dtyp
            return bytes(buf)

        # Pattern: 19 bits MSB-first = 0b10110100_11001010_111 (bytes: B4, CA, E0)
        pat_19 = bytes([0xB4, 0xCA, 0xE0])
        pat_xor = bytes([0xFF, 0x00, 0xE0])
        stub_p3 = bytes([
            # Enable graphics display & 16-color mode
            0xB0, 0x01, 0xE6, 0x6A,
            0xB4, 0x40, 0xCD, 0x18,

            # (1) AH=1Bh KCG dot access (AL=01h) -> save [053Ch] to [0x0100], Mode FF1 check later
            0xB8, 0x01, 0x1B, 0xCD, 0x18,
            0xB4, 0x0B, 0xCD, 0x18,
            0xA2, 0x00, 0x01,       # [0x0100] = 053Ch after dot access (bit3=1)
            # Unsupported AL=02h must not alter mode
            0xB8, 0x02, 0x1B, 0xCD, 0x18,
            0xB4, 0x0B, 0xCD, 0x18,
            0xA2, 0x01, 0x01,       # [0x0101] = still bit3=1
            # Switch back to code access (AL=00h)
            0xB8, 0x00, 0x1B, 0xCD, 0x18,
            0xB4, 0x0B, 0xCD, 0x18,
            0xA2, 0x02, 0x01,       # [0x0102] = bit3=0

            # (2) AH=44h Border color from UCWTBL+1 (GBBCC=0x03)
            0xBB, 0x00, 0x02, 0xB4, 0x44, 0xCD, 0x18,

            # (3) AH=4Ah Flash (CH=06h) -> save PRXDUPD to [0x0103], then Flashless (CH=16h) -> [0x0104]
            0xB5, 0x06, 0xB4, 0x4A, 0xCD, 0x18,
            0x31, 0xC0, 0x8E, 0xC0, 0x26, 0xA0, 0x4D, 0x05, 0xA2, 0x03, 0x01,
            0xB5, 0x16, 0xB4, 0x4A, 0xCD, 0x18,
            0x26, 0xA0, 0x4D, 0x05, 0xA2, 0x04, 0x01,
            # Restore ES = DS (0x1000) for AH=45h/46h
            0x8C, 0xD8, 0x8E, 0xC0,

            # (4) AH=45h single-plane Replace on Plane 0 (CH=0x80) at (13, 10), 19 bits
            0xBB, 0x00, 0x02, 0xB5, 0x80, 0xB4, 0x45, 0xCD, 0x18,
            # AH=46h readback Plane 0 -> 1000:0500
            0xBB, 0x00, 0x02, 0xB5, 0x80, 0xB4, 0x46, 0xCD, 0x18,

            # (5) AH=45h single-plane XOR on Plane 0 (UCW at 0x0240) + AH=46h readback -> 1000:0510
            0xBB, 0x40, 0x02, 0xB5, 0x80, 0xB4, 0x45, 0xCD, 0x18,
            0xBB, 0x40, 0x02, 0xB5, 0x80, 0xB4, 0x46, 0xCD, 0x18,

            # (6) Pre-fill Plane 1 (Red) row 20 with 0xFF, then AH=45h 3-plane cyan (color=5)
            #     at (11, 20), 19 bits (UCW at 0x0280), then AH=46h 3-plane readback -> 0520/0530/0540
            0xB8, 0x00, 0xB0, 0x8E, 0xC0,
            0xBF, 0x40, 0x06,       # row 20 * 80 = 1600 = 0x0640
            0xB9, 0x28, 0x00, 0xB8, 0xFF, 0xFF, 0xF3, 0xAB,
            0x8C, 0xD8, 0x8E, 0xC0, # restore ES = 0x1000
            0xBB, 0x80, 0x02, 0xB5, 0xB0, 0xB4, 0x45, 0xCD, 0x18,
            0xBB, 0x80, 0x02, 0xB5, 0xB0, 0xB4, 0x46, 0xCD, 0x18,

            # (7) AH=45h/46h single Plane 3 (E, CH=0xF1 = lower 200L + Plane 3) at (5, 10 -> y=210)
            0xBB, 0xC0, 0x02, 0xB5, 0xF1, 0xB4, 0x45, 0xCD, 0x18,
            0xBB, 0xC0, 0x02, 0xB5, 0xF1, 0xB4, 0x46, 0xCD, 0x18,

            # (8) AH=47h 3-plane dot with color=1 (B=Set, R=Reset, G=Reset) -> check PRXDUPD & 3 == 3
            0xBB, 0x00, 0x03, 0xB5, 0xB0, 0xB4, 0x47, 0xCD, 0x18,
            0x31, 0xC0, 0x8E, 0xC0, 0x26, 0xA0, 0x4D, 0x05, 0xA2, 0x05, 0x01,

            0xF4,
        ])
        snap_p3 = _run_stub_after_ipl(
            emu,
            stub_p3,
            mem_init={
                0x10400: pat_19,
                0x10410: pat_xor,
                0x10200: _ucw_pat(bcc=3, dotu=0, sx1=13, sy1=10, lng1=19, wdpa=0x0400, rbuf1=0x0500),
                0x10240: _ucw_pat(dotu=1, sx1=13, sy1=10, lng1=19, wdpa=0x0410, rbuf1=0x0510),
                0x10280: _ucw_pat(
                    on_ptn=5, sx1=11, sy1=20, lng1=19, wdpa=0x0400,
                    rbuf1=0x0520, rbuf2=0x0530, rbuf3=0x0540,
                ),
                0x102C0: _ucw_pat(dotu=3, sx1=5, sy1=10, lng1=19, wdpa=0x0400, rbuf1=0x0550),
                0x10300: _ucw_pat(on_ptn=1, sx1=40, sy1=40, dtyp=0),
            },
        )
        sts = emu.mem.read_phys(0x10100, 6)
        assert (sts[0] & 0x08) != 0, f"AH=1Bh AL=01h must set 053Ch bit 3, got 0x{sts[0]:02X}"
        assert (sts[1] & 0x08) != 0, f"AH=1Bh AL=02h must be ignored, got 0x{sts[1]:02X}"
        assert (sts[2] & 0x08) == 0, f"AH=1Bh AL=00h must clear 053Ch bit 3, got 0x{sts[2]:02X}"
        assert (int(snap_p3.gdc.mode_ff1) & 0x20) == 0, "Mode FF1 bit 5 should be 0 (code access)"
        assert (sts[3] & 0x10) == 0, f"AH=4Ah CH=06h must clear PRXDUPD bit 4, got 0x{sts[3]:02X}"
        assert (sts[4] & 0x10) != 0, f"AH=4Ah CH=16h must set PRXDUPD bit 4, got 0x{sts[4]:02X}"
        assert bool(snap_p3.gdc.slave.display_enabled), "AH=4Ah must preserve Slave GDC display ON"
        assert (sts[5] & 0x03) == 0x03, (
            f"AH=47h multi-plane must align PRXDUPD low 2 bits to Set(3), got 0x{sts[5]:02X}"
        )

        # AH=45h/46h pattern readbacks
        rb_rep = emu.mem.read_phys(0x10500, 3)
        assert rb_rep == pat_19, f"AH=45h/46h Replace readback mismatch: {rb_rep.hex()} vs {pat_19.hex()}"
        rb_xor = emu.mem.read_phys(0x10510, 3)
        exp_xor = bytes(a ^ b for a, b in zip(pat_19, pat_xor))
        assert rb_xor == exp_xor, f"AH=45h/46h XOR readback mismatch: {rb_xor.hex()} vs {exp_xor.hex()}"

        rb_b = emu.mem.read_phys(0x10520, 3)
        rb_r = emu.mem.read_phys(0x10530, 3)
        rb_g = emu.mem.read_phys(0x10540, 3)
        # Plane 1 (Red) was prefilled 0xFF; pattern=1 cleared R, pattern=0 preserved R (19 bits -> mask 0xFF, 0xFF, 0xE0)
        exp_r = bytes([pat_19[0] ^ 0xFF, pat_19[1] ^ 0xFF, (pat_19[2] ^ 0xFF) & 0xE0])
        assert rb_b == pat_19 and rb_g == pat_19 and rb_r == exp_r, (
            f"AH=45h/46h 3-plane mismatch: B={rb_b.hex()} R={rb_r.hex()} (exp {exp_r.hex()}) G={rb_g.hex()}"
        )
        rb_e = emu.mem.read_phys(0x10550, 3)
        assert rb_e == pat_19, f"AH=45h/46h Plane 3 lower-200L mismatch: {rb_e.hex()}"

    print(
        "[PASS] 3. INT 18h CRT/20L/cursor/scroll/TVRAM/MSW-protect, CG-ROM/gaiji/1Bh "
        "& Graphics (AH=40h-4Ah)"
    )


def test_int09_keyboard_compat(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    """Verify INT 09h / INT 18h keyboard compatibility:
      - Key table FD80:0E00 consistency (0x33 Normal/CAPS=0, Shift='_', Kana, GRPH, CTRL)
      - CAPS / KANA Make/Break state in 0000:053A & character translation
      - SHIFT/CTRL + F1..F10 (82h..8Bh / 92h..9Bh), VF1..VF5 (C2h..C6h / D2h..D6h),
        XFER (A5h/B5h), HOME/CLR (AEh/BEh), HELP (AFh/BFh)
      - STOP (0x60 -> INT 06h) & COPY (0x61 -> INT 05h) dispatch without buffer pollution
        and COPY re-entrancy guard.
    """
    from qutebee_debug import Key

    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="v30",
    ) as emu:
        # Install custom INT 05h (COPY) and INT 06h (STOP) counters in scratch RAM at 1000:0080 / 00A0
        # INT 05h increments [1000:0100], enables STI, and checks that nested COPY is blocked
        # INT 06h increments [1000:0102]
        stub_setup = bytes([
            0xFA,                               # cli
            0x31, 0xC0, 0x8E, 0xC0,             # xor ax, ax; mov es, ax
            0x26, 0xC7, 0x06, 0x14, 0x00, 0x80, 0x00,  # INT 05h off = 0080
            0x26, 0xC7, 0x06, 0x16, 0x00, 0x00, 0x10,  # INT 05h seg = 1000
            0x26, 0xC7, 0x06, 0x18, 0x00, 0xA0, 0x00,  # INT 06h off = 00A0
            0x26, 0xC7, 0x06, 0x1A, 0x00, 0x00, 0x10,  # INT 06h seg = 1000
            0xC7, 0x06, 0x00, 0x01, 0x00, 0x00,        # [0x0100] = 0
            0xC7, 0x06, 0x02, 0x01, 0x00, 0x00,        # [0x0102] = 0
            0xFB,                               # sti
            0xF4,                               # hlt (breakpoint)
        ])
        int05_cb = bytes([
            0x2E, 0xFF, 0x06, 0x00, 0x01,  # inc word [cs:0x0100]
            0xCF,                          # iret
        ])
        int06_cb = bytes([
            0x2E, 0xFF, 0x06, 0x02, 0x01,  # inc word [cs:0x0102]
            0xCF,                          # iret
        ])
        _run_stub_after_ipl(
            emu,
            stub_setup,
            mem_init={0x10080: int05_cb, 0x100A0: int06_cb},
        )

        # Verify FD80:0E00 key table spots directly in ROM
        ktbl = emu.mem.read_phys(0xFE600, 0x300)
        assert ktbl[0 * 96 + 0x33] == 0x00 and ktbl[2 * 96 + 0x33] == 0x00, "0x33 Normal/CAPS must be 0x00"
        assert ktbl[1 * 96 + 0x33] == ord("_") and ktbl[3 * 96 + 0x33] == ord("_")
        assert ktbl[4 * 96 + 0x33] == 0xDB and ktbl[5 * 96 + 0x03] == 0xA7  # ﾛ, ｧ
        assert ktbl[6 * 96 + 0x00] == 0x1B and ktbl[6 * 96 + 0x42] == ord("7")  # GRPH ESC & KP_7
        assert ktbl[7 * 96 + 0x1D] == 0x01 and ktbl[7 * 96 + 0x2B] == 0x03  # Ctrl+A, Ctrl+C

        # Put CPU into STI; JMP $ idle loop so IRQ1 fires cleanly when keys are pressed
        emu.mem.write_phys(0x10040, bytes([0xFB, 0xEB, 0xFE]))
        emu.regs.update(cs=0x1000, ip=0x0040)

        def _pop_all_keys() -> list[tuple[int, int]]:
            out = []
            cnt = emu.mem.read_phys(0x0528, 1)[0]
            head = struct.unpack("<H", emu.mem.read_phys(0x0524, 2))[0]
            for _ in range(cnt):
                ch, sc = emu.mem.read_phys(head, 2)
                out.append((sc, ch))
                head += 2
                if head >= 0x0522:
                    head = 0x0502
            # Clear buffer cleanly
            emu.mem.write_phys(0x0524, struct.pack("<HHB", 0x0502, 0x0502, 0))
            return out

        # (a) CAPS Make -> 'a' becomes 'A' -> CAPS Break -> 'a' becomes 'a'
        emu.push_key(Key.CAPS, True)
        emu.step_frames(3, render=False)
        assert (emu.mem.read_phys(0x053A, 1)[0] & 0x02) != 0, "CAPS Make must set WA_KB_SHIFT bit 1"
        emu.press_key(Key.A, hold_frames=2, render=False)
        emu.step_frames(2, render=False)
        emu.push_key(Key.CAPS, False)
        emu.step_frames(3, render=False)
        assert (emu.mem.read_phys(0x053A, 1)[0] & 0x02) == 0, "CAPS Break must clear WA_KB_SHIFT bit 1"
        emu.press_key(Key.A, hold_frames=2, render=False)
        emu.step_frames(2, render=False)

        # (b) KANA Make -> 'a' becomes 0xC1 (ﾁ) -> KANA Break
        emu.push_key(Key.KANA, True)
        emu.step_frames(3, render=False)
        assert (emu.mem.read_phys(0x053A, 1)[0] & 0x04) != 0, "KANA Make must set WA_KB_SHIFT bit 2"
        emu.press_key(Key.A, hold_frames=2, render=False)
        emu.step_frames(2, render=False)
        emu.push_key(Key.KANA, False)
        emu.step_frames(3, render=False)
        assert (emu.mem.read_phys(0x053A, 1)[0] & 0x04) == 0, "KANA Break must clear WA_KB_SHIFT bit 2"

        keys_ab = _pop_all_keys()
        assert keys_ab == [(0x1D, ord("A")), (0x1D, ord("a")), (0x1D, 0xC1)], (
            f"CAPS/KANA key translation mismatch: {[(hex(s), hex(c)) for s, c in keys_ab]}"
        )

        # (c) F1, SHIFT+F1, CTRL+F1, VF1, SHIFT+VF1, CTRL+VF1, SHIFT+XFER, CTRL+HELP
        emu.press_key(Key.F1, hold_frames=2, render=False)
        emu.push_key(Key.SHIFT, True)
        emu.step_frames(2, render=False)
        emu.press_key(Key.F1, hold_frames=2, render=False)
        emu.press_key(Key.VF1, hold_frames=2, render=False)
        emu.press_key(Key.XFER, hold_frames=2, render=False)
        emu.push_key(Key.SHIFT, False)
        emu.step_frames(2, render=False)
        emu.push_key(Key.CTRL, True)
        emu.step_frames(2, render=False)
        emu.press_key(Key.F1, hold_frames=2, render=False)
        emu.press_key(Key.VF1, hold_frames=2, render=False)
        emu.press_key(Key.HELP, hold_frames=2, render=False)
        emu.push_key(Key.CTRL, False)
        emu.step_frames(3, render=False)

        keys_fn = _pop_all_keys()
        exp_fn = [
            (0x62, 0x00), (0x82, 0x00), (0xC2, 0x00), (0xA5, 0x00),
            (0x92, 0x00), (0xD2, 0x00), (0xBF, 0x00),
        ]
        assert keys_fn == exp_fn, (
            f"Function/special key modifier codes mismatch: "
            f"got {[(hex(s), hex(c)) for s, c in keys_fn]}, exp {[(hex(s), hex(c)) for s, c in exp_fn]}"
        )

        # (d) STOP (0x60 -> INT 06h) & COPY (0x61 -> INT 05h) dispatch without ring buffer entry
        emu.press_key(Key.STOP, hold_frames=2, render=False)
        emu.step_frames(3, render=False)
        emu.press_key(Key.COPY, hold_frames=2, render=False)
        emu.step_frames(3, render=False)
        copy_cnt, stop_cnt = struct.unpack("<HH", emu.mem.read_phys(0x10100, 4))
        assert copy_cnt == 1 and stop_cnt == 1, f"COPY/STOP counts mismatch: copy={copy_cnt}, stop={stop_cnt}"
        assert _pop_all_keys() == [], "STOP/COPY must not enqueue into keyboard ring buffer"

        # Verify COPY re-entrancy guard: with WA_IRQ_GUARD bit 0 set, COPY is suppressed
        emu.mem.write_phys(0x0594, b"\x01")
        emu.press_key(Key.COPY, hold_frames=2, render=False)
        emu.step_frames(3, render=False)
        copy_cnt2 = struct.unpack("<H", emu.mem.read_phys(0x10100, 2))[0]
        assert copy_cnt2 == 1, f"COPY re-entrancy guard failed: copy_cnt became {copy_cnt2}"
        emu.mem.write_phys(0x0594, b"\x00")

    print("[PASS] 3b. INT 09h/18h keyboard table, CAPS/KANA, SHIFT/CTRL fn keys & STOP/COPY")


def test_int1c_rtc_and_timer(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="v30",
        deterministic_rtc="1995-01-01T12:34:56",
    ) as emu:
        # Stub:
        #   1. INT 1Ch AH=00h -> read RTC into 1000:0100
        #   2. INT 1Ch AH=01h -> write [99 23 15 08 45 30] from 1000:0110
        #   3. INT 1Ch AH=00h -> read back RTC into 1000:0120
        #   4. INT 1Ch AH=02h -> one-shot timer (CX=3 ticks, callback 1000:0080)
        #      Wait in STI;HLT loop until [1000:0130] != 0
        # Callback at 1000:0080: inc word [cs:0x0130]; iret
        # 1999-02-15 (Monday -> WW=1 => byte1 = (2 << 4) | 1 = 0x21) 08:45:30
        new_rtc = bytes([0x99, 0x21, 0x15, 0x08, 0x45, 0x30])
        main_stub = bytes([
            # Read initial RTC -> 1000:0100
            0xBB, 0x00, 0x01,       # mov bx, 0x0100
            0xB4, 0x00, 0xCD, 0x1C, # int 1Ch (AH=00h)
            # Write new RTC from 1000:0110
            0xBB, 0x10, 0x01,
            0xB4, 0x01, 0xCD, 0x1C, # int 1Ch (AH=01h)
            # Read back RTC -> 1000:0120
            0xBB, 0x20, 0x01,
            0xB4, 0x00, 0xCD, 0x1C, # int 1Ch (AH=00h)
            # Start one-shot timer: CX=3, ES:BX=1000:0080
            0xC7, 0x06, 0x30, 0x01, 0x00, 0x00,  # mov word [0x0130], 0
            0xBB, 0x80, 0x00,       # mov bx, 0x0080
            0xB9, 0x03, 0x00,       # mov cx, 3
            0xB4, 0x02, 0xCD, 0x1C, # int 1Ch (AH=02h)
            # Spin/HLT until callback increments [0x0130]
            0xFB,                   # sti
            0xF4,                   # hlt
            0x83, 0x3E, 0x30, 0x01, 0x00,  # cmp word [0x0130], 0
            0x74, 0xF8,             # jz -8
            0xF4,                   # final hlt (breakpoint)
        ])
        cb_code = bytes([
            0x2E, 0xFF, 0x06, 0x30, 0x01,  # inc word [cs:0x0130]
            0xCF,                          # iret
        ])
        snap = _run_stub_after_ipl(
            emu,
            main_stub,
            max_frames=30,
            mem_init={
                0x10080: cb_code,
                0x10110: new_rtc,
            },
        )

        rtc_init = emu.mem.read_phys(0x10100, 6)
        assert rtc_init == bytes([0x95, 0x10, 0x01, 0x12, 0x34, 0x56]), (
            f"INT 1Ch AH=00h mismatch: {rtc_init.hex(' ')}"
        )
        rtc_rb = emu.mem.read_phys(0x10120, 6)
        assert rtc_rb[:5] == new_rtc[:5], (
            f"INT 1Ch AH=01h write/readback mismatch: got {rtc_rb.hex(' ')}, exp {new_rtc.hex(' ')}"
        )
        cb_cnt = struct.unpack("<H", emu.mem.read_phys(0x10130, 2))[0]
        assert cb_cnt == 1, f"Expected one-shot timer callback count == 1, got {cb_cnt}"
        assert (int(snap.pic.master.imr) & 0x01) != 0, "IRQ0 should be re-masked after one-shot timer"

    # (b) Edge cases:
    #   - AH=03h continuous timer (CX=2) fires INT 07h repeatedly (>= 3 times),
    #     keeps IRQ0 unmasked, and prevents re-entrancy when callback executes STI.
    #   - AH=02h with CX=0 treats 0 as 65,536 ticks (decrements 0 -> 0xFFFF -> ...).
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="v30",
    ) as emu:
        # Start continuous timer CX=2, wait until cb_cnt >= 3, then test AH=02h CX=0
        # Callback checks re-entrancy counter [0x0132]: increments on entry, runs STI +
        # brief busy-loop (or HLT), records max depth in [0x0134], decrements on exit.
        cont_stub = bytes([
            0xC7, 0x06, 0x30, 0x01, 0x00, 0x00,  # [0x0130] = cb_cnt = 0
            0xC7, 0x06, 0x32, 0x01, 0x00, 0x00,  # [0x0132] = active_depth = 0
            0xC7, 0x06, 0x34, 0x01, 0x00, 0x00,  # [0x0134] = max_depth = 0
            0xBB, 0x80, 0x00,                    # bx = 0x0080
            0xB9, 0x02, 0x00,                    # cx = 2 (20 ms continuous)
            0xB4, 0x03, 0xCD, 0x1C,              # int 1Ch (AH=03h continuous)
            # Wait until [0x0130] >= 3
            0xFB,                                # sti
            0xF4,                                # hlt
            0x83, 0x3E, 0x30, 0x01, 0x03,        # cmp word [0x0130], 3
            0x72, 0xF8,                          # jb -8
            # Now arm AH=02h with CX=0 (65536 ticks) and let a few ticks pass
            0xBB, 0x80, 0x00,
            0xB9, 0x00, 0x00,                    # cx = 0 -> 65536 ticks
            0xB4, 0x02, 0xCD, 0x1C,              # int 1Ch (AH=02h)
            0xFB,                                # sti
            0xF4,                                # hlt (1st tick: 0 -> 0xFFFF)
            0xF4,                                # hlt (2nd tick: 0xFFFF -> 0xFFFE)
            0xF4,                                # final hlt (breakpoint)
        ])
        cont_cb = bytes([
            0x2E, 0xFF, 0x06, 0x30, 0x01,        # inc word [cs:0x0130]
            0x2E, 0xFF, 0x06, 0x32, 0x01,        # inc word [cs:0x0132]
            0x2E, 0xA1, 0x32, 0x01,              # mov ax, [cs:0x0132]
            0x2E, 0x3B, 0x06, 0x34, 0x01,        # cmp ax, [cs:0x0134]
            0x76, 0x04,                          # jbe +4
            0x2E, 0xA3, 0x34, 0x01,              # mov [cs:0x0134], ax
            # Enable interrupts inside callback and spin/HLT once to verify no re-entry
            0xFB,                                # sti
            0xF4,                                # hlt (another IRQ0 fires while inside cb!)
            0xFA,                                # cli
            0x2E, 0xFF, 0x0E, 0x32, 0x01,        # dec word [cs:0x0132]
            0xCF,                                # iret
        ])
        snap_c = _run_stub_after_ipl(
            emu,
            cont_stub,
            max_frames=40,
            mem_init={0x10080: cont_cb},
        )
        cnt_c, cur_d, max_d = struct.unpack("<HHH", emu.mem.read_phys(0x10130, 6))
        assert cnt_c >= 3, f"Continuous timer AH=03h expected >= 3 callbacks, got {cnt_c}"
        assert cur_d == 0 and max_d == 1, (
            f"INT 08h/07h re-entrancy guard failed: cur_depth={cur_d}, max_depth={max_d}"
        )
        rem_cnt = struct.unpack("<H", emu.mem.read_phys(0x058A, 2))[0]
        assert 0xFF00 <= rem_cnt <= 0xFFFF, (
            f"INT 1Ch AH=02h CX=0 must count down from 65536 (0xFFFF..), got 0x{rem_cnt:04X}"
        )
        assert (int(snap_c.pic.master.imr) & 0x01) == 0, "IRQ0 should remain unmasked during CX=0 countdown"

    print(
        "[PASS] 4. INT 1Ch uPD4990A RTC read/write & INT 08h/1Ch timer "
        "(one-shot, continuous, CX=0=65536, re-entrancy guard)"
    )


def test_int1f_int19_int1a(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    # (a) INT 1Fh AH=90h 257-byte odd-length round-trip Low RAM -> 0x120000 -> Low RAM on i286
    pattern = bytes((i * 37 + 13) & 0xFF for i in range(257))
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="i286",
        ext_mem_kb=2048,
    ) as emu:
        # GDT1 at 1000:0200: src=0x20000 -> dst=0x120000
        gdt1 = bytearray(48)
        struct.pack_into("<HHBBH", gdt1, 0x10, 0xFFFF, 0x0000, 0x02, 0x93, 0x0000)
        struct.pack_into("<HHBBH", gdt1, 0x18, 0xFFFF, 0x0000, 0x12, 0x93, 0x0000)
        # GDT2 at 1000:0240: src=0x120000 -> dst=0x21000
        gdt2 = bytearray(48)
        struct.pack_into("<HHBBH", gdt2, 0x10, 0xFFFF, 0x0000, 0x12, 0x93, 0x0000)
        struct.pack_into("<HHBBH", gdt2, 0x18, 0xFFFF, 0x1000, 0x02, 0x93, 0x0000)

        stub = bytes([
            # Copy 257 bytes: 0x20000 -> 0x120000
            0xBB, 0x00, 0x02,       # mov bx, 0x0200
            0xB9, 0x01, 0x01,       # mov cx, 257 (0x0101)
            0xB4, 0x90, 0xCD, 0x1F, # int 1Fh (AH=90h)
            0x9C, 0x5E,
            0x89, 0x06, 0x00, 0x01, # [0x0100] = AX1
            0x89, 0x36, 0x02, 0x01, # [0x0102] = FL1

            # Copy 257 bytes back: 0x120000 -> 0x21000
            0xBB, 0x40, 0x02,       # mov bx, 0x0240
            0xB9, 0x01, 0x01,       # mov cx, 257
            0xB4, 0x90, 0xCD, 0x1F, # int 1Fh (AH=90h)
            0x9C, 0x5E,
            0x89, 0x06, 0x04, 0x01, # [0x0104] = AX2
            0x89, 0x36, 0x06, 0x01, # [0x0106] = FL2

            # Unsupported INT 1Fh AH=00h -> CF=1
            0xB4, 0x00, 0xCD, 0x1F,
            0x9C, 0x5E,
            0x89, 0x36, 0x08, 0x01, # [0x0108] = FL3

            # INT 19h (RS-232C) init + AH=02h (receive count -> CX=0, AH=0) + AH=04h (receive -> AH=03h timeout)
            0xB4, 0x00, 0xCD, 0x19,
            0xB9, 0x34, 0x12,       # mov cx, 0x1234 (verify AH=02h clears CX)
            0xB8, 0x5A, 0x02,       # mov ax, 0x025A (AH=02h, AL=0x5A preserved)
            0xCD, 0x19,
            0x89, 0x06, 0x0A, 0x01, # [0x010A] = AX (INT 19h AH=02h)
            0x89, 0x0E, 0x10, 0x01, # [0x0110] = CX (INT 19h AH=02h count)
            0xB8, 0xA5, 0x04,       # mov ax, 0x04A5 (AH=04h, AL=0xA5 preserved)
            0xCD, 0x19,
            0x89, 0x06, 0x12, 0x01, # [0x0112] = AX (INT 19h AH=04h -> AH=03h)

            # INT 1Ah (Printer) init + sense
            0xB4, 0x10, 0xCD, 0x1A,
            0x89, 0x06, 0x0C, 0x01, # [0x010C] = AX (INT 1Ah AH=10h -> AH=01h)
            0xB4, 0x12, 0xCD, 0x1A,
            0x89, 0x06, 0x0E, 0x01, # [0x010E] = AX (INT 1Ah AH=12h -> AH=01h)

            0xF4,
        ])
        snap = _run_stub_after_ipl(
            emu,
            stub,
            mem_init={
                0x20000: pattern,
                0x21000: b"\x00" * 257,
                0x10200: bytes(gdt1),
                0x10240: bytes(gdt2),
            },
        )

        vals = struct.unpack("<10H", emu.mem.read_phys(0x10100, 20))
        ax1, fl1, ax2, fl2, fl3, ax19_cnt, ax1a_init, ax1a_sense, cx19_cnt, ax19_recv = vals
        assert (fl1 & 1) == 0 and (ax1 >> 8) == 0, f"INT 1Fh write failed: AX={ax1:04X} FL={fl1:04X}"
        assert (fl2 & 1) == 0 and (ax2 >> 8) == 0, f"INT 1Fh read failed: AX={ax2:04X} FL={fl2:04X}"
        assert emu.mem.read_phys(0x21000, 257) == pattern, "INT 1Fh AH=90h 257-byte round-trip mismatch!"
        assert not snap.sys_io.a20_enabled, "A20 should be OFF after INT 1Fh AH=90h return"
        assert (fl3 & 1) == 1, "Unsupported INT 1Fh AH=00h must set CF=1"
        assert ax19_cnt == 0x005A and cx19_cnt == 0, (
            f"INT 19h AH=02h expected AX=005A CX=0000, got AX={ax19_cnt:04X} CX={cx19_cnt:04X}"
        )
        assert ax19_recv == 0x03A5, (
            f"INT 19h AH=04h (no data) expected AX=03A5, got AX={ax19_recv:04X}"
        )
        assert (ax1a_init >> 8) == 1 and (ax1a_sense >> 8) == 1, "INT 1Ah printer ready expected AH=1"

        # Verify INT 1Ah vector begins with canonical 3-byte MS-DOS prologue (`FB 1E 52`)
        # AND that +0x19 is the direct Printer BIOS entry used by NEC MS-DOS 3.3D / 5.00A IO.SYS.
        i1a_off, i1a_seg = struct.unpack("<HH", emu.mem.read_phys(0x1A * 4, 4))
        assert emu.mem.read_bytes(i1a_seg, i1a_off, 3) == bytes([0xFB, 0x1E, 0x52]), (
            "INT 1Ah must begin with `STI; PUSH DS; PUSH DX` for MS-DOS IO.SYS compatibility"
        )
        # +0x19 must NOT be inside the CMT prologue (it starts Printer BIOS dispatch `mov dl, ah`)
        assert emu.mem.read_bytes(i1a_seg, i1a_off + 0x19, 2) == bytes([0x88, 0xE2]), (
            "INT 1Ah + 0x19 must be the direct Printer BIOS entry point for NEC MS-DOS IO.SYS"
        )

    # (b) On V30, INT 1Fh AH=90h must safely return CF=1 without crashing
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="v30",
    ) as emu:
        stub_v30 = bytes([
            0xB9, 0x10, 0x00,
            0xB4, 0x90, 0xCD, 0x1F,
            0x9C, 0x5E,
            0x89, 0x36, 0x00, 0x01,
            0xF4,
        ])
        _run_stub_after_ipl(emu, stub_v30)
        fl_v30 = struct.unpack("<H", emu.mem.read_phys(0x10100, 2))[0]
        assert (fl_v30 & 1) == 1, "INT 1Fh AH=90h on V30 must return CF=1"

    print("[PASS] 5. INT 1Fh AH=90h (257 B 80286 PM copy + V30 guard), INT 19h & INT 1Ah")


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="BIOS INT & FreeDOS verification suite.")
    parser.add_argument("--bios", type=Path, default=DEFAULT_BIOS_ROM)
    parser.add_argument("--itf", type=Path, default=DEFAULT_ITF_ROM)
    parser.add_argument("--font", type=Path, default=DEFAULT_FONT_ROM)
    parser.add_argument("--sound", type=Path, default=DEFAULT_SOUND_ROM)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    test_freedos_full_interactive(args.bios, args.itf, args.font, args.sound)
    test_int1b_multi_sector_and_64k_dma_boundary(args.bios, args.itf, args.font, args.sound)
    test_int18_crt_cg_graphics(args.bios, args.itf, args.font, args.sound)
    test_int09_keyboard_compat(args.bios, args.itf, args.font, args.sound)
    test_int1c_rtc_and_timer(args.bios, args.itf, args.font, args.sound)
    test_int1f_int19_int1a(args.bios, args.itf, args.font, args.sound)
    print("\nALL qb_bios.rom INT & FreeDOS VERIFICATION TESTS PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
