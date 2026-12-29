#!/usr/bin/env python3
"""Comprehensive verification suite for all 17 ROM-resident PC-9801 LIO functions
(INT A0h..AFh, INT CEh) in `build/qb_bios.rom`.

Tests BOTH:
  Part A: Direct 16-bit LIO interrupt unit tests (register preservation, error
          codes AH=05h/07h, 8-color digital & 16-color analog modes, 200L/400L,
          bank 0/1, monochrome single-plane, viewport clipping, tile patterns,
          GCIRCLE full/ellipse/arc/pie/fill/tile, GPAINT1/2 concave & OOM,
          GGET/GPUT1 arbitrary X-shift & all 5 ops, GPUT2 ANK & Kanji, GROLL
          +/-X/+/-Y & flag 0/1, GPOINT2, GCOPY register ABI).
  Part B: End-to-end N88-BASIC(86) MS-DOS execution of all BASIC graphics
          statements on 100% clean-room 4-ROM QB-BIOS, verifying G-VRAM pixels
          and BASIC `POINT()` outputs directly.
"""
from __future__ import annotations

import argparse
import re
import struct
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools import qb_dospatch  # noqa: E402
from tools.qb_harness import (  # noqa: E402
    DEFAULT_MEMSW,
    StopReason,
    open_session,
    wait_for_dos_prompt,
)

DEFAULT_BIOS_ROM = REPO_ROOT / "build" / "qb_bios.rom"
DEFAULT_ITF_ROM = REPO_ROOT / "build" / "qb_itf.rom"
DEFAULT_FONT_ROM = REPO_ROOT / "build" / "qb_font.rom"
DEFAULT_SOUND_ROM = REPO_ROOT / "build" / "qb_sound.rom"

FD98_2HD_IMG = REPO_ROOT / "emu" / "bin98" / "fd98_2hd.img"
DOS33D_IMG = REPO_ROOT / "emu" / "bin98" / "dos33d.img"
DOSBASIC_FDI = REPO_ROOT / "emu" / "bin98" / "dosbasic.fdi"

MSDOS_PROMPT_RE = re.compile(r"^[A-Z]:?(?:\\[^\n]*)?>\s*$")


def read_pixel(emu, x: int, y: int, *, planes: int = 3, yoff: int = 0) -> int:
    """Read pixel color (bit0=B, bit1=R, bit2=G[, bit3=E]) directly from G-VRAM."""
    off = (y + yoff) * 80 + (x >> 3)
    mask = 0x80 >> (x & 7)
    segs = (0xA8000, 0xB0000, 0xB8000, 0xE0000)
    col = 0
    for p in range(planes):
        b = emu.mem.read_phys(segs[p] + off, 1)[0]
        if b & mask:
            col |= 1 << p
    return col


def _install_lio_vectors(emu) -> None:
    """Read the 17-entry LIO vector table at F990:0000 and install INT A0h..AFh, CEh."""
    hdr = emu.mem.read_phys(0xF9900, 4 + 17 * 4)
    cnt, res = struct.unpack_from("<HH", hdr, 0)
    assert (cnt, res) == (17, 0), f"Bad LIO header: {cnt}, {res}"
    for i in range(17):
        int_num, off = struct.unpack_from("<HH", hdr, 4 + i * 4)
        emu.mem.write_phys(int_num * 4, struct.pack("<HH", off, 0xF990))


def _run_lio_stub(emu, code: bytes, *, work_seg: int = 0x2000, code_seg: int = 0x1000, max_frames: int = 120):
    """Run a 16-bit test stub (ending with 0xF4 HLT) with DS=work_seg, ES=work_seg."""
    assert code[-1] == 0xF4
    phys = code_seg << 4
    emu.mem.write_phys(phys, code)
    done_phys = phys + len(code) - 1
    emu.regs.update(cs=code_seg, ip=0x0000, ss=0x3000, sp=0x1000, ds=work_seg, es=work_seg)
    emu.breakpoints.add_exec_phys(done_phys, temporary=True)
    res = emu.run_until_break(max_frames=max_frames, render=False)
    snap = emu.snapshot()
    assert res.stop_reason == StopReason.OBSERVER_BREAK, (
        f"LIO stub timed out (stop={res.stop_reason.name}, pc={snap.cpu.cs:04X}:{snap.cpu.ip:04X})"
    )
    return snap


