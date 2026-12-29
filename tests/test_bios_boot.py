#!/usr/bin/env python3
"""Boot & layout verification test suite for `build/qb_bios.rom` (96 KB System BIOS ROM).

Tests 100% clean-room 4-ROM operation (`qb_font.rom` + `qb_sound.rom` +
`qb_itf.rom` + `qb_bios.rom`, zero real NEC/EPSON ROMs):
  1) Exact 96 KB binary layout (0x18000 bytes), fixed compatibility offsets
     (E800:0000 INT 1Eh, E800:0DD8 55-byte copyright placeholder, F800:1900 LIO
     vector table header, FD80:0000 2B NOP fallthrough, FD80:0E00 key table, FD80:1AAF 2HD
     table, FD80:1AD7 2DD table, FFFF:0000 reset vector), clean-room checks,
     the 4 KB F000:0000 clean-room PRNG table (for games sampling ROM bytes as
     BEEP noise / RNG), and preserved unused regions at legacy check offsets
     (F400:0000, F520:018E, FD80:17C0).
  2) FDD IPL bootstrap to 1FC0:0000 (byte-for-byte 1024 B IPL match & 0000:0584):
       - 2HD 1.25 MB (`fd98_2hd.img`, V30 & i286+2MB)
       - 1.44 MB 512 B/sector (`fd98_144.img`, V30)
       - NEC MS-DOS 3.3D 2HD (`dos33d.img`, V30)
       - Secondary drive FD1 (`fd0=None, fd1=fd98_2hd.img` -> 0000:0584 == 0x91)
  3) C-Bus expansion ROM scan (0xD0000-0xDFFFF, 55 AA) & SASI HDD IPL bootstrap:
       - `np128.thd` on V30 & i286+2MB (04D0h=0xD9, 04B0h/04B8h=0xD0,
         055Ch=0x0103, INT 11h=D000:009D, 0584h=0x80, 1024 B IPL exact match vs
         real UX21 BIOS ROM)
       - Boot priority switching via Memory Switch SW5 (FDD-first vs HDD-first)
  4) No-bootable-disk fallback (`INT 1Eh` at E800:0000): displays clean QB-BIOS
     message, preserves Memory Switch A3FE0-A3FFF, and halts cleanly.
  5) BIOS work area (0000:0400-05FF), IVT (INT 00h..1Fh), and 15 kHz / 24 kHz
     CRT flag initialization.
  6) 80286 `SHUT0=0` protected-mode shutdown return path (both direct BIOS
     bank `itf_bank=0` and ITF passthrough `itf_bank=1`).
"""

from __future__ import annotations

import argparse
import struct
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools.qb_harness import (  # noqa: E402
    DEFAULT_DIPSW,
    DEFAULT_MEMSW,
    DEFAULT_REAL_ROM_DIR,
    StopReason,
    open_session,
)
from tools.verify_rom_sizes import EXPECTED_ROM_SIZES, verify_rom_file  # noqa: E402

DEFAULT_BIOS_ROM = REPO_ROOT / "build" / "qb_bios.rom"
DEFAULT_ITF_ROM = REPO_ROOT / "build" / "qb_itf.rom"
DEFAULT_FONT_ROM = REPO_ROOT / "build" / "qb_font.rom"
DEFAULT_SOUND_ROM = REPO_ROOT / "build" / "qb_sound.rom"

FD98_2HD_IMG = REPO_ROOT / "emu" / "bin98" / "fd98_2hd.img"
FD98_144_IMG = REPO_ROOT / "emu" / "bin98" / "fd98_144.img"
DOS33D_IMG = REPO_ROOT / "emu" / "bin98" / "dos33d.img"
SASI_HDD_IMG = REPO_ROOT / "emu" / "bin98" / "np128.thd"

EXPECTED_COPYRIGHT_PLACEHOLDER = (
    b"<-- Copyright is here -------------------------------->\r\n\x00"
)


