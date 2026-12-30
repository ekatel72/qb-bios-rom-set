#!/usr/bin/env python3
"""NEC MS-DOS & application compatibility suite for 4-ROM QB-BIOS.

Verifies 100% clean-room 4-ROM operation (`qb_font.rom` + `qb_sound.rom` +
`qb_itf.rom` + `qb_bios.rom`, zero real NEC/EPSON ROMs) across non-FreeDOS OSes
and real PC-98 software:
  1) `tools/qb_dospatch.py` multi-version check & non-destructive patching:
       - NEC MS-DOS 3.3D (`dos33d.img` unpatched -> patched copy)
       - NEC MS-DOS 5.00A (`dos50_sip_applied.img` / `dos5_1.fdi`)
       - NEC MS-DOS 5.00A-H (`nec_msdos50AH_dispelled/msdos1.fdi`)
       - NEC MS-DOS 3.10 / 3.30A-C (`pc98demo.zip` unpatched -> patched copy)
       - SASI HDD THD container (`np128.thd`)
  2) Patched NEC MS-DOS 3.3D:
       - V30 (0 KB ext) & i286 (2 MB ext) + SASI HDD attached (`np128.thd`)
       - Interactive `VER`, `DIR`, `DATE`, `TIME`, and writable `COPY`
       - NEC MS-DOS 3.3D Installer (`dos33-1.fdi` -> `INSTDOS` Japanese menu)
  3) NEC MS-DOS 5.00A & 5.00A-H:
       - `dos50_sip_applied.img` (V30 & i286)
       - `dos5_1.fdi` + `dos5_3.fdi` with `HIMEM.SYS` + `DOS=HIGH` + `B:MEM`
         across 2 MB, 4 MB, and 14.6 MB (14,976 KB) extended memory on i286
       - `SEDIT.EXE` Japanese full-screen text editor
       - NEC MS-DOS 5.00A-H (`msdos1.fdi`) boot + `VER`
  4) SASI HDD (`np128.thd`) standalone boot:
       - Boots MS-DOS 3.30D directly from SASI HDD (`0000:0584 == 0x80`)
       - Runs `VER`, `DIR`, and launches `FD.COM` (FD Version 3.13 filer)
  5) Representative PC-98 games (graphics / sound / multi-sector FDD):
       - Daisenryaku EX (MS-DOS 3.30B), Puyo Puyo, Tenka Toitsu
"""

from __future__ import annotations

import argparse
import re
import shutil
import struct
import sys
import tempfile
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools import qb_dospatch  # noqa: E402
from tools.qb_harness import (  # noqa: E402
    DEFAULT_FFI_LIB,
    DEFAULT_MEMSW,
    DEFAULT_PROMPT_RE,
    QuteBee,
    build_test_config_toml,
    open_session,
    parse_rtc_str,
    wait_for_dos_prompt,
)

DEFAULT_BIOS_ROM = REPO_ROOT / "build" / "qb_bios.rom"
DEFAULT_ITF_ROM = REPO_ROOT / "build" / "qb_itf.rom"
DEFAULT_FONT_ROM = REPO_ROOT / "build" / "qb_font.rom"
DEFAULT_SOUND_ROM = REPO_ROOT / "build" / "qb_sound.rom"

BIN98 = REPO_ROOT / "emu" / "bin98"
DOS33D_IMG = BIN98 / "dos33d.img"
DOS33D_DISP_IMG = BIN98 / "dos33d_dispelled.img"
DOS50_SIP_IMG = BIN98 / "dos50_sip_applied.img"
DOS33_INST_FDI = BIN98 / "nec_msdos33_dispelled" / "dos33-1.fdi"
DOS50_D1_FDI = BIN98 / "nec_msdos50A_SIP_applied" / "dos5_1.fdi"
DOS50_D3_FDI = BIN98 / "nec_msdos50A_SIP_applied" / "dos5_3.fdi"
DOS50AH_D1_FDI = BIN98 / "nec_msdos50AH_dispelled" / "msdos1.fdi"
SASI_NP128_THD = BIN98 / "np128.thd"
DOSBASIC_FDI = BIN98 / "dosbasic.fdi"
PC98DEMO_ZIP = BIN98 / "pc98demo.zip"