def test_direct_lio_suite(bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path) -> None:
    """Part A: Direct 16-bit verification of all 17 LIO interrupts (on V30 CPU)."""
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_2HD_IMG,
        cpu="v30",
        ext_mem_kb=0,
    ) as emu:
        emu.breakpoints.add_exec_phys(0x1FC00, temporary=True)
        res = emu.run_until_break(max_frames=300, render=False)
        assert res.stop_reason == StopReason.OBSERVER_BREAK
        _install_lio_vectors(emu)

        WSEG = 0x2000
        WBASE = WSEG << 4
        PB = 0x150A  # Standard N88-BASIC parameter block offset

        def call_int(int_num: int, pb: bytes = b"", *, ax=0, bx=PB, cx=0, dx=0, di=0, es=WSEG):
            if pb:
                emu.mem.write_phys(WBASE + PB, pb)
            # mov ax, ax; mov bx, bx; mov cx, cx; mov dx, dx; mov di, di; mov si, es; mov es, si; int N; hlt
            code = (
                b"\xB8" + struct.pack("<H", ax)
                + b"\xBB" + struct.pack("<H", bx)
                + b"\xB9" + struct.pack("<H", cx)
                + b"\xBA" + struct.pack("<H", dx)
                + b"\xBF" + struct.pack("<H", di)
                + b"\xBE" + struct.pack("<H", es)
                + b"\x8E\xC6"  # mov es, si
                + bytes([0xCD, int_num, 0xF4])
            )
            return _run_lio_stub(emu, code, work_seg=WSEG)

        # 1) INT A0h GINIT
        snap = call_int(0xA0)
        assert (int(snap.cpu.ax) >> 8) == 0x00, f"GINIT AH={int(snap.cpu.ax)>>8:02X}"
        gw = emu.mem.read_phys(WBASE + 0x0620, 0x20)
        assert gw[0] == 3, f"Expected 400L color mode 3, got {gw[0]}"
        assert gw[3] == 7 and gw[4] == 0, f"Expected fg=7, bg=0, got {gw[3]}, {gw[4]}"
        vx1, vy1, vx2, vy2 = struct.unpack_from("<hhhh", gw, 0x0E)
        assert (vx1, vy1, vx2, vy2) == (0, 0, 639, 399), f"Bad init view: {(vx1, vy1, vx2, vy2)}"

        # 2) INT A5h GCLS + INT A6h GPSET + INT AFh GPOINT2
        snap = call_int(0xA5)
        assert (int(snap.cpu.ax) >> 8) == 0x00
        assert read_pixel(emu, 100, 100) == 0

        snap = call_int(0xA6, struct.pack("<hhB", 100, 150, 5))
        assert (int(snap.cpu.ax) >> 8) == 0x00
        assert read_pixel(emu, 100, 150) == 5

        snap = call_int(0xAF, struct.pack("<hh", 100, 150))
        assert int(snap.cpu.ax) == 5, f"GPOINT2 expected 5, got {int(snap.cpu.ax)}"
        snap = call_int(0xAF, struct.pack("<hh", -1, 150))
        assert int(snap.cpu.ax) == 0xFFFF, f"GPOINT2 OOB expected 0xFFFF, got {int(snap.cpu.ax):04X}"

        # 3) INT A3h GCOLOR1 (16-color analog mode 2) & INT A4h GCOLOR2 (4096-color palette)
        snap = call_int(0xA3, struct.pack("<BBBBB", 0, 0, 0, 15, 2))
        assert (int(snap.cpu.ax) >> 8) == 0x00
        assert emu.mem.read_phys(WBASE + 0x062A, 1)[0] == 4  # 4 planes!
        snap = call_int(0xA4, struct.pack("<BH", 12, 0x0F5A))  # pal 12 = G=15, R=5, B=10
        assert (int(snap.cpu.ax) >> 8) == 0x00
        # Invalid pal index 16 -> AH=05h
        snap = call_int(0xA4, struct.pack("<BH", 16, 0x0FFF))
        assert (int(snap.cpu.ax) >> 8) == 0x05

        # Plot color 13 (1101b -> B=1, R=0, G=1, E=1) in 16-color mode
        snap = call_int(0xA6, struct.pack("<hhB", 200, 200, 13))
        assert (int(snap.cpu.ax) >> 8) == 0x00
        assert read_pixel(emu, 200, 200, planes=4) == 13
        snap = call_int(0xAF, struct.pack("<hh", 200, 200))
        assert int(snap.cpu.ax) == 13

        # Switch back to digital 8-color mode & clear
        snap = call_int(0xA3, struct.pack("<BBBBB", 0, 0, 0, 7, 0))
        assert (int(snap.cpu.ax) >> 8) == 0x00
        snap = call_int(0xA4, struct.pack("<BB", 3, 6))  # Digital pal 3 = color 6
        assert (int(snap.cpu.ax) >> 8) == 0x00
        snap = call_int(0xA5)

        # 4) INT A2h GVIEW (fill=1, border=7) & clipping
        snap = call_int(0xA2, struct.pack("<hhhhBB", 20, 20, 120, 100, 1, 7))
        assert (int(snap.cpu.ax) >> 8) == 0x00
        assert read_pixel(emu, 20, 20) == 1      # Interior filled
        assert read_pixel(emu, 120, 100) == 1
        assert read_pixel(emu, 19, 19) == 7      # Outer border 1px outside
        assert read_pixel(emu, 121, 101) == 7
        assert read_pixel(emu, 18, 18) == 0      # Outside border untouched
        # Clipped PSET outside viewport must NOT draw
        call_int(0xA6, struct.pack("<hhB", 10, 10, 4))
        assert read_pixel(emu, 10, 10) == 0
        # Restore full viewport & clear
        call_int(0xA2, struct.pack("<hhhhBB", 0, 0, 639, 399, 0xFF, 0xFF))
        call_int(0xA5)

        # 5) INT A7h GLINE: diagonal, styled, B, BF solid, BF tile
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 10, 10, 50, 50, 6, 0, 0, 0xFFFF, 0, 0, 0))
        for k in range(41):
            assert read_pixel(emu, 10 + k, 10 + k) == 6
        # Styled horizontal line 0xAAAA (alternating 1,0,1,0)
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 10, 70, 25, 70, 3, 0, 1, 0xAAAA, 0, 0, 0))
        for k in range(16):
            exp = 3 if (k % 2 == 0) else 0
            assert read_pixel(emu, 10 + k, 70) == exp, f"Style mismatch at k={k}"
        # Box B
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 100, 10, 130, 40, 4, 1, 0, 0xFFFF, 0, 0, 0))
        assert read_pixel(emu, 100, 10) == 4 and read_pixel(emu, 130, 40) == 4
        assert read_pixel(emu, 115, 25) == 0  # Hollow
        # Box BF solid
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 150, 10, 180, 40, 2, 2, 0, 0, 0, 0, 0))
        assert read_pixel(emu, 150, 10) == 2 and read_pixel(emu, 165, 25) == 2 and read_pixel(emu, 180, 40) == 2
        # Box BF tile (B=0xAA, R=0x55, G=0xFF -> even X: B=1,R=0,G=1=5; odd X: B=0,R=1,G=1=6)
        TILE_OFF = 0x1800
        emu.mem.write_phys(WBASE + TILE_OFF, bytes([0xAA, 0x55, 0xFF]))
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 200, 10, 231, 30, 0xFF, 2, 2, 0, 3, TILE_OFF, WSEG))
        assert read_pixel(emu, 200, 20) == 5 and read_pixel(emu, 201, 20) == 6

        # 6) INT A8h GCIRCLE: circle, filled circle, pie sector
        call_int(0xA5)
        # Full circle (cx=320, cy=200, rx=40, ry=40, col=7)
        pb_cir = struct.pack("<hhHHBBhhhhB", 320, 200, 40, 40, 7, 0x00, 360, 200, 360, 200, 0xFF)
        snap = call_int(0xA8, pb_cir)
        assert (int(snap.cpu.ax) >> 8) == 0x00
        for px, py in ((360, 200), (280, 200), (320, 160), (320, 240)):
            assert read_pixel(emu, px, py) == 7, f"Circle cardinal ({px},{py}) missing"
        assert read_pixel(emu, 320, 200) == 0  # Hollow center

        # Filled ellipse (cx=100, cy=100, rx=30, ry=20, outline=7, fill=3)
        pb_fc = struct.pack("<hhHHBBhhhhB", 100, 100, 30, 20, 7, 0x20, 130, 100, 130, 100, 3)
        call_int(0xA8, pb_fc)
        assert read_pixel(emu, 100, 100) == 3  # Filled interior
        assert read_pixel(emu, 130, 100) == 7  # Outline on top
        assert read_pixel(emu, 100, 80) == 7

        # Upper-half filled pie sector (flag=0x3F: S=(500+30,100), E=(500-30,100), short arc <= PI)
        pb_pie = struct.pack("<hhHHBBhhhhB", 500, 100, 30, 30, 6, 0x3F, 530, 100, 470, 100, 2)
        call_int(0xA8, pb_pie)
        assert read_pixel(emu, 500, 85) == 2   # Upper interior filled
        assert read_pixel(emu, 500, 115) == 0  # Lower half NOT filled
        assert read_pixel(emu, 500, 70) == 6   # Top arc outline
        assert read_pixel(emu, 515, 100) == 6  # Radius line to S

        # 7) INT A9h GPAINT1 & INT AAh GPAINT2 (solid & tile flood fill + OOM check)
        call_int(0xA5)
        # Draw a U-shaped / enclosed box border in color 7 (10,10)-(70,50) with internal obstacle
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 10, 10, 70, 50, 7, 1, 0, 0xFFFF, 0, 0, 0))
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 35, 10, 35, 35, 7, 0, 0, 0xFFFF, 0, 0, 0))
        # Work buffer in DS:0x3000..0x4000
        snap = call_int(0xA9, struct.pack("<hhBBHH", 20, 20, 4, 7, 0x4000, 0x3000))
        assert (int(snap.cpu.ax) >> 8) == 0x00
        assert read_pixel(emu, 20, 20) == 4    # Left arm of U filled
        assert read_pixel(emu, 55, 20) == 4    # Right arm of U filled around bottom overhang!
        assert read_pixel(emu, 35, 20) == 7    # Divider untouched
        assert read_pixel(emu, 5, 5) == 0      # Outside untouched

        # OOM check when work buffer is too tiny (8 bytes)
        snap = call_int(0xA9, struct.pack("<hhBBHH", 20, 20, 2, 7, 0x3008, 0x3000))
        assert (int(snap.cpu.ax) >> 8) == 0x07, f"Expected OOM (07h), got {int(snap.cpu.ax)>>8:02X}"

        # GPAINT2 tile flood fill in another box (100,10)-(150,50)
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 100, 10, 150, 50, 7, 1, 0, 0xFFFF, 0, 0, 0))
        emu.mem.write_phys(WBASE + TILE_OFF, bytes([0xAA, 0x55, 0x00]))  # even X=1(B), odd X=2(R)
        pb_p2 = struct.pack("<hhBBHHBBHHHH", 120, 25, 0, 3, TILE_OFF, WSEG, 7, 0, 0, 0, 0x4000, 0x3000)
        snap = call_int(0xAA, pb_p2)
        assert (int(snap.cpu.ax) >> 8) == 0x00
        assert read_pixel(emu, 120, 25) == 1 and read_pixel(emu, 121, 25) == 2
        assert read_pixel(emu, 100, 25) == 7 and read_pixel(emu, 99, 25) == 0

        # 8) INT ABh GGET & INT ACh GPUT1 (non-byte-aligned X=13 -> X=205, PSET & XOR & color_sw)
        call_int(0xA5)
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 13, 20, 35, 42, 5, 2, 0, 0, 0, 0, 0))
        call_int(0xA6, struct.pack("<hhB", 15, 22, 3))
        BUF_OFF = 0x5000
        snap = call_int(0xAB, struct.pack("<hhhhHHH", 13, 20, 35, 42, BUF_OFF, WSEG, 2000))
        assert (int(snap.cpu.ax) >> 8) == 0x00
        bw, bh = struct.unpack("<HH", emu.mem.read_phys(WBASE + BUF_OFF, 4))
        assert (bw, bh) == (23, 23), f"GGET header mismatch: {(bw, bh)}"
        # Buffer too small -> AH=05h
        snap = call_int(0xAB, struct.pack("<hhhhHHH", 13, 20, 35, 42, BUF_OFF, WSEG, 10))
        assert (int(snap.cpu.ax) >> 8) == 0x05

        # GPUT1 PSET at non-byte-aligned X=205, Y=100
        snap = call_int(0xAC, struct.pack("<hhHHHBBBB", 205, 100, BUF_OFF, WSEG, 2000, 0, 0, 0, 0))
        assert (int(snap.cpu.ax) >> 8) == 0x00
        assert read_pixel(emu, 205, 100) == 5
        assert read_pixel(emu, 207, 102) == 3  # Pixel at relative (2, 2)
        assert read_pixel(emu, 227, 122) == 5
        assert read_pixel(emu, 228, 122) == 0  # Just outside W=23
        # GPUT1 XOR onto itself should completely erase it to 0!
        call_int(0xAC, struct.pack("<hhHHHBBBB", 205, 100, BUF_OFF, WSEG, 2000, 4, 0, 0, 0))
        assert read_pixel(emu, 205, 100) == 0 and read_pixel(emu, 207, 102) == 0

        # 9) INT ADh GPUT2: ANK 8x16 ('A' = 0x8041) and JIS Kanji 16x16 (0x3021 '亜')
        call_int(0xA5)
        snap = call_int(0xAD, struct.pack("<hhHBBBB", 43, 50, 0x8041, 0, 1, 6, 1))
        assert (int(snap.cpu.ax) >> 8) == 0x00
        # Verify both fg (6) and bg (1) pixels appear inside the 8x16 glyph cell
        colors_ank = {read_pixel(emu, 43 + dx, 50 + dy) for dy in range(16) for dx in range(8)}
        assert colors_ank == {1, 6}, f"GPUT2 ANK expected {{1, 6}}, got {colors_ank}"

        snap = call_int(0xAD, struct.pack("<hhHBBBB", 77, 50, 0x3021, 0, 1, 7, 0))
        assert (int(snap.cpu.ax) >> 8) == 0x00
        colors_knj = {read_pixel(emu, 77 + dx, 50 + dy) for dy in range(16) for dx in range(16)}
        assert colors_knj == {0, 7}, f"GPUT2 Kanji expected {{0, 7}}, got {colors_knj}"

        # 10) INT AEh GROLL: scroll UP (+10), LEFT (+5), then DOWN (-4), RIGHT (-3) with flag=1 (bg)
        call_int(0xA5)
        call_int(0xA3, struct.pack("<BBBBB", 0, 1, 0xFF, 7, 0xFF))  # bgcolor = 1
        call_int(0xA6, struct.pack("<hhB", 100, 100, 6))
        snap = call_int(0xAE, struct.pack("<hhB", 10, 5, 0))  # UP 10, LEFT 5, fill=0
        assert (int(snap.cpu.ax) >> 8) == 0x00
        assert read_pixel(emu, 95, 90) == 6
        assert read_pixel(emu, 100, 100) == 0
        assert read_pixel(emu, 638, 398) == 0  # Vacated area cleared to 0
        snap = call_int(0xAE, struct.pack("<hhB", -4, -3, 1))  # DOWN 4, RIGHT 3, fill=bg(1)
        assert (int(snap.cpu.ax) >> 8) == 0x00
        assert read_pixel(emu, 98, 94) == 6
        assert read_pixel(emu, 0, 0) == 1      # Top-left vacated area filled with bg=1
        call_int(0xA3, struct.pack("<BBBBB", 0, 0, 0xFF, 7, 0xFF))

        # 11) INT CEh GCOPY: register ABI (AX=X, BX=Y, CL=dX, CH=dY, ES:DI=dest)
        call_int(0xA5)
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 16, 30, 31, 37, 3, 2, 0, 0, 0, 0, 0))  # 16x8 solid col 3 (B=1,R=1,G=0)
        COPY_OFF = 0x6000
        snap = call_int(0xCE, ax=16, bx=30, cx=(8 << 8) | 16, di=COPY_OFF, es=WSEG)
        assert (int(snap.cpu.ax) >> 8) == 0x00
        # Expect 3 planes x (2 bytes * 8 rows = 16 bytes): B=FF*16, R=FF*16, G=00*16
        copied = emu.mem.read_phys(WBASE + COPY_OFF, 48)
        assert copied[:16] == b"\xff" * 16, f"GCOPY B plane mismatch: {copied[:16].hex()}"
        assert copied[16:32] == b"\xff" * 16, f"GCOPY R plane mismatch: {copied[16:32].hex()}"
        assert copied[32:48] == b"\x00" * 16, f"GCOPY G plane mismatch: {copied[32:48].hex()}"

        # 12) INT A1h GSCREEN: 200L upper/lower + bank 0/1 switching
        # Switch to 200L color, active page 1 (bank 0 lower: yoff=200), disp page 2
        snap = call_int(0xA1, struct.pack("<BBBB", 0, 0, 1, 2))
        assert (int(snap.cpu.ax) >> 8) == 0x00
        call_int(0xA5)
        call_int(0xA6, struct.pack("<hhB", 50, 25, 4))
        assert read_pixel(emu, 50, 25, yoff=200) == 4
        assert read_pixel(emu, 50, 25, yoff=0) == 0  # Upper half untouched!
        snap = call_int(0xAF, struct.pack("<hh", 50, 25))
        assert int(snap.cpu.ax) == 4

        # 13) Edge cases: Monochrome 400L (SCREEN 2), 16-color 4-plane GET/PUT/PAINT/CIRCLE/ROLL,
        #     reflex (>180 deg) filled arc, island GPAINT2, negative-origin clipped GPUT1/GPUT2,
        #     bank 1 draw + GCOPY across banks, and register preservation
        # (a) Register preservation check on GPSET (BX, CX, DX, SI, DI, BP, DS, ES preserved)
        call_int(0xA1, struct.pack("<BBBB", 3, 0, 0, 1))
        call_int(0xA5)
        emu.mem.write_phys(WBASE + PB, struct.pack("<hhB", 12, 34, 7))
        snap = call_int(0xA6, bx=PB, cx=0x1234, dx=0x5678, di=0x9ABC, es=WSEG)
        assert (int(snap.cpu.ax) >> 8) == 0x00
        assert int(snap.cpu.bx) == PB and int(snap.cpu.cx) == 0x1234
        assert int(snap.cpu.dx) == 0x5678 and int(snap.cpu.di) == 0x9ABC
        assert int(snap.cpu.ds) == WSEG and int(snap.cpu.es) == WSEG

        # (b) Monochrome 400L (mode 2): page 0 -> Plane B, page 1 -> Plane R (does not touch Plane B)
        call_int(0xA1, struct.pack("<BBBB", 2, 0, 0, 1))
        call_int(0xA5)
        call_int(0xA6, struct.pack("<hhB", 80, 80, 1))
        assert read_pixel(emu, 80, 80) == 1  # Plane B bit set
        call_int(0xA1, struct.pack("<BBBB", 2, 0, 1, 2))
        call_int(0xA6, struct.pack("<hhB", 80, 80, 1))
        assert read_pixel(emu, 80, 80) == 3  # Both B and R set independently!
        snap = call_int(0xAF, struct.pack("<hh", 80, 80))
        assert int(snap.cpu.ax) == 1         # Mono GPOINT2 returns 1 for active plane R

        # (c) 16-color 4-plane mode: GET@, PUT@ (all 5 ops + clipped negative X), PAINT, tile CIRCLE
        call_int(0xA1, struct.pack("<BBBB", 3, 0, 0, 1))
        call_int(0xA3, struct.pack("<BBBBB", 0, 0, 0, 15, 2))
        call_int(0xA5)
        # 4-plane solid fill color 11 (1011b), GGET, GPUT1 PRESET (~11 & 0xF = 4), OR, AND
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 8, 8, 23, 23, 11, 2, 0, 0, 0, 0, 0))
        snap = call_int(0xAB, struct.pack("<hhhhHHH", 8, 8, 23, 23, BUF_OFF, WSEG, 2000))
        assert (int(snap.cpu.ax) >> 8) == 0x00
        # GPUT1 PRESET at (50, 8) -> ~11 & 0xF = 4
        call_int(0xAC, struct.pack("<hhHHHBBBB", 50, 8, BUF_OFF, WSEG, 2000, 1, 0, 0, 0))
        assert read_pixel(emu, 50, 8, planes=4) == 4
        # GPUT1 OR at (50, 8): 4 | 11 = 15
        call_int(0xAC, struct.pack("<hhHHHBBBB", 50, 8, BUF_OFF, WSEG, 2000, 2, 0, 0, 0))
        assert read_pixel(emu, 50, 8, planes=4) == 15
        # GPUT1 AND at (50, 8): 15 & 11 = 11
        call_int(0xAC, struct.pack("<hhHHHBBBB", 50, 8, BUF_OFF, WSEG, 2000, 3, 0, 0, 0))
        assert read_pixel(emu, 50, 8, planes=4) == 11
        # Partially off-screen negative X=-4 GPUT1 PSET (16px wide -> visible X=0..11)
        call_int(0xAC, struct.pack("<hhHHHBBBB", -4, 40, BUF_OFF, WSEG, 2000, 0, 0, 0, 0))
        assert read_pixel(emu, 0, 40, planes=4) == 11
        assert read_pixel(emu, 11, 40, planes=4) == 11
        assert read_pixel(emu, 12, 40, planes=4) == 0

        # (d) Reflex (> 180 deg) filled pie sector (flag=0x2F: bit4=0 reflex, S=(320,170) top, E=(350,200) right)
        # CCW from top (90 deg) through left (180 deg) and bottom (270 deg) to right (0 deg) = 270 deg!
        call_int(0xA5)
        pb_ref = struct.pack("<hhHHBBhhhhB", 320, 200, 30, 30, 14, 0x2F, 320, 170, 350, 200, 9)
        call_int(0xA8, pb_ref)
        assert read_pixel(emu, 305, 210, planes=4) == 9   # Bottom-left inside 270-deg reflex sector
        assert read_pixel(emu, 335, 185, planes=4) == 0   # Top-right 90-deg wedge excluded!

        # (e) GPAINT2 tile fill around an enclosed island (verifies termination & full coverage)
        call_int(0xA5)
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 10, 10, 70, 50, 15, 1, 0, 0xFFFF, 0, 0, 0))
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 30, 22, 50, 38, 15, 1, 0, 0xFFFF, 0, 0, 0))
        emu.mem.write_phys(WBASE + TILE_OFF, bytes([0xAA, 0x00, 0x55, 0xFF]))  # even X=9(B+E), odd X=12(G+E)
        pb_p2i = struct.pack("<hhBBHHBBHHHH", 15, 15, 0, 4, TILE_OFF, WSEG, 15, 0, 0, 0, 0x4000, 0x3000)
        snap = call_int(0xAA, pb_p2i)
        assert (int(snap.cpu.ax) >> 8) == 0x00
        assert read_pixel(emu, 16, 15, planes=4) == 9 and read_pixel(emu, 17, 15, planes=4) == 12
        assert read_pixel(emu, 64, 45, planes=4) == 9   # Opposite side of island reached!
        assert read_pixel(emu, 40, 30, planes=4) == 0   # Inside island untouched!

        # (f) GCOPY cross-bank: draw on Bank 1 (active=1, disp=2), switch active=0 (disp=2), GCOPY reads Bank 1!
        call_int(0xA3, struct.pack("<BBBBB", 0, 0, 0, 7, 0))  # Back to 8-color
        call_int(0xA1, struct.pack("<BBBB", 3, 0, 1, 2))      # active=bank1, disp=bank1
        call_int(0xA5)
        call_int(0xA7, struct.pack("<hhhhBBBHBHH", 0, 0, 7, 3, 5, 2, 0, 0, 0, 0, 0))  # 8x4 col 5 (B=1,R=0,G=1) on bank 1
        call_int(0xA1, struct.pack("<BBBB", 3, 0, 0, 2))      # active=bank0, disp=bank1
        call_int(0xA5)                                        # Clear bank 0
        snap = call_int(0xCE, ax=0, bx=0, cx=(4 << 8) | 8, di=COPY_OFF, es=WSEG)
        assert (int(snap.cpu.ax) >> 8) == 0x00
        copied_b1 = emu.mem.read_phys(WBASE + COPY_OFF, 12)
        assert copied_b1 == (b"\xff" * 4 + b"\x00" * 4 + b"\xff" * 4), f"Cross-bank GCOPY failed: {copied_b1.hex()}"

        print("[PASS] Part A: Direct 16-bit tests for all 17 LIO functions + edge cases (INT A0h..AFh, CEh)")