def _boot_to_ipl(
    *,
    bios_rom: Path,
    itf_rom: Path,
    font_rom: Path,
    sound_rom: Path,
    fd0: Path | None = None,
    fd1: Path | None = None,
    hd0: Path | None = None,
    cpu: str = "v30",
    ext_mem_kb: int = 0,
    dipsw: tuple[int, int, int] = DEFAULT_DIPSW,
    memsw: tuple[int, ...] = DEFAULT_MEMSW,
    max_frames: int = 600,
):
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=fd0,
        fd1=fd1,
        hd0=hd0,
        cpu=cpu,
        ext_mem_kb=ext_mem_kb,
        dipsw=dipsw,
        memsw=memsw,
    ) as emu:
        emu.breakpoints.add_exec_phys(0x1FC00, temporary=True)
        res = emu.run_until_break(max_frames=max_frames, render=False)
        snap = emu.snapshot()
        assert res.stop_reason == StopReason.OBSERVER_BREAK, (
            f"Did not reach IPL 1FC0:0000 within {max_frames} frames "
            f"(stop={res.stop_reason.name}, pc={snap.cpu.cs:04X}:{snap.cpu.ip:04X})"
        )
        assert int(snap.cpu.cs) == 0x1FC0 and int(snap.cpu.ip) == 0x0000
        ipl = emu.mem.read_phys(0x1FC00, 0x400)
        work = emu.mem.read_phys(0x00400, 0x200)
        ivt = emu.mem.read_phys(0x00000, 0x80)
        return snap, ipl, work, ivt