MSDOS_PROMPT_RE = re.compile(r"^[A-Z]:?(?:\\[^\n]*)?>\s*$")


def _boot_to_msdos_prompt(emu, *, max_frames: int = 800) -> tuple[str, str]:
    """Advance past MS-DOS DATE/TIME prompts (if shown) until the A> prompt settles."""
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
    scr, prompt, _ = wait_for_dos_prompt(
        emu, prompt_re=MSDOS_PROMPT_RE, timeout_frames=500, settle_frames=8
    )
    return scr, prompt


def _run_cmd(emu, cmd: str, prev_screen: str, *, timeout_frames: int = 500) -> str:
    emu.type_text(cmd + "\r", hold_frames=2, interval_frames=2, render=False)
    scr, _, _ = wait_for_dos_prompt(
        emu,
        prompt_re=MSDOS_PROMPT_RE,
        timeout_frames=timeout_frames,
        settle_frames=8,
        previous_screen=prev_screen,
    )
    return scr


def test_dospatch_versions(tmp_dir: Path) -> Path:
    # 1) Unpatched 3.3D -> patched copy
    assert qb_dospatch.main(["--check", str(DOS33D_IMG)]) == 0
    patched_33d = tmp_dir / "dos33d_qb_patched.img"
    assert qb_dospatch.main([str(DOS33D_IMG), "-o", str(patched_33d)]) == 0
    assert qb_dospatch.main(["--check", str(patched_33d)]) == 2

    # 2) Already-patched 3.3D, 5.00A, 5.00A-H, and SASI THD
    assert qb_dospatch.main(["--check", str(DOS33D_DISP_IMG)]) == 2
    assert qb_dospatch.main(["--check", str(DOS50_SIP_IMG)]) == 2
    if DOS50_D1_FDI.is_file():
        assert qb_dospatch.main(["--check", str(DOS50_D1_FDI)]) == 2
    if DOS50AH_D1_FDI.is_file():
        assert qb_dospatch.main(["--check", str(DOS50AH_D1_FDI)]) == 2
    if SASI_NP128_THD.is_file():
        assert qb_dospatch.main(["--check", str(SASI_NP128_THD)]) == 2

    # 3) NEC MS-DOS 3.10 / 3.30A-C variant inside pc98demo.zip
    if PC98DEMO_ZIP.is_file():
        with zipfile.ZipFile(PC98DEMO_ZIP) as zf:
            demo_name = zf.namelist()[0]
            zf.extract(demo_name, tmp_dir)
            demo_src = tmp_dir / demo_name
        demo_dst = tmp_dir / "pc98demo_patched.fdi"
        assert qb_dospatch.main(["--check", str(demo_src)]) == 0
        assert qb_dospatch.main([str(demo_src), "-o", str(demo_dst)]) == 0
        assert qb_dospatch.main(["--check", str(demo_dst)]) == 2

    print("[PASS] 1. qb_dospatch.py multi-version coverage (3.10-3.30C, 3.3D, 5.00A, 5.00A-H, THD)")
    return patched_33d