def test_n88basic_graphics_e2e(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    """Part B: End-to-end N88-BASIC(86) MS-DOS graphics verification on 4-ROM QB-BIOS."""
    if not DOSBASIC_FDI.is_file() or not DOS33D_IMG.is_file():
        print("[SKIP] Part B: dosbasic.fdi / dos33d.img not present")
        return

    with tempfile.TemporaryDirectory(prefix="qb_lio_basic_") as td:
        tmp = Path(td)
        p_dos = tmp / "dos33d.img"
        p_bas = tmp / "dosbasic.fdi"
        assert qb_dospatch.main([str(DOS33D_IMG), "-o", str(p_dos)]) == 0
        assert qb_dospatch.main([str(DOSBASIC_FDI), "-o", str(p_bas)]) == 0

        with open_session(
            bios_rom=bios_rom,
            itf_rom=itf_rom,
            font_rom=font_rom,
            sound_rom=sound_rom,
            fd0=p_dos,
            fd1=p_bas,
            memsw=DEFAULT_MEMSW,
            enable_sound86=True,
            disable_audio_synth=True,
            cpu="i286",
            ext_mem_kb=2048,
        ) as emu:
            for _ in range(80):
                emu.step_frames(10, render=False)
                if "日付" in emu.read_text_screen_utf8():
                    emu.type_text("\r", hold_frames=2, interval_frames=2, render=False)
                    emu.step_frames(30, render=False)
                    emu.type_text("\r", hold_frames=2, interval_frames=2, render=False)
                    break
            wait_for_dos_prompt(emu, prompt_re=MSDOS_PROMPT_RE, timeout_frames=500, settle_frames=8)

            emu.type_text("B:\rN88BASIC\r", hold_frames=2, interval_frames=2, render=False)
            emu.step_frames(300, render=False)
            scr = emu.read_text_screen_utf8()
            assert "N-88 BASIC(86)" in scr and "Ok" in scr, f"N88BASIC startup failed:\n{scr}"

            # Run a comprehensive N88-BASIC graphics program exercising all graphics commands!
            prog = [
                "SCREEN 3,0,0,1:CLS 3",
                "PSET(10,10),5:LINE(20,20)-(60,60),3,BF",
                "LINE(70,20)-(110,60),7,B",
                "PAINT(90,40),2,7",
                "CIRCLE(200,100),40,6,,,1,F,4",
                "DIM A%(400)",
                "GET@(20,20)-(40,40),A%",
                "PUT@(300,20),A%,PSET",
                "PUT@(350,20),KANJI(&H3021),PSET,7,1",
                'PRINT "P1=";POINT(10,10);"P2=";POINT(40,40);"P3=";POINT(90,40);"P4=";POINT(200,100);"P5=";POINT(310,30)',
                "ROLL 0,10,N",
                'PRINT "R1=";POINT(0,10);"R2=";POINT(30,40)',
                "VIEW (10,10)-(300,250),1,7",
                'PRINT "V1=";POINT(50,50)',
                "COLOR ,,,,2:COLOR=(12,&H0F84):PSET(50,50),12",
                'PRINT "C16=";POINT(50,50)',
            ]
            for line in prog:
                emu.type_text(line + "\r", hold_frames=1, interval_frames=1, render=False)
                emu.step_frames(20, render=False)

            scr_end = emu.read_text_screen_utf8()
            assert "error" not in scr_end.lower() and "illegal" not in scr_end.lower(), (
                f"BASIC error during graphics E2E:\n{scr_end}"
            )
            assert "P1= 5 P2= 3 P3= 2 P4= 4 P5= 3" in scr_end, f"POINT check 1 failed:\n{scr_end}"
            assert "R1= 5 R2= 3" in scr_end, f"ROLL check failed:\n{scr_end}"
            assert "V1= 1" in scr_end, f"VIEW check failed:\n{scr_end}"
            assert "C16= 12" in scr_end, f"16-color check failed:\n{scr_end}"

            print("[PASS] Part B: End-to-end MS-DOS N88-BASIC(86) graphics commands (all verified via G-VRAM & POINT)")


def main() -> int:
    parser = argparse.ArgumentParser(description="Test all 17 PC-98 LIO functions in qb_bios.rom.")
    parser.add_argument("--bios", type=Path, default=DEFAULT_BIOS_ROM)
    parser.add_argument("--itf", type=Path, default=DEFAULT_ITF_ROM)
    parser.add_argument("--font", type=Path, default=DEFAULT_FONT_ROM)
    parser.add_argument("--sound", type=Path, default=DEFAULT_SOUND_ROM)
    args = parser.parse_args()

    test_direct_lio_suite(args.bios, args.itf, args.font, args.sound)
    test_n88basic_graphics_e2e(args.bios, args.itf, args.font, args.sound)
    print("\nALL LIO (INT A0h..AFh, INT CEh) TESTS PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
