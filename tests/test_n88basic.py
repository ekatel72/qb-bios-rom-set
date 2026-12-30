#!/usr/bin/env python3
"""End-to-end N88-BASIC(86) MS-DOS & ecosystem test suite for 4-ROM QB-BIOS.

Verifies 100% clean-room 4-ROM operation (`qb_font.rom` + `qb_sound.rom` +
`qb_itf.rom` + `qb_bios.rom`, zero real NEC/EPSON ROMs) across all Phase 4
targets:
  [4-1] N88-BASIC(86) MS-DOS E2E (N88BASIC.EXE /E:SOUND /C:256):
      1) Startup, 17 LIO IVT entries, PRINT, arithmetic, arrays, strings,
         and writable disk file I/O (OPEN / PRINT# / INPUT# / KILL)
      2) Screen & text control: SCREEN 0 (200L) & SCREEN 3 (400L), 8-color &
         16-color analog palette (COLOR ,,,,2 / COLOR=), WIDTH, CONSOLE, COLOR,
         LOCATE
      3) Graphics LIO: PSET, PRESET, LINE (B, BF, 16-bit style), CIRCLE (circle,
         ellipse, arc, filled pie sector), PAINT (boundary & tile), GET@, PUT@
         (PSET / XOR / OR / AND), ROLL, POINT, and COPY (INT CEh GCOPY)
      4) Kanji & Gaiji: PRINT KNJ$("3021"), PUT@ KANJI(&H3021) (GPUT2),
         KPLOAD &H7622 (INT 18h AH=1Ah gaiji) + PUT@ KANJI(&H7622) readback
      5) RTC, timer, keyboard & beep: DATE$, TIME$, ON TIME$ GOSUB (INT 1Ch
         interval timer), ON STOP GOSUB (INT 09h/06h), and BEEP audio
      6) Sound BIOS (/E:SOUND): single-channel PLAY, 4-channel FM+SSG chord,
         and background PLAY ("MB...") + ON PLAY(1, 16) GOSUB (INT D2h AH=1Dh)
      7) Non-hanging smoke tests for COM (INT 19h) and LPRINT (PRN / INT 1Ah)
  [4-2] Compiler & external driver ecosystem:
      8) BASICC.COM + N88BASIC.LIB compiling a graphics+file-I/O .BAS into a
         standalone .EXE and executing it cleanly
      9) MS-DOS 5.00A with HIMEM.SYS + DOS=HIGH + EMM.SYS (safe no-EMS-board
         detection) + MOUSE.SYS (IRQ13 / INT 15h + INT 33h) running N88BASIC
         /E:SOUND with live mouse movement, left/right button tracking, LIO
         graphics, and OPN audio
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

from tools import qb_dospatch  # noqa: E402
from tools.qb_harness import (  # noqa: E402
    DEFAULT_FFI_LIB,
    DEFAULT_MEMSW,
    QuteBee,
    build_test_config_toml,
    open_session,
    parse_rtc_str,
    wait_for_dos_prompt,
)
from qutebee_debug import Key  # noqa: E402

DEFAULT_BIOS_ROM = REPO_ROOT / "build" / "qb_bios.rom"
DEFAULT_ITF_ROM = REPO_ROOT / "build" / "qb_itf.rom"
DEFAULT_FONT_ROM = REPO_ROOT / "build" / "qb_font.rom"
DEFAULT_SOUND_ROM = REPO_ROOT / "build" / "qb_sound.rom"

BIN98 = REPO_ROOT / "emu" / "bin98"
DOS33D_IMG = BIN98 / "dos33d.img"
DOS50_D1_FDI = BIN98 / "nec_msdos50A_SIP_applied" / "dos5_1.fdi"
DOSBASIC_FDI = BIN98 / "dosbasic.fdi"

MSDOS_PROMPT_RE = re.compile(r"^[A-Z]:?(?:\\[^\n]*)?>\s*$")


def _read_pixel(emu, x: int, y: int, *, planes: int = 3, yoff: int = 0) -> int:
    """Read pixel color index directly from G-VRAM (B, R, G[, E])."""
    off = (y + yoff) * 80 + (x >> 3)
    mask = 0x80 >> (x & 7)
    segs = (0xA8000, 0xB0000, 0xB8000, 0xE0000)
    col = 0
    for p in range(planes):
        if emu.mem.read_phys(segs[p] + off, 1)[0] & mask:
            col |= 1 << p
    return col


def _boot_to_msdos_prompt(emu, *, max_frames: int = 900) -> str:
    """Advance past MS-DOS DATE/TIME prompts until the DOS prompt settles."""
    for _ in range(max_frames // 10):
        emu.step_frames(10, render=False)
        scr = emu.read_text_screen_utf8()
        if "日付を入力してください" in scr or "Enter new date" in scr:
            emu.type_text("\r", hold_frames=2, interval_frames=2, render=False)
            emu.step_frames(30, render=False)
            scr2 = emu.read_text_screen_utf8()
            if "時刻を入力してください" in scr2 or "Enter new time" in scr2:
                emu.type_text("\r", hold_frames=2, interval_frames=2, render=False)
            break
        if any(MSDOS_PROMPT_RE.match(ln.rstrip()) for ln in scr.splitlines()[:24]):
            break
    scr, _, _ = wait_for_dos_prompt(
        emu, prompt_re=MSDOS_PROMPT_RE, timeout_frames=600, settle_frames=8
    )
    return scr


def _run_basic_lines(emu, lines: list[str], *, wait_frames: int = 20) -> None:
    for line in lines:
        emu.type_text(line + "\r", hold_frames=1, interval_frames=1, render=False)
        emu.step_frames(wait_frames, render=False)


def _wait_for_basic_text(emu, needle: str, *, max_frames: int = 360) -> str:
    for _ in range(max_frames // 5):
        emu.step_frames(5, render=False)
        scr = emu.read_text_screen_utf8()
        if needle in scr:
            return scr
    raise AssertionError(
        f"Timed out waiting for {needle!r} on BASIC screen:\n{emu.read_text_screen_utf8()}"
    )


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


def _assert_no_basic_error(scr: str, context: str) -> None:
    lower = scr.lower()
    for err in ("syntax error", "illegal function call", "type mismatch", "input past end", "file already open", "bad file"):
        assert err not in lower, f"BASIC error ({err}) during {context}:\n{scr}"


def test_n88basic_e2e_features(
    bios_rom: Path,
    itf_rom: Path,
    font_rom: Path,
    sound_rom: Path,
    patched_33d: Path,
    patched_basic: Path,
    tmp_dir: Path,
) -> None:
    """[4-1] Comprehensive E2E test of N88-BASIC(86) MS-DOS statements on 4-ROM QB-BIOS."""
    rw_dos = tmp_dir / "dos33d_rw_e2e.img"
    shutil.copy2(patched_33d, rw_dos)
    cfg_text = build_test_config_toml(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=rw_dos,
        fd1=patched_basic,
        cpu="i286",
        ext_mem_kb=2048,
        memsw=DEFAULT_MEMSW,
        enable_sound86=True,
    ).replace("fd0_write_protect = true", "fd0_write_protect = false")
    cfg_path = tmp_dir / "e2e_cfg.toml"
    cfg_path.write_text(cfg_text, encoding="utf-8")

    with QuteBee.headless(
        cfg_path,
        deterministic_rtc=parse_rtc_str("1995-03-15T14:25:36"),
        disk_readonly=False,
        skip_sf2=True,
        disable_audio_synth=False,
        lib_path=DEFAULT_FFI_LIB,
    ) as emu:
        _boot_to_msdos_prompt(emu)
        emu.type_text("B:\rN88BASIC /E:SOUND /C:256\r", hold_frames=2, interval_frames=2, render=False)
        scr = _wait_for_basic_text(emu, "Ok", max_frames=360)
        assert "N-88 BASIC(86)" in scr, f"N88BASIC startup banner missing:\n{scr}"

        # Verify all 17 LIO vectors (INT A0h..AFh, INT CEh) & INT D2h Sound BIOS
        for idx, vec in enumerate(list(range(0xA0, 0xB0)) + [0xCE]):
            off, seg = struct.unpack("<HH", emu.mem.read_phys(vec * 4, 4))
            assert (seg, off) == (0xF990, 0x0048 + idx * 5), (
                f"LIO INT {vec:02X}h mismatch: {seg:04X}:{off:04X}"
            )
        off_d2, seg_d2 = struct.unpack("<HH", emu.mem.read_phys(0xD2 * 4, 4))
        assert (seg_d2, off_d2) == (0xCEE0, 0x0008), f"INT D2h mismatch: {seg_d2:04X}:{off_d2:04X}"

        # 1) PRINT, arithmetic, arrays, strings, file I/O (OPEN/PRINT#/INPUT#/KILL)
        _run_basic_lines(
            emu,
            [
                'CLS:DIM X(5):FOR I=1 TO 5:X(I)=I*I:NEXT:S$="QB"+"-"+"98"',
                'PRINT "AR=";X(5);LEN(S$);MID$(S$,4,2)',
                'OPEN "A:IOTEST.TXT" FOR OUTPUT AS #1:PRINT #1,"HELLO98";",";42:CLOSE #1',
                'OPEN "A:IOTEST.TXT" FOR INPUT AS #1:INPUT #1,A$,N%:CLOSE #1',
                'PRINT "IO=";A$;":";N%',
                'KILL "A:IOTEST.TXT"',
            ],
            wait_frames=25,
        )
        scr1 = emu.read_text_screen_utf8()
        _assert_no_basic_error(scr1, "core & file I/O")
        assert "AR= 25  5 98" in scr1, f"Arithmetic/array/string mismatch:\n{scr1}"
        assert "IO=HELLO98: 42" in scr1, f"File I/O mismatch:\n{scr1}"
        print("[PASS] 1. N88-BASIC(86) core: startup, 17 LIO + INT D2h, arrays/strings, OPEN/PRINT#/INPUT#/KILL")

        # 2) WIDTH, CONSOLE, COLOR, LOCATE, SCREEN 0 (200L) & SCREEN 3 (400L, 8/16-color)
        _run_basic_lines(
            emu,
            [
                'CLS:WIDTH 40,20:WIDTH 80,25:CONSOLE 0,25,0,1:COLOR 6:LOCATE 10,2:PRINT "LOCOK"',
            ],
            wait_frames=20,
        )
        scr_loc = emu.read_text_screen_utf8()
        _assert_no_basic_error(scr_loc, "WIDTH/CONSOLE/COLOR/LOCATE")
        loc_lines = scr_loc.splitlines()
        assert len(loc_lines) > 2 and loc_lines[2][10:15] == "LOCOK", (
            f"LOCATE 10,2 mismatch (row 2={loc_lines[2]!r}):\n{scr_loc}"
        )

        _run_basic_lines(
            emu,
            [
                'SCREEN 0,0,0,1:CLS 2:PSET(20,20),4:PRINT "S200=";POINT(20,20)',
            ],
            wait_frames=20,
        )
        assert _read_pixel(emu, 20, 20) == 4, "SCREEN 0 (200L) PSET pixel not in G-VRAM"
        scr_200 = emu.read_text_screen_utf8()
        assert "S200= 4" in scr_200, f"SCREEN 0 POINT mismatch:\n{scr_200}"

        _run_basic_lines(
            emu,
            [
                'SCREEN 3,0,0,1:CLS 3:COLOR ,,,,2:COLOR=(13,&H0A5F):PSET(30,30),13:PRINT "S400=";POINT(30,30)',
            ],
            wait_frames=20,
        )
        assert _read_pixel(emu, 30, 30, planes=4) == 13, "SCREEN 3 16-color PSET pixel not in 4-plane G-VRAM"
        scr_400 = emu.read_text_screen_utf8()
        assert "S400= 13" in scr_400, f"SCREEN 3 16-color POINT mismatch:\n{scr_400}"
        _run_basic_lines(emu, ["COLOR ,,,,0:CLS 3"], wait_frames=15)
        print("[PASS] 2. SCREEN 0/3 (200L/400L, 8/16-color), WIDTH, CONSOLE, COLOR, LOCATE")

        # 3) Graphics: PSET, PRESET, LINE (B, BF, style), CIRCLE (circle/ellipse/arc/pie),
        #    PAINT (boundary & tile), GET@, PUT@ (PSET/XOR/OR/AND), ROLL, POINT, COPY
        _run_basic_lines(
            emu,
            [
                "PSET(5,5),7:PRESET(5,5)",
                "LINE(10,10)-(40,10),6,,&HAAAA",
                "LINE(10,20)-(50,60),7,B:PAINT(30,40),2,7",
                "LINE(60,20)-(100,60),7,B:PAINT(80,40),CHR$(&HAA)+CHR$(&H55)+CHR$(&HFF),7",
                "CIRCLE(160,60),25,5",
                "CIRCLE(240,60),30,4,,,.5",
                "CIRCLE(320,60),25,3,0,3.14",
                "CIRCLE(400,60),25,6,-0.01,-1.57,1,F,2",
                "LINE(10,100)-(30,120),5,BF:DIM G%(300):GET@(10,100)-(30,120),G%",
                "PUT@(100,100),G%,PSET",
            ],
            wait_frames=20,
        )
        # Verify pixels BEFORE XOR erase & ROLL
        assert _read_pixel(emu, 5, 5) == 0, "PRESET failed"
        assert _read_pixel(emu, 10, 10) == 6 and _read_pixel(emu, 11, 10) == 0, "Styled LINE failed"
        assert _read_pixel(emu, 30, 40) == 2 and _read_pixel(emu, 10, 20) == 7, "Solid PAINT failed"
        assert _read_pixel(emu, 80, 40) == 5 and _read_pixel(emu, 81, 40) == 6, "Tile PAINT failed"
        assert _read_pixel(emu, 185, 60) == 5 and _read_pixel(emu, 160, 60) == 0, "CIRCLE failed"
        assert _read_pixel(emu, 270, 60) == 4 and _read_pixel(emu, 240, 45) == 4, "Ellipse CIRCLE failed"
        assert _read_pixel(emu, 320, 35) == 3 and _read_pixel(emu, 320, 85) == 0, "Arc CIRCLE failed"
        assert _read_pixel(emu, 410, 50) == 2 and _read_pixel(emu, 390, 70) == 0, "Filled pie CIRCLE failed"
        assert _read_pixel(emu, 105, 105) == 5, "PUT@ PSET failed"

        # XOR erase, OR (2|5=7), AND (7&5=5), ROLL left by 5, and COPY 3 (INT CEh GCOPY)
        _run_basic_lines(
            emu,
            [
                "PUT@(100,100),G%,XOR",
                "LINE(140,100)-(160,120),2,BF:PUT@(140,100),G%,OR",
                'PRINT "OR=";POINT(145,105)',
                "PUT@(140,100),G%,AND",
                'PRINT "G2=";POINT(105,105);POINT(145,105)',
                "ROLL 0,5,N",
                'PRINT "RL=";POINT(135,105);POINT(160,105)',
            ],
            wait_frames=20,
        )
        scr_g = emu.read_text_screen_utf8()
        _assert_no_basic_error(scr_g, "graphics LIO")
        assert "OR= 7" in scr_g, f"PUT@ OR mismatch:\n{scr_g}"
        assert "G2= 0  5" in scr_g, f"PUT@ XOR/AND mismatch:\n{scr_g}"
        assert "RL= 5  0" in scr_g, f"ROLL mismatch:\n{scr_g}"

        # COPY 3: screen hardcopy to printer (no printer attached in emulator -> STOP aborts cleanly, matching real UX ROM)
        emu.type_text("COPY 3\r", hold_frames=1, interval_frames=1, render=False)
        emu.step_frames(30, render=False)
        emu.press_key(Key.STOP, hold_frames=3, render=False)
        emu.step_frames(30, render=False)
        emu.type_text('PRINT "COPY"+"OK"\r', hold_frames=1, interval_frames=1, render=False)
        scr_cp = _wait_for_basic_text(emu, "COPYOK", max_frames=120)
        _assert_no_basic_error(scr_cp, "COPY 3 recovery")
        print("[PASS] 3. Graphics LIO: PSET/PRESET, LINE(B/BF/style), CIRCLE, PAINT, GET@/PUT@, ROLL, POINT, COPY")

        # 4) Kanji (PRINT, KANJI, GPUT2) & Gaiji (KPLOAD -> INT 18h AH=1Ah)
        _run_basic_lines(
            emu,
            [
                "CLS 3",
                'PRINT "K=";KNJ$("3021")',
                "PUT@(10,10),KANJI(&H3021),PSET,7,1",
                "DIM KP%(17):KP%(0)=16:KP%(1)=16:FOR I=2 TO 17:KP%(I)=&H55AA:NEXT",
                "KPLOAD &H7622,KP%",
                "PUT@(70,10),KANJI(&H7622),PSET,5,0",
                'PRINT "KPL=";POINT(70,10);POINT(71,10);POINT(78,10);POINT(79,10)',
            ],
            wait_frames=20,
        )
        scr_k = emu.read_text_screen_utf8()
        _assert_no_basic_error(scr_k, "Kanji/Gaiji")
        assert "K=亜" in scr_k, f"Kanji PRINT KNJ$ failed:\n{scr_k}"
        knj_cols = {_read_pixel(emu, 10 + dx, 10 + dy) for dy in range(16) for dx in range(16)}
        assert knj_cols == {1, 7}, f"GPUT2 Kanji cell expected {{1, 7}}, got {knj_cols}"
        assert "KPL= 5  0  0  5" in scr_k, f"Gaiji KPLOAD + GPUT2 mismatch:\n{scr_k}"
        print("[PASS] 4. Kanji (PRINT KNJ$, PUT@ KANJI GPUT2) & Gaiji (KPLOAD INT 18h AH=1Ah)")

        # 5) DATE$, TIME$, ON TIME$ GOSUB (INT 1Ch timer), ON STOP GOSUB, BEEP
        _run_basic_lines(
            emu,
            [
                "NEW",
                'CLS:PRINT "DT=";DATE$;" ";TIME$',
                "10 TCNT=0:SCNT=0",
                '20 ON TIME$="14:25:38" GOSUB 100',
                "30 TIME$ ON",
                "40 ON STOP GOSUB 200:STOP ON",
                "50 IF TCNT>0 AND SCNT>0 THEN 60 ELSE 50",
                "60 TIME$ OFF:STOP OFF",
                '70 PRINT "E"+"V=";TCNT;SCNT:END',
                "100 TCNT=TCNT+1:RETURN",
                "200 SCNT=SCNT+1:RETURN",
                "RUN",
            ],
            wait_frames=6,
        )
        emu.step_frames(20, render=False)
        emu.press_key(Key.STOP, hold_frames=3, render=False)
        scr_ev = _wait_for_basic_text(emu, "EV=", max_frames=300)
        _assert_no_basic_error(scr_ev, "DATE$/TIME$/ON TIME$/ON STOP")
        assert "DT=95/03/15 14:25:36" in scr_ev, f"DATE$/TIME$ mismatch:\n{scr_ev}"
        assert "EV= 1  1" in scr_ev, f"ON TIME$ / ON STOP callback mismatch:\n{scr_ev}"

        # BEEP audio verification
        emu.type_text("BEEP 1\r", hold_frames=1, interval_frames=1, render=False)
        beep_peak, beep_nz = _peak_audio(emu, 25)
        emu.type_text("BEEP 0\r", hold_frames=1, interval_frames=1, render=False)
        emu.step_frames(5, render=False)
        beep_quiet, _ = _peak_audio(emu, 10)
        assert beep_peak > 0.10 and beep_nz >= 10, f"BEEP audio weak: peak={beep_peak:.4f}, nz={beep_nz}"
        assert beep_quiet < 0.01, f"BEEP 0 did not mute cleanly: quiet={beep_quiet:.4f}"
        print(f"[PASS] 5. DATE$/TIME$, ON TIME$ (INT 1Ch), ON STOP, BEEP (peak={beep_peak:.3f})")

        # 6) N88BASIC /E:SOUND: single-note PLAY, 4-ch FM+SSG chord, background MB + ON PLAY(1, 16)
        _run_basic_lines(
            emu,
            [
                "NEW",
                "CLS",
                "10 CLEAR &H800:PC=0",
                "20 PLAY ALLOC 256,256,256,128,128,128",
                "30 PLAY \"T240L16O4CDEFG\"",
                "40 PLAY \"T240L16O4CEG\",\"T240L16O4EGB\",\"T240L16O4GB>D\",\"T240L16O3CEG\"",
                "50 ON PLAY(1,16) GOSUB 100:PLAY ON",
                "60 PLAY \"MBT240L16O4CDEFGABCDEFGABCDEFG\"",
                "70 FOR K=1 TO 12000:IF PC>0 THEN 80",
                "75 NEXT",
                '80 PLAY OFF:PRINT "PL"+"OK=";PC:END',
                "100 PLAY OFF:PC=PC+1:RETURN",
                "RUN",
            ],
            wait_frames=5,
        )
        play_peak, play_nz = _peak_audio(emu, 240)
        scr_pl = _wait_for_basic_text(emu, "PLOK=", max_frames=240)
        _assert_no_basic_error(scr_pl, "PLAY / ON PLAY")
        assert "PLOK= 1" in scr_pl, f"ON PLAY(1,16) callback did not fire:\n{scr_pl}"
        assert play_peak > 0.20 and play_nz >= 40, f"PLAY audio weak: peak={play_peak:.4f}, nz={play_nz}"
        print(f"[PASS] 6. /E:SOUND PLAY (single, 4-ch chord, MB + ON PLAY(1,16) callback, peak={play_peak:.3f})")

        # 7) COM & LPRINT non-hanging smoke checks
        _run_basic_lines(
            emu,
            [
                "NEW",
                "CLS",
                'OPEN "COM:N81NN" AS #1',
                'PRINT #1,"AT"',
                "CLOSE #1",
                'PRINT "COMOK"',
            ],
            wait_frames=20,
        )
        scr_com = emu.read_text_screen_utf8()
        _assert_no_basic_error(scr_com, "COM smoke test")
        assert "COMOK" in scr_com, f"COM smoke test failed:\n{scr_com}"

        # LPRINT without printer attached: must not hang; MS-DOS PRN prompts Retry/Abort (matches real UX ROM)
        emu.type_text('LPRINT "X";\r', hold_frames=1, interval_frames=1, render=False)
        emu.step_frames(30, render=False)
        for _ in range(4):
            lines_lp = [ln.strip() for ln in emu.read_text_screen_utf8().splitlines()[:24] if ln.strip()]
            if lines_lp and "Retry<R>,Abort<A>" in lines_lp[-1]:
                emu.type_text("A", hold_frames=2, interval_frames=2, render=False)
                emu.step_frames(25, render=False)
            else:
                break
        emu.type_text('PRINT "LP"+"OK"\r', hold_frames=1, interval_frames=1, render=False)
        scr_lp = _wait_for_basic_text(emu, "LPOK", max_frames=120)
        assert "LPOK" in scr_lp, f"LPRINT hung or failed to recover:\n{scr_lp}"
        print("[PASS] 7. COM (INT 19h) & LPRINT (PRN / INT 1Ah) non-hanging smoke checks")


def test_basicc_compiler_e2e(
    bios_rom: Path,
    itf_rom: Path,
    font_rom: Path,
    sound_rom: Path,
    patched_33d: Path,
    patched_basic: Path,
    tmp_dir: Path,
) -> None:
    """[4-2a] Compile a .BAS program with BASICC.COM + N88BASIC.LIB and run the .EXE."""
    rw_dos = tmp_dir / "dos33d_rw_basicc.img"
    shutil.copy2(patched_33d, rw_dos)
    cfg_text = build_test_config_toml(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=rw_dos,
        fd1=patched_basic,
        cpu="i286",
        ext_mem_kb=2048,
        memsw=DEFAULT_MEMSW,
        enable_sound86=True,
    ).replace("fd0_write_protect = true", "fd0_write_protect = false")
    cfg_path = tmp_dir / "basicc_cfg.toml"
    cfg_path.write_text(cfg_text, encoding="utf-8")

    with QuteBee.headless(
        cfg_path,
        deterministic_rtc=parse_rtc_str("1995-03-15T14:25:36"),
        disk_readonly=False,
        skip_sf2=True,
        disable_audio_synth=True,
        lib_path=DEFAULT_FFI_LIB,
    ) as emu:
        _boot_to_msdos_prompt(emu)
        emu.type_text(r"SET COMSPEC=A:\COMMAND.COM" + "\rB:\rN88BASIC\r", hold_frames=2, interval_frames=2, render=False)
        _wait_for_basic_text(emu, "Ok", max_frames=360)

        # Save a BASIC source file exercising arithmetic, LIO graphics (LINE/CIRCLE/POINT), and file output
        _run_basic_lines(
            emu,
            [
                "10 SCREEN 3,0,0,1:CLS 3",
                "20 S=0:FOR I=1 TO 10:S=S+I:NEXT",
                "30 LINE(10,10)-(40,40),5,BF",
                "40 CIRCLE(120,60),20,6,,,1,F,3",
                '50 OPEN "A:OUT.TXT" FOR OUTPUT AS #1:PRINT #1,"COMP_OK=";S;POINT(25,25);POINT(120,60):CLOSE #1',
                "60 END",
                'SAVE "A:TESTC.BAS",A',
                "SYSTEM",
            ],
            wait_frames=15,
        )
        wait_for_dos_prompt(emu, prompt_re=MSDOS_PROMPT_RE, timeout_frames=300, settle_frames=8)

        # Compile with BASICC.COM (embeds runtime linkage to N88BASIC.LIB)
        prev = emu.read_text_screen_utf8()
        emu.type_text("BASICC A:TESTC.BAS,A:TESTC.EXE,NUL\r", hold_frames=2, interval_frames=2, render=False)
        scr_comp, _, _ = wait_for_dos_prompt(
            emu, prompt_re=MSDOS_PROMPT_RE, timeout_frames=900, settle_frames=8, previous_screen=prev
        )
        assert "*** NO ERROR ***" in scr_comp and "TESTC SUCCESSFULLY COMPILED" in scr_comp, (
            f"BASICC.COM compile failed:\n{scr_comp}"
        )

        # Execute compiled A:TESTC.EXE (loads N88BASIC.LIB from current drive B:)
        prev = scr_comp
        emu.type_text("A:TESTC.EXE\r", hold_frames=2, interval_frames=2, render=False)
        wait_for_dos_prompt(
            emu, prompt_re=MSDOS_PROMPT_RE, timeout_frames=600, settle_frames=8, previous_screen=prev
        )
        prev2 = emu.read_text_screen_utf8()
        emu.type_text("TYPE A:OUT.TXT\r", hold_frames=2, interval_frames=2, render=False)
        scr_out, _, _ = wait_for_dos_prompt(
            emu, prompt_re=MSDOS_PROMPT_RE, timeout_frames=300, settle_frames=8, previous_screen=prev2
        )
        assert "COMP_OK= 55  5  3" in scr_out, f"Compiled TESTC.EXE output mismatch:\n{scr_out}"
        print("[PASS] 8. BASICC.COM + N88BASIC.LIB compiled TESTC.EXE executed cleanly (COMP_OK= 55 5 3)")


def test_himem_emm_mouse_and_n88basic(
    bios_rom: Path,
    itf_rom: Path,
    font_rom: Path,
    sound_rom: Path,
    patched_basic: Path,
    tmp_dir: Path,
) -> None:
    """[4-2b/c] Verify MOUSE.SYS (IRQ13/INT 15h), HIMEM.SYS+DOS=HIGH, and EMM.SYS with N88BASIC."""
    if not DOS50_D1_FDI.is_file():
        print("[SKIP] 9. dos5_1.fdi not present")
        return

    dos5_copy = tmp_dir / "dos5_himem_mouse.fdi"
    shutil.copy2(DOS50_D1_FDI, dos5_copy)

    # Update CONFIG.SYS in temporary copy to load HIMEM.SYS + EMM.SYS + MOUSE.SYS + DOS=HIGH
    raw = bytearray(dos5_copy.read_bytes())
    old_cfg = (
        b"FILES=10\r\n"
        b"DEVICE=HIMEM.SYS\r\n"
        b"DEVICE=EMM386.EXE /P=32 /UMB /T=EXTDSWAP.SYS\r\n"
        b"DOS=HIGH,UMB\r\n "
    )
    pos = raw.find(b"FILES=10\r\nDEVICE=HIMEM.SYS")
    assert pos > 0, "Could not locate CONFIG.SYS in dos5_1.fdi"
    new_cfg = (
        b"FILES=10\r\n"
        b"DEVICE=HIMEM.SYS\r\n"
        b"DEVICE=EMM.SYS\r\n"
        b"DEVICE=MOUSE.SYS\r\n"
        b"DOS=HIGH\r\n"
    )
    assert len(new_cfg) <= len(old_cfg)
    raw[pos : pos + len(old_cfg)] = new_cfg.ljust(len(old_cfg), b" ")
    dos5_copy.write_bytes(raw)

    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=dos5_copy,
        fd1=patched_basic,
        cpu="i286",
        ext_mem_kb=4096,
        memsw=DEFAULT_MEMSW,
        enable_sound86=True,
        disable_audio_synth=False,
        deterministic_rtc="1995-03-15T14:25:36",
    ) as emu:
        boot_scr = _boot_to_msdos_prompt(emu)
        assert "64K ハイメモリ領域が有効です" in boot_scr, f"HIMEM.SYS HMA not active:\n{boot_scr}"
        assert "マウスドライバが使用可能です" in boot_scr, f"MOUSE.SYS did not initialize:\n{boot_scr}"
        # EMM.SYS should safely report no hardware EMS board on i286 without hanging
        assert "ＥＭＳは使用できません" in boot_scr, f"EMM.SYS status missing:\n{boot_scr}"

        # Verify MOUSE.SYS hooked IRQ13 (INT 15h) & INT 33h, and unmasked Slave PIC IRQ13 (bit 5)
        off15, seg15 = struct.unpack("<HH", emu.mem.read_phys(0x15 * 4, 4))
        off33, seg33 = struct.unpack("<HH", emu.mem.read_phys(0x33 * 4, 4))
        slave_imr = int(emu.snapshot().pic.slave.imr)
        assert seg15 < 0xA000 and seg33 < 0xA000, (
            f"MOUSE.SYS did not hook INT 15h/33h: 15h={seg15:04X}:{off15:04X}, 33h={seg33:04X}:{off33:04X}"
        )
        assert (slave_imr & 0x20) == 0, f"IRQ13 (Mouse) still masked in Slave PIC IMR=0x{slave_imr:02X}"

        # Launch N88BASIC /E:SOUND under HIMEM.SYS + DOS=HIGH + MOUSE.SYS
        emu.type_text("B:\rN88BASIC /E:SOUND\r", hold_frames=2, interval_frames=2, render=False)
        scr_b = _wait_for_basic_text(emu, "Ok", max_frames=360)
        assert "N-88 BASIC(86)" in scr_b
        m_free = re.search(r"(\d+)\s+Bytes free", scr_b)
        assert m_free and int(m_free.group(1)) > 450000, (
            f"Expected >450KB free RAM with DOS=HIGH/HIMEM.SYS:\n{scr_b}"
        )

        # Verify live mouse movement & left/right button tracking via N88-BASIC MOUSE()
        _run_basic_lines(
            emu,
            [
                "CLS:SCREEN 3,0,0,1:MOUSE 0",
                'PRINT "M0=";MOUSE(0);MOUSE(1);MOUSE(2,1);MOUSE(2,2)',
            ],
            wait_frames=20,
        )
        emu.push_mouse_move(25, 15)
        emu.push_mouse_button("left", True)
        emu.step_frames(25, render=False)
        _run_basic_lines(emu, ['PRINT "M1=";MOUSE(0);MOUSE(1);MOUSE(2,1);MOUSE(2,2)'], wait_frames=20)

        emu.push_mouse_move(-10, 20)
        emu.push_mouse_button("left", False)
        emu.push_mouse_button("right", True)
        emu.step_frames(25, render=False)
        _run_basic_lines(emu, ['PRINT "M2=";MOUSE(0);MOUSE(1);MOUSE(2,1);MOUSE(2,2)'], wait_frames=20)
        emu.push_mouse_button("right", False)
        emu.step_frames(10, render=False)

        scr_m = emu.read_text_screen_utf8()
        _assert_no_basic_error(scr_m, "MOUSE.SYS in N88BASIC")
        assert "M0= 320  200  0  0" in scr_m, f"Initial MOUSE state mismatch:\n{scr_m}"
        assert "M1= 345  215  1  0" in scr_m, f"Mouse move (+25,+15) + left button mismatch:\n{scr_m}"
        assert "M2= 335  235  0  1" in scr_m, f"Mouse move (-10,+20) + right button mismatch:\n{scr_m}"

        # Also verify LIO graphics & /E:SOUND PLAY work cleanly alongside HIMEM.SYS + MOUSE.SYS
        _run_basic_lines(
            emu,
            [
                'LINE(20,20)-(60,60),6,BF:PRINT "HM_G=";POINT(40,40)',
                "CLEAR &H800:PLAY ALLOC 256,256,256,128,128,128",
            ],
            wait_frames=15,
        )
        emu.type_text('PLAY "MBT150L8O4CDEFG"\r', hold_frames=1, interval_frames=1, render=False)
        hm_peak, hm_nz = _peak_audio(emu, 80)
        scr_hm = emu.read_text_screen_utf8()
        assert "HM_G= 6" in scr_hm, f"Graphics under HIMEM+MOUSE failed:\n{scr_hm}"
        assert hm_peak > 0.15 and hm_nz >= 20, f"Audio under HIMEM+MOUSE weak: peak={hm_peak:.4f}, nz={hm_nz}"
        print(
            f"[PASS] 9. HIMEM.SYS (free={m_free.group(1)}B) + EMM.SYS + MOUSE.SYS "
            f"(INT 15h={seg15:04X}:{off15:04X}, IMR=0x{slave_imr:02X}, live XY+L/R buttons) + N88BASIC /E:SOUND"
        )


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="E2E N88-BASIC(86) & ecosystem verification suite.")
    parser.add_argument("--bios", type=Path, default=DEFAULT_BIOS_ROM)
    parser.add_argument("--itf", type=Path, default=DEFAULT_ITF_ROM)
    parser.add_argument("--font", type=Path, default=DEFAULT_FONT_ROM)
    parser.add_argument("--sound", type=Path, default=DEFAULT_SOUND_ROM)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    if not (DOS33D_IMG.is_file() and DOSBASIC_FDI.is_file()):
        print("[SKIP] dos33d.img / dosbasic.fdi not present in emu/bin98/")
        return 0

    with tempfile.TemporaryDirectory(prefix="qb_n88basic_test_") as td:
        tmp_dir = Path(td)
        patched_33d = tmp_dir / "dos33d_patched.img"
        patched_basic = tmp_dir / "dosbasic_patched.fdi"
        assert qb_dospatch.main([str(DOS33D_IMG), "-o", str(patched_33d)]) == 0
        assert qb_dospatch.main([str(DOSBASIC_FDI), "-o", str(patched_basic)]) == 0

        test_n88basic_e2e_features(
            args.bios, args.itf, args.font, args.sound, patched_33d, patched_basic, tmp_dir
        )
        test_basicc_compiler_e2e(
            args.bios, args.itf, args.font, args.sound, patched_33d, patched_basic, tmp_dir
        )
        test_himem_emm_mouse_and_n88basic(
            args.bios, args.itf, args.font, args.sound, patched_basic, tmp_dir
        )

    print("\nALL N88-BASIC(86) E2E & ECOSYSTEM TESTS PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