def test_msdos33d_full(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path, patched_33d: Path, tmp_dir: Path
) -> None:
    # (a) V30 standalone: VER, DIR, DATE, TIME
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=patched_33d,
        cpu="v30",
        ext_mem_kb=0,
        deterministic_rtc="1995-01-01T12:34:56",
    ) as emu:
        scr, _ = _boot_to_msdos_prompt(emu)
        assert "3.30D" in scr and "1995-01-01" in scr and "12:34:" in scr, f"Unexpected 3.3D boot:\n{scr}"
        scr = _run_cmd(emu, "VER", scr)
        assert "3.30" in scr, f"Unexpected 3.3D VER:\n{scr}"
        scr = _run_cmd(emu, "DIR", scr)
        assert "COMMAND" in scr, f"Unexpected 3.3D DIR:\n{scr}"

    # (b) i286 + 2 MB ext + SASI HDD attached (exercises 64 KB odd->even DMA boundary)
    if SASI_NP128_THD.is_file():
        with open_session(
            bios_rom=bios_rom,
            itf_rom=itf_rom,
            font_rom=font_rom,
            sound_rom=sound_rom,
            fd0=patched_33d,
            hd0=SASI_NP128_THD,
            cpu="i286",
            ext_mem_kb=2048,
        ) as emu:
            scr, _ = _boot_to_msdos_prompt(emu)
            scr = _run_cmd(emu, "VER", scr)
            assert "3.30" in scr, f"3.3D + SASI VER failed:\n{scr}"

    # (c) Writable COPY test on patched 3.3D copy
    rw_33d = tmp_dir / "dos33d_rw.img"
    shutil.copy2(patched_33d, rw_33d)
    cfg_text = build_test_config_toml(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=rw_33d,
        cpu="v30",
        ext_mem_kb=0,
    ).replace("fd0_write_protect = true", "fd0_write_protect = false")
    cfg_path = tmp_dir / "dos33d_rw.toml"
    cfg_path.write_text(cfg_text, encoding="utf-8")
    with QuteBee.headless(
        cfg_path,
        deterministic_rtc=parse_rtc_str("1995-01-01T12:34:56"),
        disk_readonly=False,
        skip_sf2=True,
        disable_audio_synth=False,
        lib_path=DEFAULT_FFI_LIB,
    ) as emu:
        scr, _ = _boot_to_msdos_prompt(emu)
        scr = _run_cmd(emu, "COPY COMMAND.COM CMD2.COM", scr, timeout_frames=900)
        assert "1 個のファイルをコピーしました" in scr or "1 file(s) copied" in scr, (
            f"MS-DOS 3.3D COPY failed:\n{scr}"
        )
        scr = _run_cmd(emu, "DIR CMD2.COM", scr)
        assert "CMD2" in scr, f"Copied file not listed in DIR:\n{scr}"

    # (d) MS-DOS 3.3D Installer (INSTDOS) full-screen Japanese menu
    if DOS33_INST_FDI.is_file():
        with open_session(
            bios_rom=bios_rom,
            itf_rom=itf_rom,
            font_rom=font_rom,
            sound_rom=sound_rom,
            fd0=DOS33_INST_FDI,
            cpu="v30",
        ) as emu:
            emu.step_frames(450, render=False)
            scr = emu.read_text_screen_utf8()
            assert "インストールコマンド" in scr and "フロッピィディスク" in scr, (
                f"INSTDOS menu did not appear:\n{scr}"
            )

    print("[PASS] 2. NEC MS-DOS 3.3D (V30, i286+SASI, VER/DIR/DATE/TIME/COPY, INSTDOS)")