def test_binary_layout(bios_rom: Path) -> None:
    res = verify_rom_file("bios", bios_rom)
    assert res.ok, f"BIOS ROM size check failed: {res}"
    data = bios_rom.read_bytes()
    assert len(data) == EXPECTED_ROM_SIZES["bios"] == 0x18000

    # 1. Clean-room ID header in BASIC area & BIOS tail
    assert b"QB-BIOS ROM SET" in data[0x00200:0x00220]
    assert b"QB-BIOS SYSTEM ROM" in data[0x17FC0:0x17FF0]

    # 2. Exact 55-char copyright placeholder + CR/LF/NUL at E800:0DD8 (ROM+0x00DD8)
    assert len(EXPECTED_COPYRIGHT_PLACEHOLDER) == 58
    got_ph = data[0x00DD8 : 0x00DD8 + len(EXPECTED_COPYRIGHT_PLACEHOLDER)]
    assert got_ph == EXPECTED_COPYRIGHT_PLACEHOLDER, (
        f"Unexpected copyright placeholder at +0x00DD8: {got_ph!r}"
    )

    # 3a. F000:0000..0FFF (ROM+0x08000..0x08FFF): 4 KB deterministic clean-room
    #     xorshift32 PRNG data table (non-executable entropy source for games
    #     such as Jushin Logus that read F000:0000..0FFF for BEEP noise SEs).
    prng_state = 0x51423938
    expected_noise = bytearray(0x1000)
    for idx in range(0x1000):
        prng_state ^= (prng_state << 13) & 0xFFFFFFFF
        prng_state ^= prng_state >> 17
        prng_state ^= (prng_state << 5) & 0xFFFFFFFF
        expected_noise[idx] = prng_state & 0xFF
    got_noise = data[0x08000:0x09000]
    assert got_noise == bytes(expected_noise), (
        "F000:0000..0FFF PRNG noise table did not match expected xorshift32 sequence"
    )
    assert len(set(got_noise)) >= 250, (
        f"F000:0000..0FFF PRNG table has low byte diversity: {len(set(got_noise))}"
    )

    # 3b. Remaining legacy check offsets stay unused (0xFF) so user patches never collide with code
    for label, off, length in (
        ("F400:0000 (ROM+0x0C000)", 0x0C000, 0x26),
        ("F520:018E (ROM+0x0D38E)", 0x0D38E, 0x27),
        ("FD80:17C0 (ROM+0x16FC0)", 0x16FC0, 0x10),
    ):
        region = data[off : off + length]
        assert region == b"\xff" * length, (
            f"Reserved unused region {label} was not 0xFF-padded: {region.hex()}"
        )

    # 4. Fixed PC-9801 compatibility offsets
    # PC-98 LIO vector table header at F800:1900 (F990:0000 / physical 0xF9900):
    #   +0x00: count=17 (0x0011), +0x02: reserved=0, +0x04..0x47: 17 * (int_num, tramp_off)
    #   +0x48..0x9C: 17 x 5-byte `JMP FAR 0xE900:lio_xxx` trampolines (`EA lo hi 00 E9`)
    lio_cnt, lio_res = struct.unpack_from("<HH", data, 0x11900)
    assert (lio_cnt, lio_res) == (17, 0), (
        f"Unexpected LIO header at F990:0000: count={lio_cnt}, reserved={lio_res}"
    )
    expected_lio_ints = list(range(0xA0, 0xB0)) + [0xCE]
    seen_targets: set[int] = set()
    for idx, exp_int in enumerate(expected_lio_ints):
        vec_num, vec_off = struct.unpack_from("<HH", data, 0x11904 + idx * 4)
        exp_off = 0x0048 + idx * 5
        assert vec_num == exp_int, (
            f"LIO entry {idx} INT mismatch: got 0x{vec_num:04X}, expected 0x{exp_int:04X}"
        )
        assert vec_off == exp_off, (
            f"LIO entry {idx} trampoline offset mismatch: got 0x{vec_off:04X}, expected 0x{exp_off:04X}"
        )
        tramp_pos = 0x11900 + vec_off
        op, tgt_off, tgt_seg = struct.unpack_from("<BHH", data, tramp_pos)
        assert op == 0xEA and tgt_seg == 0xE900 and tgt_off < 0x7000, (
            f"LIO trampoline {idx} invalid: op=0x{op:02X}, target={tgt_seg:04X}:{tgt_off:04X}"
        )
        seen_targets.add(tgt_off)
    assert len(seen_targets) == 17, f"Expected 17 distinct LIO handler targets, got {len(seen_targets)}"
    assert data[0x15800:0x15802] == b"\x90\x90", (
        "Expected 2-byte NOP fallthrough at FD80:0000 for FD80:0000 / FD80:0002 compat"
    )
    # Key table at FD80:0E00 (ROM+0x16600): ESC, '1', '2', '3' at layer 0
    assert data[0x16600:0x16604] == b"\x1b123", (
        f"Unexpected key table head at FD80:0E00: {data[0x16600:0x16608]!r}"
    )
    # F2HD & F2DD parameter tables at FD80:1AAF (ROM+0x172AF) & FD80:1AD7 (ROM+0x172D7)
    assert data[0x172AF:0x172B1] == b"\xcf\x02", "Unexpected F2HD Specify bytes at FD80:1AAF"
    assert data[0x172D7:0x172D9] == b"\xcf\x02", "Unexpected F2DD Specify bytes at FD80:1AD7"
    # Hardware reset vector at FFFF:0000 (ROM+0x17FF0): JMP FAR FD80:0000
    assert data[0x17FF0:0x17FF5] == bytes([0xEA, 0x00, 0x00, 0x80, 0xFD]), (
        f"Unexpected reset vector at FFFF:0000: {data[0x17FF0:0x17FF5].hex()}"
    )

    # 5. Strictly clean-room: no third-party copyright text anywhere in ROM
    lower = data.lower()
    for forbidden in (b"nec corporation", b"microsoft corp", b"seiko epson", b"epson4096"):
        assert forbidden not in lower, f"Forbidden string found in qb_bios.rom: {forbidden!r}"

    print(
        "[PASS] 1. Binary layout (96 KB), E800:0DD8 placeholder (55 chars), "
        "unused check slots, fixed offsets & clean-room checks"
    )


