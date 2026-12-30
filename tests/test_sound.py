#!/usr/bin/env python3
"""Verification test suite for `build/qb_sound.rom` (16 KB Sound BIOS ROM).

Verifies:
  1) Exact binary size (0x4000 / 16,384 bytes), Sound BIOS header at +0x2E00
     (`01 00 00 00 D2 00 08 00`), absence of `55 AA` at +0x0009, clean-room ID,
     and no third-party copyright strings.
  2) Live QuteBee-Debug boot into N88-BASIC(86) with SW4 bit 3 enabled
     (`memsw[3] = 0x08`) and `sound_rom = build/qb_sound.rom`:
       - Full 16KB ROM is mapped at `0xCC000..0xCFFFF`.
       - N88-BASIC(86) calls `CC00:0000`, installing `INT D2h = CEE0:0008`,
         and reaches `Ok` cleanly.
       - Pre-INIT `INT D2h` safety guard returns cleanly via `IRET` preserving
         all registers & SP.
  3) `INT D2h` Sound BIOS hardware & audio verification:
       - `AH=00h` INIT: stores `0000:05E0`, preserves caller ring descriptors,
         detects IRQ12 via OPN reg `0x0E`, hooks `INT 14h`.
       - `AH=11h`/`10h` WRITE/READ REG: hardware round-trip on SSG reg `0x00`
         and shadow round-trip on FM reg `0xB0`.
       - `AH=16h`/`17h`/`18h` 51-byte PC-98 FM voice parameter block & single-param R/W.
       - `AH=13h` NOTE (`O4 A = 45 / 0x2D`) + `AH=19h` STOP: live audible FM & SSG
         audio output followed by clean silence.
       - `AH=01h` PLAY (28-byte table with 4-byte header + 2-byte `(note, dur)` stream)
         + `AH=1Dh` PROC ON END: Timer B IRQ12 multi-channel playback & callback.
  4) FreeDOS(98) boot and real PC-98 game (`ぷよぷよ`) OPNA audio playback
     with `qb_font.rom` + `qb_sound.rom` (without `sound_ux.rom`).
  5) MS-DOS N88-BASIC(86) v6.1 (`dosbasic.fdi`: `N88BASIC /E:SOUND`) live
     `CLEAR &H800` -> `PLAY ALLOC` -> `PLAY "O4CDEFGAB>C"` & multi-channel FM+SSG test.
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
    DEFAULT_MEMSW,
    StopReason,
    open_session,
    wait_for_dos_prompt,
)
from tools.verify_rom_sizes import EXPECTED_ROM_SIZES, verify_rom_file  # noqa: E402

DEFAULT_SOUND_ROM = REPO_ROOT / "build" / "qb_sound.rom"
DEFAULT_FONT_ROM = REPO_ROOT / "build" / "qb_font.rom"
FD98_IMG = REPO_ROOT / "emu" / "bin98" / "fd98_2hd.img"
DOS33D_IMG = REPO_ROOT / "emu" / "bin98" / "dos33d.img"
DOSBASIC_FDI = REPO_ROOT / "emu" / "bin98" / "dosbasic.fdi"
PUYO_A = REPO_ROOT / "emu" / "bin98" / "games" / "ぷよぷよ_A.FDI"
PUYO_B = REPO_ROOT / "emu" / "bin98" / "games" / "ぷよぷよ_B.FDI"

SOUND_BIOS_HEADER_EXPECTED = bytes([0x01, 0x00, 0x00, 0x00, 0xD2, 0x00, 0x08, 0x00])

# Global status area offsets in Sound BIOS work segment (DS:0x0C0..0x0FF)
WA_TEMPO = 0x00C0
WA_INIT_FLAG = 0x00C1
WA_PLAYING = 0x00C2
WA_ACTIVE_MASK = 0x00C3
WA_IRQ_NUM = 0x00C4
WA_IRQ_VEC = 0x00C5
WA_IRQ_COUNT = 0x00CE


def _peak_audio(emu, frames: int) -> tuple[float, int]:
    peak = 0.0
    nz = 0
    for _ in range(frames):
        emu.step_frame(render=False)
        samples, *_ = emu.audio_view()
        if len(samples):
            p = max(abs(x) for x in samples)
            if p > 0.005:
                nz += 1
            if p > peak:
                peak = p
    return peak, nz


def _call_int_d2(
    emu,
    *,
    code_seg: int,
    ax: int,
    bx: int = 0x1122,
    cx: int = 0x3344,
    dx: int = 0x5566,
    si: int = 0x7788,
    di: int = 0x99AA,
    bp: int = 0xBBCC,
    ds: int = 0x1234,
    es: int = 0x5678,
    expect_bx_preserved: bool = True,
) -> int:
    """Execute `INT 0xD2; JMP $` in scratch RAM and verify clean IRET & register preservation."""
    code_phys = code_seg << 4
    emu.mem.write_phys(code_phys, bytes([0xCD, 0xD2, 0xEB, 0xFE]))  # INT D2h; JMP $
    test_sp = 0x0400
    emu.regs.update(
        cs=code_seg,
        ip=0x0000,
        ss=code_seg,
        sp=test_sp,
        ax=ax,
        bx=bx,
        cx=cx,
        dx=dx,
        si=si,
        di=di,
        bp=bp,
        ds=ds,
        es=es,
    )
    emu.breakpoints.add_exec_phys(code_phys + 2, temporary=True)
    res = emu.run_until_break(500_000)
    assert res.stop_reason == StopReason.OBSERVER_BREAK, (
        f"INT D2h (AX=0x{ax:04X}) did not return cleanly (stop={res.stop_reason.name})"
    )
    r = emu.regs
    assert (r.cs, r.ip) == (code_seg, 2)
    assert r.sp == test_sp, f"INT D2h unbalanced SP=0x{r.sp:04X} (expected 0x{test_sp:04X})"
    expected = {
        "ax": ax,
        "cx": cx,
        "dx": dx,
        "si": si,
        "di": di,
        "bp": bp,
        "ds": ds,
        "es": es,
    }
    if expect_bx_preserved:
        expected["bx"] = bx
    for name, val in expected.items():
        actual = getattr(r, name)
        assert actual == val, (
            f"INT D2h (AX=0x{ax:04X}) clobbered {name.upper()}: "
            f"got 0x{actual:04X}, expected 0x{val:04X}"
        )
    return int(r.bx)


def verify_binary_layout(sound_path: Path) -> bytes:
    res = verify_rom_file("sound", sound_path)
    if not res.ok:
        raise AssertionError(f"Sound ROM size check failed: {res.status} ({sound_path})")

    data = sound_path.read_bytes()
    assert len(data) == EXPECTED_ROM_SIZES["sound"] == 0x4000
    assert data[0x0009:0x000B] != b"\x55\xAA", "Unexpected 55 AA header at +0x0009"

    hdr = data[0x2E00:0x2E08]
    assert hdr == SOUND_BIOS_HEADER_EXPECTED, (
        f"Sound BIOS header mismatch at +0x2E00: got {hdr.hex()}, "
        f"expected {SOUND_BIOS_HEADER_EXPECTED.hex()}"
    )
    assert b"NEC Corporation" not in data, "Unexpected third-party copyright string in ROM"
    assert b"QB-BIOS SOUND ROM" in data[0x3FC0:0x4000], "Missing QB-BIOS ID banner at +0x3FC0"
    assert data[0x2DF0:0x2E00] == b"\xFF" * 16, "Expected 0xFF padding before +0x2E00"

    print(f"  [PASS] Binary 16KB layout & +0x2E00 header verified ({sound_path})")
    return data


def verify_n88basic_and_int_d2(
    sound_path: Path,
    rom_bytes: bytes,
    *,
    font_path: Path | None,
    use_gui: bool | None = None,
) -> None:
    with open_session(
        font_rom=font_path,
        sound_rom=sound_path,
        memsw=DEFAULT_MEMSW,  # SW4 bit 3 (0x08) enables 0xCC000 Sound ROM
        enable_sound86=True,
        disable_audio_synth=False,
        use_gui=use_gui,
    ) as emu:
        # 1) Full 16KB ROM mapping check
        mapped = emu.mem.read_phys(0xCC000, 0x4000)
        assert mapped == rom_bytes, "Mapped 0xCC000..0xCFFFF memory does not match qb_sound.rom"

        # 2) Boot into N88-BASIC(86) with SW4=0x08 -> verify CC00:0000 installs INT D2h safely
        for _ in range(600):
            emu.step_frame(render=False)
            if "How many files" in emu.read_text_screen_utf8():
                break
        else:
            raise AssertionError("Did not reach N88-BASIC 'How many files(0-15)?' prompt")

        emu.type_text("\r", hold_frames=2, interval_frames=2, render=False)
        for _ in range(180):
            emu.step_frame(render=False)
            if "Ok" in emu.read_text_screen_utf8():
                break
        else:
            raise AssertionError("N88-BASIC did not reach 'Ok' prompt after CC00:0000")

        off, seg = struct.unpack("<HH", emu.mem.read_phys(0xD2 * 4, 4))
        assert (seg, off) == (0xCEE0, 0x0008), f"Expected INT D2h = CEE0:0008, got {seg:04X}:{off:04X}"

        emu.type_text("PRINT 123+456\r", hold_frames=2, interval_frames=2, render=False)
        for _ in range(60):
            emu.step_frame(render=False)
        assert "579" in emu.read_text_screen_utf8(), "N88-BASIC arithmetic check failed"

        code_seg = 0x5000
        work_seg = 0x5200
        work_phys = work_seg << 4
        data_seg = 0x5400
        data_phys = data_seg << 4

        # Zero work area (ring_size == 0 -> direct buffer mode for standalone tests)
        emu.mem.write_phys(work_phys, b"\x00" * 0x360)

        # 3) Pre-INIT safety guard (0000:05E2 == 0)
        assert emu.mem.read_phys(0x05E2, 2) == b"\x00\x00"
        _call_int_d2(emu, code_seg=code_seg, ax=0x1000, bx=0xCAFE)
        print("  [PASS] N88-BASIC SW4=0x08 startup, INT D2h=CEE0:0008, and pre-INIT guard verified")

        # 4) AH=00h INIT: work area pointer, IRQ12 detection, INT 14h hook
        _call_int_d2(emu, code_seg=code_seg, ax=0x0000, es=work_seg)
        w_off, w_seg = struct.unpack("<HH", emu.mem.read_phys(0x05E0, 4))
        assert (w_seg, w_off) == (work_seg, 0x0000), f"0000:05E0 mismatch: {w_seg:04X}:{w_off:04X}"
        assert emu.mem.read_phys(work_phys + WA_INIT_FLAG, 1)[0] == 1, "WA_INIT_FLAG not set"
        irq_num = emu.mem.read_phys(work_phys + WA_IRQ_NUM, 1)[0]
        irq_vec = emu.mem.read_phys(work_phys + WA_IRQ_VEC, 1)[0]
        assert (irq_num, irq_vec) == (12, 0x14), f"Expected IRQ12/INT14h, got IRQ {irq_num}/0x{irq_vec:02X}"
        irq_off, irq_seg = struct.unpack("<HH", emu.mem.read_phys(0x14 * 4, 4))
        assert irq_seg == 0xCEE0 and irq_off > 0x0008, (
            f"INT 14h not hooked to CEE0:opn_irq_handler: {irq_seg:04X}:{irq_off:04X}"
        )
        print(
            f"  [PASS] INT D2h AH=00h INIT: 0000:05E0={w_seg:04X}:{w_off:04X}, "
            f"IRQ12 auto-detected -> INT 14h={irq_seg:04X}:{irq_off:04X}"
        )

        # 5) AH=11h WRITE REG & AH=10h READ REG (SSG hardware + FM shadow)
        _call_int_d2(emu, code_seg=code_seg, ax=0x1100, bx=0x005A)  # SSG reg 0x00 = 0x5A
        got_ssg = _call_int_d2(emu, code_seg=code_seg, ax=0x1000, expect_bx_preserved=False)
        assert got_ssg == 0x005A, f"SSG reg 0x00 readback mismatch: 0x{got_ssg:04X}"

        _call_int_d2(emu, code_seg=code_seg, ax=0x11B0, bx=0x0024)  # FM reg 0xB0 = 0x24
        got_fm = _call_int_d2(emu, code_seg=code_seg, ax=0x10B0, expect_bx_preserved=False)
        assert got_fm == 0x0024, f"FM reg 0xB0 shadow readback mismatch: 0x{got_fm:04X}"
        print("  [PASS] INT D2h AH=11h/10h OPN register WRITE/READ (SSG hw & FM shadow) verified")

        # 6) AH=16h SET PARAM BLOCK (51-byte PC-98 voice), AH=17h READ PARAMS, AH=18h WRITE PARAMS
        custom_voice = bytes([
            (6 << 3) | 4,              # [0]      FB=6, ALG=4 -> reg 0xB0 = 0x34
            0, 0, 0, 0, 0,             # [1..5]   AR (inverted -> 31..31)
            23, 25, 23, 25, 0,         # [6..10]  DR (inverted -> 8,6,8,6)
            29, 30, 29, 30, 0,         # [11..15] SR (inverted -> 2,1,2,1)
            8, 8, 8, 8, 0, 0,          # [16..21] RR (inverted -> 7..7)
            12, 13, 12, 13, 0,         # [22..26] SL (inverted -> 3,2,3,2)
            101, 117, 99, 115, 0,      # [27..31] TL (inverted -> 26,10,28,12)
            1, 1, 1, 1, 0,             # [32..36] KS
            1, 1, 2, 1, 0,             # [37..41] ML
            0, 0, 2, 0, 0, 0, 0, 0, 0, # [42..50] DT
        ])
        assert len(custom_voice) == 51
        emu.mem.write_phys(data_phys, custom_voice)
        _call_int_d2(
            emu, code_seg=code_seg, ax=0x1600, bx=0x0000, dx=0x0001, es=data_seg  # ch0, byte block
        )
        fb_alg = _call_int_d2(emu, code_seg=code_seg, ax=0x1700, bx=0, expect_bx_preserved=False)
        b0 = _call_int_d2(emu, code_seg=code_seg, ax=0x10B0, expect_bx_preserved=False)
        assert (fb_alg, b0) == (0x34, 0x34), f"FM voice mismatch: fb_alg=0x{fb_alg:02X}, b0=0x{b0:02X}"

        # Single-param write: set ch0 Op2 TL (index 28, inverted -> hw_TL = 127 - 119 = 8 at reg 0x48)
        _call_int_d2(emu, code_seg=code_seg, ax=0x1800, bx=28, dx=119)
        tl_op2 = _call_int_d2(emu, code_seg=code_seg, ax=0x1700, bx=28, expect_bx_preserved=False)
        reg48 = _call_int_d2(emu, code_seg=code_seg, ax=0x1048, expect_bx_preserved=False)
        assert (tl_op2, reg48) == (119, 8), f"AH=18h single-param write failed: tl={tl_op2}, reg48={reg48}"
        # Negative DT encoding: Op3 DT (index 44) = -1 (0xFF) -> YM2203 sign-magnitude 5 -> reg 0x34 = (5<<4)|ML(2) = 0x52
        _call_int_d2(emu, code_seg=code_seg, ax=0x1800, bx=44, dx=0x00FF)
        reg34 = _call_int_d2(emu, code_seg=code_seg, ax=0x1034, expect_bx_preserved=False)
        assert reg34 == 0x52, f"Negative DT=-1 sign-magnitude mismatch: reg34=0x{reg34:02X}, expected 0x52"

        # Word-stride (DL=0) 50-word N88-BASIC V%(4,9) block on ch1: verifies index 21 pad insertion
        # (TL Op4 at word[29] -> canonical[30] -> reg 0x4D = 127 - 120 = 7)
        word_voice = [0] * 50
        word_voice[0] = (4 << 3) | 2       # FB=4, ALG=2 -> reg 0xB1 = 0x22
        word_voice[29] = 120               # Op4 TL in V%(4,9) -> reg 0x4D = 127 - 120 = 7
        emu.mem.write_phys(data_phys + 0x0080, struct.pack("<50H", *word_voice))
        _call_int_d2(emu, code_seg=code_seg, ax=0x1601, bx=0x0080, dx=0x0000, es=data_seg)
        reg_b1 = _call_int_d2(emu, code_seg=code_seg, ax=0x10B1, expect_bx_preserved=False)
        reg_4d = _call_int_d2(emu, code_seg=code_seg, ax=0x104D, expect_bx_preserved=False)
        assert (reg_b1, reg_4d) == (0x22, 7), (
            f"Word-stride V%(4,9) AH=16h DL=0 mismatch: B1=0x{reg_b1:02X}, 4D={reg_4d}"
        )
        print("  [PASS] INT D2h AH=16h/17h/18h 51B/50W FM voice R/W & OPN register sync verified")

        # 7) AH=13h NOTE (O4 A = 45 / 0x2D on FM ch 0 + SSG ch 3) & AH=19h STOP live audio
        _call_int_d2(emu, code_seg=code_seg, ax=0x1300, bx=(45 << 8) | 48)  # FM ch0, O4 A (440 Hz)
        fm_peak, fm_nz = _peak_audio(emu, 10)
        assert fm_peak > 0.05 and fm_nz >= 5, f"FM NOTE produced no audio (peak={fm_peak:.4f}, nz={fm_nz})"

        _call_int_d2(emu, code_seg=code_seg, ax=0x1900)  # STOP -> silence all
        _peak_audio(emu, 10)
        quiet_peak, _ = _peak_audio(emu, 6)
        assert quiet_peak < 0.005, f"AH=19h STOP did not silence FM (peak={quiet_peak:.4f})"

        _call_int_d2(emu, code_seg=code_seg, ax=0x1303, bx=(45 << 8) | 48)  # SSG ch3, O4 A (440 Hz)
        ssg_peak, ssg_nz = _peak_audio(emu, 8)
        assert ssg_peak > 0.02 and ssg_nz >= 5, f"SSG NOTE produced no audio (peak={ssg_peak:.4f}, nz={ssg_nz})"

        _call_int_d2(emu, code_seg=code_seg, ax=0x1900)
        ssg_quiet, _ = _peak_audio(emu, 4)
        assert ssg_quiet < 0.002, f"AH=19h STOP did not silence SSG (peak={ssg_quiet:.4f})"

        # 7b) Phase 3 SSG verification: V<n> volume tracking, hardware envelope (bit 4)
        #     preservation across NOTE, and noise-only mixer (reg 0x07) preservation!
        # Fixed volume V5 on SSG ch0 (reg 0x08 = 0x05) -> NOTE must keep reg 0x08 == 0x05
        _call_int_d2(emu, code_seg=code_seg, ax=0x1108, bx=0x0005)
        _call_int_d2(emu, code_seg=code_seg, ax=0x1303, bx=(45 << 8) | 12)
        got_v5 = _call_int_d2(emu, code_seg=code_seg, ax=0x1008, expect_bx_preserved=False)
        assert got_v5 == 0x0005, f"SSG NOTE overwrote V5 volume: got 0x{got_v5:02X}, expected 0x05"

        # Hardware envelope mode (reg 0x08 = 0x18 [bit 4 set], reg 0x0B/0x0C/0x0D) + noise-only
        # mixer on SSG ch0 (reg 0x07 = 0xB1: ch0 tone=1 [off], ch0 noise=0 [on]):
        # NOTE must keep BOTH reg 0x08 bit 4 == 1 AND reg 0x07 tone bit disabled (0xB1)!
        _call_int_d2(emu, code_seg=code_seg, ax=0x1107, bx=0x00B1)  # ch0 noise-only
        _call_int_d2(emu, code_seg=code_seg, ax=0x110B, bx=0x00B8)  # env period lo
        _call_int_d2(emu, code_seg=code_seg, ax=0x110C, bx=0x000B)  # env period hi
        _call_int_d2(emu, code_seg=code_seg, ax=0x110D, bx=0x0009)  # env shape 9
        _call_int_d2(emu, code_seg=code_seg, ax=0x1108, bx=0x0018)  # HW env ON (bit 4)
        _call_int_d2(emu, code_seg=code_seg, ax=0x1303, bx=(45 << 8) | 12)
        got_env = _call_int_d2(emu, code_seg=code_seg, ax=0x1008, expect_bx_preserved=False)
        got_mix = _call_int_d2(emu, code_seg=code_seg, ax=0x1007, expect_bx_preserved=False)
        assert got_env == 0x0018, f"SSG NOTE clobbered HW env bit 4: got 0x{got_env:02X}, exp 0x18"
        assert (got_mix & 0x3F) == 0x31, (
            f"SSG NOTE clobbered noise-only mixer reg 0x07: got 0x{got_mix:02X}, exp low6=0x31"
        )
        # Restore standard tone mixer + volume 12 before PLAY test
        _call_int_d2(emu, code_seg=code_seg, ax=0x1900)
        _call_int_d2(emu, code_seg=code_seg, ax=0x1107, bx=0x00B8)
        _call_int_d2(emu, code_seg=code_seg, ax=0x1108, bx=0x000C)

        print(
            f"  [PASS] INT D2h AH=13h NOTE, SSG V/HW-env/noise-mixer & AH=19h STOP verified "
            f"(FM peak={fm_peak:.3f}, SSG peak={ssg_peak:.3f}, quiet={ssg_quiet:.4f})"
        )

        # 8) AH=01h PLAY (4-byte header + 6*(off,len) = 28B, 2-byte note/rest stream) + AH=1Dh callback
        cb_off = 0x0100
        cb_flag_off = 0x0120
        cb_code = (
            bytes([0x1E, 0x50, 0xB8])
            + struct.pack("<H", data_seg)
            + bytes([0x8E, 0xD8, 0xC7, 0x06])
            + struct.pack("<HH", cb_flag_off, 0xCAFE)
            + bytes([0x58, 0x1F, 0xCB])
        )
        emu.mem.write_phys(data_phys + cb_off, cb_code)
        emu.mem.write_phys(data_phys + cb_flag_off, b"\x00\x00")
        # PC-98 Sound BIOS AH=1Dh ABI: AL = channel (0..5), DX = 0x8000 | threshold, ES:BX = far callback
        _call_int_d2(emu, code_seg=code_seg, ax=0x1D00, bx=cb_off, dx=0x8000, es=data_seg)

        # 2-byte (note, duration) stream: O4 C, E, G, rest (each 3 ticks) + SSG O3 C, G (each 6 ticks)
        track0 = bytes([0x84, 240, 0x82, 6, 0x24, 3, 0x28, 3, 0x2B, 3, 0x80, 3])
        track3 = bytes([0x82, 7, 0x18, 6, 0x1F, 6])
        t0_off = 0x0200
        t3_off = 0x0240
        tbl_off = 0x0280
        emu.mem.write_phys(data_phys + t0_off, track0)
        emu.mem.write_phys(data_phys + t3_off, track3)

        # 28-byte track pointer table: (seg, 0x0000) + 6 * (off, len)
        tbl = struct.pack(
            "<HH12H",
            data_seg, 0x0000,
            t0_off, len(track0),  # ch 0 (FM)
            0, 0,                 # ch 1
            0, 0,                 # ch 2
            t3_off, len(track3),  # ch 3 (SSG)
            0, 0,                 # ch 4
            0, 0,                 # ch 5
        )
        assert len(tbl) == 28
        emu.mem.write_phys(data_phys + tbl_off, tbl)

        emu.mem.write_phys((code_seg << 4) + 0x0010, bytes([0xFB, 0xEB, 0xFE]))  # STI; JMP $
        _call_int_d2(emu, code_seg=code_seg, ax=0x0100, bx=tbl_off, es=data_seg)
        emu.regs.update(cs=code_seg, ip=0x0010, ss=code_seg, sp=0x0400)

        play_peak, play_nz = _peak_audio(emu, 45)
        irq_count = struct.unpack("<H", emu.mem.read_phys(work_phys + WA_IRQ_COUNT, 2))[0]
        playing = emu.mem.read_phys(work_phys + WA_PLAYING, 1)[0]
        active_mask = emu.mem.read_phys(work_phys + WA_ACTIVE_MASK, 1)[0]
        cb_flag = struct.unpack("<H", emu.mem.read_phys(data_phys + cb_flag_off, 2))[0]

        assert irq_count >= 10, f"Expected OPN Timer B IRQ12 ticks >= 10, got {irq_count}"
        assert play_peak > 0.05 and play_nz >= 6, (
            f"Expected audible Timer B playback, got peak={play_peak:.4f}, nz={play_nz}"
        )
        assert playing == 0 and active_mask == 0, (
            f"Playback did not finish cleanly: playing={playing}, active_mask=0x{active_mask:02X}"
        )
        assert cb_flag == 0xCAFE, f"AH=1Dh PROC ON END callback did not run (flag=0x{cb_flag:04X})"
        print(
            f"  [PASS] INT D2h AH=01h PLAY + Timer B IRQ12 + AH=1Dh callback verified "
            f"(irqs={irq_count}, peak={play_peak:.3f}, cb=0x{cb_flag:04X})"
        )


def verify_freedos_boot(
    sound_path: Path,
    *,
    font_path: Path | None,
    use_gui: bool | None = None,
) -> None:
    with open_session(
        font_rom=font_path,
        sound_rom=sound_path,
        fd0=FD98_IMG,
        memsw=DEFAULT_MEMSW,
        enable_sound86=True,
        disable_audio_synth=False,
        use_gui=use_gui,
    ) as emu:
        _, prompt, frames = wait_for_dos_prompt(emu, timeout_frames=2400, settle_frames=8)
        hdr = emu.mem.read_phys(0xCEE00, 8)
        assert hdr == SOUND_BIOS_HEADER_EXPECTED, f"0xCEE00 header unexpected: {hdr.hex()}"
        print(f"  [PASS] FreeDOS(98) booted with qb_sound.rom (frame={frames}, prompt={prompt!r})")


def verify_game_opna_audio(
    sound_path: Path,
    *,
    font_path: Path | None,
    use_gui: bool | None = None,
) -> None:
    if not (PUYO_A.is_file() and PUYO_B.is_file()):
        print("  [SKIP] Optional game audio check (emu/bin98/games/ぷよぷよ_{A,B}.FDI not present)")
        return

    with open_session(
        font_rom=font_path,
        sound_rom=sound_path,
        fd0=PUYO_A,
        fd1=PUYO_B,
        memsw=DEFAULT_MEMSW,
        enable_sound86=True,
        disable_audio_synth=False,
        use_gui=use_gui,
    ) as emu:
        emu.step_frames(380, render=False)
        max_amp, nz_frames = _peak_audio(emu, 120)
        assert nz_frames >= 10 and max_amp > 0.02, (
            f"Expected post-boot OPNA audio from Puyo Puyo, got nz_frames={nz_frames}, max_amp={max_amp:.4f}"
        )
        print(
            f"  [PASS] Real game (Puyo Puyo) detected OPNA & played audio with qb_sound.rom "
            f"(nz_frames={nz_frames}/120, peak={max_amp:.4f})"
        )


def verify_dosbasic_play(
    sound_path: Path,
    *,
    font_path: Path | None,
    use_gui: bool | None = None,
) -> None:
    if not (DOS33D_IMG.is_file() and DOSBASIC_FDI.is_file()):
        print("  [SKIP] Optional MS-DOS N88-BASIC check (dos33d.img / dosbasic.fdi not present)")
        return

    with open_session(
        font_rom=font_path,
        sound_rom=sound_path,
        fd0=DOS33D_IMG,
        fd1=DOSBASIC_FDI,
        memsw=DEFAULT_MEMSW,
        enable_sound86=True,
        disable_audio_synth=False,
        use_gui=use_gui,
    ) as emu:
        for _ in range(900):
            emu.step_frame(render=False)
            if "日付を入力" in emu.read_text_screen_utf8():
                emu.type_text("\r", hold_frames=2, interval_frames=2, render=False)
                emu.step_frames(30, render=False)
                if "時刻を入力" in emu.read_text_screen_utf8():
                    emu.type_text("\r", hold_frames=2, interval_frames=2, render=False)
                emu.step_frames(60, render=False)
                break
        else:
            raise AssertionError("MS-DOS 3.3D did not reach date prompt")

        emu.type_text("B:\rN88BASIC /E:SOUND\r", hold_frames=2, interval_frames=2, render=False)
        emu.step_frames(300, render=False)
        assert "N-88 BASIC" in emu.read_text_screen_utf8(), "N88BASIC /E:SOUND failed to start"

        emu.type_text(
            "CLEAR &H800\rPLAY ALLOC 256,256,256,128,128,128\r",
            hold_frames=2,
            interval_frames=2,
            render=False,
        )
        emu.step_frames(80, render=False)
        txt = emu.read_text_screen_utf8()
        assert "Illegal function call" not in txt and "Syntax error" not in txt, txt

        # Single-channel scale
        emu.type_text("PLAY \"O4CDEFGAB>C\"\r", hold_frames=2, interval_frames=2, render=False)
        peak1, nz1 = _peak_audio(emu, 260)
        quiet1, _ = _peak_audio(emu, 15)
        assert peak1 > 0.15 and nz1 >= 120, f"N88BASIC scale playback weak: peak={peak1:.4f}, nz={nz1}"
        assert quiet1 < 0.005, f"N88BASIC scale did not stop cleanly: quiet={quiet1:.4f}"

        # Multi-channel FM + SSG
        emu.type_text(
            "PLAY \"T150L8O4CDER\",\"O3CEG\",\"\",\"O4C8E8G8\"\r",
            hold_frames=2,
            interval_frames=2,
            render=False,
        )
        peak2, nz2 = _peak_audio(emu, 160)
        quiet2, _ = _peak_audio(emu, 15)
        assert peak2 > 0.25 and nz2 >= 40, f"N88BASIC multi-ch playback weak: peak={peak2:.4f}, nz={nz2}"
        assert quiet2 < 0.005, f"N88BASIC multi-ch did not stop cleanly: quiet={quiet2:.4f}"
        print(
            f"  [PASS] MS-DOS N88BASIC /E:SOUND PLAY verified "
            f"(scale peak={peak1:.4f} nz={nz1}, multi-ch peak={peak2:.4f} nz={nz2}, quiet={quiet2:.4f})"
        )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify qb_sound.rom layout and INT D2h Sound BIOS.")
    parser.add_argument("--sound", type=Path, default=DEFAULT_SOUND_ROM)
    parser.add_argument(
        "--font", type=Path, default=DEFAULT_FONT_ROM if DEFAULT_FONT_ROM.is_file() else None
    )
    parser.add_argument("--gui", action="store_true")
    args = parser.parse_args(argv)

    use_gui = True if args.gui else None

    print("[1/5] Checking qb_sound.rom binary layout & Sound BIOS header...")
    rom_bytes = verify_binary_layout(args.sound)
    print("[2/5] Verifying N88-BASIC SW4=0x08 startup & INT D2h Sound BIOS...")
    verify_n88basic_and_int_d2(args.sound, rom_bytes, font_path=args.font, use_gui=use_gui)
    print("[3/5] Verifying FreeDOS(98) boot with qb_sound.rom...")
    verify_freedos_boot(args.sound, font_path=args.font, use_gui=use_gui)
    print("[4/5] Verifying real game OPNA/86 audio playback without sound_ux.rom...")
    verify_game_opna_audio(args.sound, font_path=args.font, use_gui=use_gui)
    print("[5/5] Verifying MS-DOS N88-BASIC(86) (/E:SOUND) PLAY playback...")
    verify_dosbasic_play(args.sound, font_path=args.font, use_gui=use_gui)
    print("PASS: All qb_sound.rom checks succeeded.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