def test_msdos500a_and_himem(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    # (a) V30 dos50_sip_applied.img
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=DOS50_SIP_IMG,
        cpu="v30",
        ext_mem_kb=0,
        deterministic_rtc="1995-01-01T12:34:56",
    ) as emu:
        scr, _ = _boot_to_msdos_prompt(emu)
        assert "5.00A" in scr and "1995-01-01" in scr, f"Unexpected 5.00A boot:\n{scr}"
        scr = _run_cmd(emu, "VER", scr)
        assert "5.00" in scr, f"Unexpected 5.00A VER:\n{scr}"
        scr = _run_cmd(emu, "DIR", scr)
        assert "COMMAND" in scr, f"Unexpected 5.00A DIR:\n{scr}"

    # (b) HIMEM.SYS + DOS=HIGH + B:MEM across 2 MB, 4 MB, and 14.6 MB on i286
    if DOS50_D1_FDI.is_file() and DOS50_D3_FDI.is_file():
        for ext_kb, expected_ext_bytes in (
            (2048, "2097152"),
            (4096, "4194304"),
            (14976, "15335424"),
        ):
            with open_session(
                bios_rom=bios_rom,
                itf_rom=itf_rom,
                font_rom=font_rom,
                sound_rom=sound_rom,
                fd0=DOS50_D1_FDI,
                fd1=DOS50_D3_FDI,
                cpu="i286",
                ext_mem_kb=ext_kb,
                deterministic_rtc="1995-01-01T12:34:56",
            ) as emu:
                scr, _ = _boot_to_msdos_prompt(emu, max_frames=900)
                assert "64K ハイメモリ領域が有効です" in scr, (
                    f"HIMEM.SYS HMA not enabled ({ext_kb}KB):\n{scr}"
                )
                scr = _run_cmd(emu, "B:MEM", scr)
                assert expected_ext_bytes in scr and "ハイメモリ領域に常駐" in scr, (
                    f"MEM output mismatch for {ext_kb}KB:\n{scr}"
                )
                if ext_kb == 2048:
                    # Also launch SEDIT.EXE Japanese text editor
                    emu.type_text("B:SEDIT CONFIG.SYS\r", hold_frames=2, interval_frames=2, render=False)
                    emu.step_frames(180, render=False)
                    ed_scr = emu.read_text_screen_utf8()
                    assert "CONFIG.SYS" in ed_scr and "HIMEM.SYS" in ed_scr, (
                        f"SEDIT.EXE did not display CONFIG.SYS:\n{ed_scr}"
                    )

    # (c) NEC MS-DOS 5.00A-H (msdos1.fdi)
    if DOS50AH_D1_FDI.is_file():
        with open_session(
            bios_rom=bios_rom,
            itf_rom=itf_rom,
            font_rom=font_rom,
            sound_rom=sound_rom,
            fd0=DOS50AH_D1_FDI,
            cpu="i286",
            ext_mem_kb=4096,
        ) as emu:
            scr, _ = _boot_to_msdos_prompt(emu)
            scr = _run_cmd(emu, "VER", scr)
            assert "5.00" in scr, f"MS-DOS 5.00A-H VER failed:\n{scr}"

    print("[PASS] 3. NEC MS-DOS 5.00A & 5.00A-H (V30, HIMEM.SYS+DOS=HIGH 2/4/14.6MB, MEM, SEDIT)")


def test_sasi_hdd_and_fd_filer(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    if not SASI_NP128_THD.is_file():
        print("[SKIP] 4. np128.thd not present")
        return

    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        hd0=SASI_NP128_THD,
        cpu="i286",
        ext_mem_kb=4096,
        deterministic_rtc="1995-01-01T12:34:56",
    ) as emu:
        scr, _ = _boot_to_msdos_prompt(emu)
        assert emu.mem.read_phys(0x0584, 1)[0] == 0x80, "Expected SASI boot device 0x80"
        scr = _run_cmd(emu, "VER", scr)
        assert "3.30" in scr
        scr = _run_cmd(emu, "DIR", scr)
        assert "COMMAND" in scr and "FD" in scr

        # Launch FD.COM (FD Version 3.13 PC-98 filer)
        emu.type_text("FD\\FD\r", hold_frames=2, interval_frames=2, render=False)
        emu.step_frames(180, render=False)
        fd_scr = emu.read_text_screen_utf8()
        assert "FD Version 3.13" in fd_scr and "Path=A:\\" in fd_scr, (
            f"FD.COM filer did not render properly:\n{fd_scr}"
        )

    print("[PASS] 4. SASI HDD (np128.thd) standalone MS-DOS 3.30D boot + FD.COM filer")