def test_fdd_ipl_boot(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    cases = [
        ("2HD FreeDOS V30", dict(fd0=FD98_2HD_IMG, cpu="v30", ext_mem_kb=0), FD98_2HD_IMG, 0x90),
        ("2HD FreeDOS i286+2MB", dict(fd0=FD98_2HD_IMG, cpu="i286", ext_mem_kb=2048), FD98_2HD_IMG, 0x90),
        ("1.44MB FreeDOS V30", dict(fd0=FD98_144_IMG, cpu="v30", ext_mem_kb=0), FD98_144_IMG, 0x90),
        ("2HD MS-DOS 3.3D V30", dict(fd0=DOS33D_IMG, cpu="v30", ext_mem_kb=0), DOS33D_IMG, 0x90),
        ("FD1 Secondary Drive", dict(fd0=None, fd1=FD98_2HD_IMG, cpu="v30", ext_mem_kb=0), FD98_2HD_IMG, 0x91),
    ]
    for label, kw, img_path, expected_boot_dev in cases:
        expected_ipl = img_path.read_bytes()[:0x400]
        snap, ipl, work, _ivt = _boot_to_ipl(
            bios_rom=bios_rom,
            itf_rom=itf_rom,
            font_rom=font_rom,
            sound_rom=sound_rom,
            **kw,
        )
        boot_dev = work[0x0584 - 0x0400]
        assert boot_dev == expected_boot_dev, (
            f"{label}: expected 0000:0584=0x{expected_boot_dev:02X}, got 0x{boot_dev:02X}"
        )
        assert ipl == expected_ipl, (
            f"{label}: loaded 1024-byte IPL at 1FC0:0000 does not match {img_path.name}!"
        )
        assert int(snap.cpu.es) == 0x1FC0 and int(snap.cpu.ds) == 0x0000
        assert (int(snap.cpu.flags) & 0x0200) != 0, f"{label}: IF should be enabled at IPL entry"

    print("[PASS] 2. FDD IPL bootstrap (2HD, 1.44MB, MS-DOS 3.3D, FD1 secondary; 1024 B exact match)")


def test_sasi_ext_rom_and_boot(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    # Capture reference SASI IPL loaded by real UX21 BIOS ROM for byte-for-byte comparison
    _, ref_sasi_ipl, _, _ = _boot_to_ipl(
        bios_rom=DEFAULT_REAL_ROM_DIR / "bios_ux.rom",
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=None,
        hd0=SASI_HDD_IMG,
    )

    for label, cpu, ext_kb in (("V30 0KB", "v30", 0), ("i286 2048KB", "i286", 2048)):
        snap, ipl, work, ivt = _boot_to_ipl(
            bios_rom=bios_rom,
            itf_rom=itf_rom,
            font_rom=font_rom,
            sound_rom=sound_rom,
            fd0=None,
            hd0=SASI_HDD_IMG,
            cpu=cpu,
            ext_mem_kb=ext_kb,
        )
        assert work[0x04D0 - 0x0400] == 0xD9, f"{label}: missing SASI ext ROM ID 0xD9 at 0000:04D0"
        assert work[0x04B0 - 0x0400] == 0xD0 and work[0x04B8 - 0x0400] == 0xD0, (
            f"{label}: SASI ext ROM segment 0xD0 not registered in 0000:04B0/04B8"
        )
        equip = struct.unpack_from("<H", work, 0x055C - 0x0400)[0]
        assert equip == 0x0103, f"{label}: expected DISK_EQUIP=0x0103, got 0x{equip:04X}"
        assert work[0x0584 - 0x0400] == 0x80, f"{label}: expected boot_dev=0x80"
        int11_off, int11_seg = struct.unpack_from("<HH", ivt, 0x11 * 4)
        assert (int11_seg, int11_off) == (0xD000, 0x009D), (
            f"{label}: unexpected INT 11h vector {int11_seg:04X}:{int11_off:04X}"
        )
        assert (int(snap.pic.slave.imr) & 0x02) == 0, f"{label}: Slave PIC IRQ9 should be unmasked"
        assert ipl == ref_sasi_ipl, f"{label}: SASI IPL bytes at 1FC0:0000 differ from reference!"

    # Boot priority: with both FDD & SASI HDD attached:
    #   - Default SW5 (0x01) -> FDD boots first (0x90)
    _, _, work_fdd_pri, _ = _boot_to_ipl(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        hd0=SASI_HDD_IMG,
        memsw=DEFAULT_MEMSW,
    )
    assert work_fdd_pri[0x0584 - 0x0400] == 0x90, "Default SW5 should boot FDD before SASI HDD"

    #   - HDD-first SW5 (0x20) -> SASI HDD boots first (0x80)
    hdd_first_msw = list(DEFAULT_MEMSW)
    hdd_first_msw[4] = 0x20
    _, _, work_hdd_pri, _ = _boot_to_ipl(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        hd0=SASI_HDD_IMG,
        memsw=tuple(hdd_first_msw),
    )
    assert work_hdd_pri[0x0584 - 0x0400] == 0x80, "HDD-first SW5 (0x20) should boot SASI HDD before FDD"

    print("[PASS] 3. C-Bus ext ROM scan (D000:55AA), SASI HDD IPL boot (1024 B exact match) & SW5 priority")


def test_no_disk_int1e(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    custom_msw = (0x48, 0x05, 0x04, 0x08, 0x01, 0x00, 0x00, 0x6E)
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=None,
        hd0=None,
        memsw=custom_msw,
    ) as emu:
        emu.step_frames(120, render=False)
        snap = emu.snapshot()
        screen = emu.read_text_screen_utf8()
        assert int(snap.cpu.cs) == 0xE800, f"Expected INT 1Eh in CS=E800, got {snap.cpu.cs:04X}"
        assert "QB-BIOS ROM SET - No Bootable Disk" in screen, f"Missing boot fail message:\n{screen}"
        assert list(snap.sys_io.memsw) == list(custom_msw), (
            f"INT 1Eh clobbered Memory Switch: {list(snap.sys_io.memsw)}"
        )

    print("[PASS] 4. No-disk INT 1Eh clean boot-failure screen (Memory Switch preserved)")


def test_work_area_ivt_and_crt_modes(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    # (a) V30 24kHz + i286 2MB 24kHz
    for cpu, ext_kb, exp_expmm, exp_flag1, exp_systype in (
        ("v30", 0, 0x00, 0x64, 0x48),
        ("i286", 2048, 0x10, 0x24, 0x49),
    ):
        _, _, work, ivt = _boot_to_ipl(
            bios_rom=bios_rom,
            itf_rom=itf_rom,
            font_rom=font_rom,
            sound_rom=sound_rom,
            fd0=FD98_2HD_IMG,
            cpu=cpu,
            ext_mem_kb=ext_kb,
        )
        assert work[0x0401 - 0x0400] == exp_expmm
        assert work[0x0480 - 0x0400] == exp_systype
        assert work[0x0500 - 0x0400] == 0x03
        assert work[0x0501 - 0x0400] == exp_flag1
        assert work[0x054C - 0x0400] == 0x4F
        assert work[0x054D - 0x0400] == 0x10
        assert struct.unpack_from("<HH", work, 0x05C6 - 0x0400) == (0x0E00, 0xFD80)
        assert struct.unpack_from("<HH", work, 0x05CC - 0x0400) == (0x1AD7, 0xFD80)
        assert struct.unpack_from("<HH", work, 0x05F8 - 0x0400) == (0x1AAF, 0xFD80)

        # All 32 vectors (INT 00h..1Fh) must point to valid ROM segments
        for vec in range(32):
            off, seg = struct.unpack_from("<HH", ivt, vec * 4)
            if vec == 0x1E:
                assert (seg, off) == (0xE800, 0x0000)
            else:
                assert seg == 0xF800, f"INT {vec:02X}h unexpected segment {seg:04X}:{off:04X}"

    # (b) 15 kHz CRT mode (DIPSW1-1 OFF -> bit 0 = 1 => PRXCRT bit 6 = 0 => 0x0F)
    dipsw_15k = (DEFAULT_DIPSW[0] | 0x01, DEFAULT_DIPSW[1], DEFAULT_DIPSW[2])
    _, _, work_15k, _ = _boot_to_ipl(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        dipsw=dipsw_15k,
    )
    assert work_15k[0x054C - 0x0400] == 0x0F, (
        f"Expected 15kHz PRXCRT=0x0F, got 0x{work_15k[0x054C - 0x0400]:02X}"
    )

    print("[PASS] 5. BIOS work area (0000:0400-05FF), IVT (INT 00h..1Fh), and 15/24 kHz CRT flags")


def test_286_shutdown_return(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    # (a) Direct BIOS shutdown return (itf_bank == 0, after normal boot)
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="i286",
        ext_mem_kb=2048,
    ) as emu:
        emu.breakpoints.add_exec_phys(0x1FC00, temporary=True)
        res = emu.run_until_break(max_frames=300, render=False)
        assert res.stop_reason == StopReason.OBSERVER_BREAK
        assert int(emu.snapshot().sys_io.itf_bank) == 0

        emu.mem.write_phys(0x01234, b"SHUT_OK!!")
        emu.mem.write_phys(0x003F0, struct.pack("<HH", 0x0000, 0x0200))
        emu.mem.write_phys(0x00404, struct.pack("<HH", 0x00F0, 0x0030))
        emu.mem.write_phys(0x02000, bytes([0xF4]))
        # Trigger stub: OUT 37h, 0Eh (SHUT0=0); OUT F0h, AL (CPU reset); HLT
        emu.mem.write_phys(0x01000, bytes([0xB0, 0x0E, 0xE6, 0x37, 0xE6, 0xF0, 0xF4]))
        emu.regs.update(cs=0x0100, ip=0x0000, ss=0x0030, sp=0x00E0)

        emu.breakpoints.add_exec_phys(0x02000, temporary=True)
        res2 = emu.run_until_break(max_frames=60, render=False)
        snap2 = emu.snapshot()
        assert res2.stop_reason == StopReason.OBSERVER_BREAK, (
            f"BIOS SHUT0=0 direct return failed: pc={snap2.cpu.cs:04X}:{snap2.cpu.ip:04X}"
        )
        assert emu.mem.read_phys(0x01234, 9) == b"SHUT_OK!!"
        assert (snap2.ppi.sys_port_c & 0x80) != 0, "SHUT0 should be restored to 1 after return"

    # (b) ITF passthrough shutdown return (itf_bank == 1 at power-on -> ITF -> BIOS -> RETF)
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="i286",
        ext_mem_kb=2048,
    ) as emu:
        assert int(emu.snapshot().sys_io.itf_bank) == 1
        emu.mem.write_phys(0x01234, b"PASS_OK!!")
        emu.mem.write_phys(0x003F0, struct.pack("<HH", 0x0000, 0x0200))
        emu.mem.write_phys(0x00404, struct.pack("<HH", 0x00F0, 0x0030))
        emu.mem.write_phys(0x00408, b"\x00\x00\x00\x00")
        emu.mem.write_phys(0x02000, bytes([0xF4]))
        emu.mem.write_phys(0x01000, bytes([0xB0, 0x0E, 0xE6, 0x37, 0xE6, 0xF0, 0xF4]))
        emu.regs.update(cs=0x0100, ip=0x0000, ss=0x0030, sp=0x00E0)

        emu.breakpoints.add_exec_phys(0x02000, temporary=True)
        res3 = emu.run_until_break(max_frames=60, render=False)
        snap3 = emu.snapshot()
        assert res3.stop_reason == StopReason.OBSERVER_BREAK, (
            f"ITF->BIOS SHUT0=0 passthrough failed: pc={snap3.cpu.cs:04X}:{snap3.cpu.ip:04X}"
        )
        assert int(snap3.sys_io.itf_bank) == 0
        assert emu.mem.read_phys(0x01234, 9) == b"PASS_OK!!"

    print("[PASS] 6. 80286 SHUT0=0 shutdown return (direct BIOS & ITF->BIOS passthrough)")


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Boot & layout verification suite for qb_bios.rom.")
    parser.add_argument("--bios", type=Path, default=DEFAULT_BIOS_ROM)
    parser.add_argument("--itf", type=Path, default=DEFAULT_ITF_ROM)
    parser.add_argument("--font", type=Path, default=DEFAULT_FONT_ROM)
    parser.add_argument("--sound", type=Path, default=DEFAULT_SOUND_ROM)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    test_binary_layout(args.bios)
    test_fdd_ipl_boot(args.bios, args.itf, args.font, args.sound)
    test_sasi_ext_rom_and_boot(args.bios, args.itf, args.font, args.sound)
    test_no_disk_int1e(args.bios, args.itf, args.font, args.sound)
    test_work_area_ivt_and_crt_modes(args.bios, args.itf, args.font, args.sound)
    test_286_shutdown_return(args.bios, args.itf, args.font, args.sound)
    print("\nALL qb_bios.rom BOOT & LAYOUT VERIFICATION TESTS PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