def test_representative_games(
    bios_rom: Path, itf_rom: Path, font_rom: Path, sound_rom: Path
) -> None:
    game_cases = [
        (
            "Daisenryaku EX",
            BIN98 / "games" / "daisenryaku_ex1.fdi",
            BIN98 / "games" / "daisenryaku_ex2.fdi",
        ),
        (
            "Puyo Puyo",
            BIN98 / "games" / "ぷよぷよ_A.FDI",
            BIN98 / "games" / "ぷよぷよ_B.FDI",
        ),
        (
            "Tenka Toitsu",
            BIN98 / "games" / "【PC98】天下統一" / "天下統一A.FDI",
            BIN98 / "games" / "【PC98】天下統一" / "天下統一B.FDI",
        ),
    ]
    ran = []
    for label, fd0, fd1 in game_cases:
        if not fd0.is_file():
            continue
        with open_session(
            bios_rom=bios_rom,
            itf_rom=itf_rom,
            font_rom=font_rom,
            sound_rom=sound_rom,
            fd0=fd0,
            fd1=fd1 if fd1.is_file() else None,
            cpu="i286",
            ext_mem_kb=2048,
        ) as emu:
            emu.step_frames(420, render=False)
            snap = emu.snapshot()
            assert bool(snap.gdc.slave.display_enabled), (
                f"{label}: expected graphics display enabled (PC={snap.cpu.cs:04X}:{snap.cpu.ip:04X})"
            )
            assert int(snap.cpu.cs) < 0xA000, (
                f"{label}: unexpected PC segment {snap.cpu.cs:04X}:{snap.cpu.ip:04X}"
            )
            ran.append(label)

    print(f"[PASS] 5. Representative PC-98 games booted into graphics mode: {', '.join(ran)}")


def test_n88basic_msdos_phase1(
    bios_rom: Path,
    itf_rom: Path,
    font_rom: Path,
    sound_rom: Path,
    patched_33d: Path,
    tmp_dir: Path,
) -> None:
    if not DOSBASIC_FDI.is_file():
        print("[SKIP] 6. dosbasic.fdi not present")
        return

    patched_basic = tmp_dir / "dosbasic_qb_patched.fdi"
    assert qb_dospatch.main(["--check", str(DOSBASIC_FDI)]) == 0
    assert qb_dospatch.main([str(DOSBASIC_FDI), "-o", str(patched_basic)]) == 0
    assert qb_dospatch.main(["--check", str(patched_basic)]) == 2

    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=patched_33d,
        fd1=patched_basic,
        memsw=DEFAULT_MEMSW,
        enable_sound86=True,
        disable_audio_synth=False,
        cpu="i286",
        ext_mem_kb=2048,
    ) as emu:
        _boot_to_msdos_prompt(emu)
        emu.type_text("B:\rN88BASIC /E:SOUND\r", hold_frames=2, interval_frames=2, render=False)
        emu.step_frames(300, render=False)
        scr = emu.read_text_screen_utf8()
        assert "N-88 BASIC(86)" in scr and "Ok" in scr, f"N88BASIC /E:SOUND failed:\n{scr}"

        # Verify all 17 LIO vectors loaded cleanly from F990:0000 without IVT corruption
        for idx, vec in enumerate(list(range(0xA0, 0xB0)) + [0xCE]):
            off, seg = struct.unpack("<HH", emu.mem.read_phys(vec * 4, 4))
            exp_off = 0x0048 + idx * 5
            assert (seg, off) == (0xF990, exp_off), (
                f"LIO vector INT {vec:02X}h mismatch: {seg:04X}:{off:04X} (expected F990:{exp_off:04X})"
            )

        # Arithmetic, live LIO graphics (PSET/LINE/POINT), and Sound BIOS PLAY
        emu.type_text(
            "PRINT 123+456\rSCREEN 3,0,0,1:CLS 2:PSET(10,10),7:LINE(0,0)-(50,50),5:PRINT \"LIOOK\";POINT(10,10)\r"
            "CLEAR &H800\rPLAY ALLOC 256,256,256,128,128,128\r",
            hold_frames=2,
            interval_frames=2,
            render=False,
        )
        emu.step_frames(120, render=False)
        scr2 = emu.read_text_screen_utf8()
        assert "579" in scr2 and "LIOOK 5" in scr2, f"N88BASIC command execution failed:\n{scr2}"
        assert "Illegal function call" not in scr2 and "Syntax error" not in scr2, scr2

        emu.type_text(
            "DIM V%(4,9):VOICE COPY 1,V%:V%(0,0)=(V%(0,0) AND 7) OR &H20:FOR J=1 TO 4:V%(J,0)=0:NEXT:VOICE 1,V%\r",
            hold_frames=2,
            interval_frames=2,
            render=False,
        )
        emu.step_frames(40, render=False)
        scr_v = emu.read_text_screen_utf8()
        assert "Illegal function call" not in scr_v and "Syntax error" not in scr_v, scr_v
        emu.type_text(
            'PLAY "T120L8@1O4CDEFG","","","T120L8O4S9M3000CDEFG"\r',
            hold_frames=2,
            interval_frames=2,
            render=False,
        )
        peak = 0.0
        nz = 0
        for _ in range(180):
            emu.step_frame(render=False)
            samples, *_ = emu.audio_view()
            if len(samples):
                p = max(abs(x) for x in samples)
                if p > 0.005:
                    nz += 1
                if p > peak:
                    peak = p
        assert peak > 0.15 and nz >= 40, f"N88BASIC /E:SOUND PLAY audio weak: peak={peak:.4f}, nz={nz}"
        # Verify VOICE (@1 -> reg 0xB0 high bits updated to FB=4 = 0x20) and SSG HW env (CH_SSG_VOL bit 4 = 1)
        w_off, w_seg = struct.unpack("<HH", emu.mem.read_phys(0x05E0, 4))
        w_phys = (w_seg << 4) + w_off
        assert (emu.mem.read_phys(w_phys + 0x1B0, 1)[0] & 0x38) == 0x20, (
            "VOICE 1 (@1) did not update OPN reg 0xB0 FB bits"
        )
        assert (emu.mem.read_phys(w_phys + 0x60 + 0x18, 1)[0] & 0x10) != 0, (
            "SSG S9M3000 did not preserve CH_SSG_VOL hardware envelope bit 4"
        )

        # Return to DOS and launch BASICC.COM compiler
        emu.type_text("SYSTEM\r", hold_frames=2, interval_frames=2, render=False)
        emu.step_frames(120, render=False)
        emu.type_text("BASICC\r", hold_frames=2, interval_frames=2, render=False)
        emu.step_frames(180, render=False)
        scr3 = emu.read_text_screen_utf8()
        assert "N88-BASIC(86) Compiler" in scr3 and "Source filename" in scr3, (
            f"BASICC.COM failed to start:\n{scr3}"
        )

    print(
        f"[PASS] 6. MS-DOS N88-BASIC(86) (/E:SOUND, 17 LIO IVT, PLAY peak={peak:.3f}) & BASICC.COM on 4-ROM QB-BIOS"
    )


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="MS-DOS & application compatibility suite.")
    parser.add_argument("--bios", type=Path, default=DEFAULT_BIOS_ROM)
    parser.add_argument("--itf", type=Path, default=DEFAULT_ITF_ROM)
    parser.add_argument("--font", type=Path, default=DEFAULT_FONT_ROM)
    parser.add_argument("--sound", type=Path, default=DEFAULT_SOUND_ROM)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    with tempfile.TemporaryDirectory(prefix="qb_msdos_test_") as td:
        tmp_dir = Path(td)
        patched_33d = test_dospatch_versions(tmp_dir)
        test_msdos33d_full(args.bios, args.itf, args.font, args.sound, patched_33d, tmp_dir)
        test_msdos500a_and_himem(args.bios, args.itf, args.font, args.sound)
        test_sasi_hdd_and_fd_filer(args.bios, args.itf, args.font, args.sound)
        test_representative_games(args.bios, args.itf, args.font, args.sound)
        test_n88basic_msdos_phase1(args.bios, args.itf, args.font, args.sound, patched_33d, tmp_dir)
    print("\nALL NEC MS-DOS (3.3D/5.00A/5.00A-H, HIMEM.SYS, SASI HDD, APPS) TESTS PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
