#!/usr/bin/env python3
"""Phase 3 verification test suite for `build/qb_itf.rom` (32 KB ITF ROM).

Verifies:
  1) Exact binary size (0x8000 / 32,768 bytes), reset vector at +0x7FF0
     (`JMP FAR F800:0000`), clean-room ID banner, and absence of third-party
     copyright strings.
  2) ITF POST banner (`QB-BIOS ITF` / `MEMORY 640KB ... OK`), audible PiPo
     startup beep (2 kHz -> 1 kHz) with clean post-beep mute & 2 kHz reload,
     8 MHz PIT clock detection, and 15 kHz CRT mode initialization.
  3) Golden baseline comparison against real UX21 `itf_ux.rom` at both
     `itf_to_bios` and `ipl_entry` checkpoints (V30 0 KB & i286 2048 KB).
  4) 80286 extended memory probing matrix (0 KB, 2048 KB, 14.6 MB, and 14 MB
     with 15 MB memory hole `0x043B`), plus cleanup of temporary GDT/sentinel.
  5) Soft reset (preserves custom Memory Switch), Hard reset (restores
     initial Memory Switch), and corrupted Memory Switch recovery (all-0x00,
     all-0xFF, invalid SW3).
  6) External 80286 `SHUT0=0` shutdown reset passthrough while ITF bank is
     active (preserves RAM, disables ITF bank, hands off to BIOS shutdown).
  7) OS boot verification with `qb_itf.rom` + `qb_font.rom` + `qb_sound.rom`
     + `bios_ux.rom`: FreeDOS(98) (V30 & i286 w/ XMS/HMA), NEC MS-DOS 3.3D,
     and NEC MS-DOS 5.00A.
"""

from __future__ import annotations

import argparse
import json
import re
import struct
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools.capture_baseline import capture_baseline  # noqa: E402
from tools.qb_harness import (  # noqa: E402
    AccessKind,
    DEFAULT_DIPSW,
    DEFAULT_MEMSW,
    DEFAULT_REAL_ROM_DIR,
    DEFAULT_RTC_STR,
    StopReason,
    open_session,
    wait_for_dos_prompt,
)
from qutebee_debug import ResetKind  # noqa: E402
from tools.verify_rom_sizes import EXPECTED_ROM_SIZES, verify_rom_file  # noqa: E402

DEFAULT_ITF_ROM = REPO_ROOT / "build" / "qb_itf.rom"
DEFAULT_FONT_ROM = REPO_ROOT / "build" / "qb_font.rom"
DEFAULT_SOUND_ROM = REPO_ROOT / "build" / "qb_sound.rom"
DEFAULT_BIOS_ROM = DEFAULT_REAL_ROM_DIR / "bios_ux.rom"

V30_BASELINE_JSON = REPO_ROOT / "tests" / "baselines" / "ux21_v30_fd98_2hd.json"
FD98_IMG = REPO_ROOT / "emu" / "bin98" / "fd98_2hd.img"
DOS33D_IMG = REPO_ROOT / "emu" / "bin98" / "dos33d.img"
DOS50_IMG = REPO_ROOT / "emu" / "bin98" / "dos50_sip_applied.img"

DEFAULT_MSW_LIST = [0x48, 0x05, 0x04, 0x00, 0x01, 0x00, 0x00, 0x6E]
DOS_PROMPT_RE = re.compile(r"^[A-Z]:?(?:\\[^\n]*)?>\s*$")


def _run_to_itf_handoff(emu, *, max_frames: int = 1200):
    """Run until ITF executes `OUT 043Dh, 12h` and enters BIOS ROM (CS >= 0xE800)."""
    bp = emu.breakpoints.add_io(0x043D, 0x043D, access=AccessKind.WRITE)
    switched = False
    for _ in range(64):
        res = emu.run_until_break(max_frames=max_frames, render=False)
        if res.stop_reason != StopReason.OBSERVER_BREAK:
            raise AssertionError(
                f"Did not reach ITF->BIOS port 0x043D write within {max_frames} frames "
                f"(stop_reason={res.stop_reason.name})"
            )
        for _ in range(16):
            emu.step_instruction()
            snap = emu.snapshot()
            if int(snap.sys_io.itf_bank) != 0:
                break
            if int(snap.cpu.cs) >= 0xE800:
                switched = True
                break
        if switched:
            break
    emu.breakpoints.remove(bp)
    assert switched, "Failed to observe ITF->BIOS handoff (itf_bank=0 with CS>=0xE800)"
    return emu.snapshot()


def test_binary_layout(itf_rom: Path) -> None:
    res = verify_rom_file("itf", itf_rom)
    assert res.ok, f"ITF ROM size check failed: {res}"
    data = itf_rom.read_bytes()
    assert len(data) == EXPECTED_ROM_SIZES["itf"]

    # Reset vector at +0x7FF0 (FFFF:0000): JMP FAR F800:0000 (EA 00 00 00 F8)
    reset_vec = data[0x7FF0:0x7FF5]
    assert reset_vec == bytes([0xEA, 0x00, 0x00, 0x00, 0xF8]), (
        f"Unexpected reset vector at +0x7FF0: {reset_vec.hex()}"
    )

    # Clean-room ID banner at +0x7FC0
    id_area = data[0x7FC0:0x7FF0]
    assert b"QB-BIOS ITF ROM" in id_area, f"Missing clean-room ID at +0x7FC0: {id_area!r}"

    # No third-party copyright strings
    lower = data.lower()
    for forbidden in (b"nec corporation", b"seiko epson", b"studio milmake", b"epson4096"):
        assert forbidden not in lower, f"Forbidden string found in qb_itf.rom: {forbidden!r}"

    print("[PASS] 1. Binary size (32,768 B), reset vector FFFF:0000, and clean-room checks")


def test_banner_pipo_and_modes(itf_rom: Path, font_rom: Path, sound_rom: Path, bios_rom: Path) -> None:
    # (a) V30 10MHz 24kHz: verify banner, memory string, and audible PiPo beep
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_IMG,
        cpu="v30",
        ext_mem_kb=0,
    ) as emu:
        saw_banner = False
        saw_mem_ok = False
        saw_beep_unmuted = False
        peak_beep = 0.0
        for _ in range(40):
            emu.step_frame(render=False)
            snap = emu.snapshot()
            screen = emu.read_text_screen_utf8()
            if "QB-BIOS ITF" in screen:
                saw_banner = True
            if "MEMORY 640KB OK" in screen:
                saw_mem_ok = True
            if not snap.ppi.beep_muted:
                saw_beep_unmuted = True
            samples, *_ = emu.audio_view()
            if len(samples):
                p = max(abs(x) for x in samples)
                if p > peak_beep:
                    peak_beep = p
            if int(snap.sys_io.itf_bank) == 0:
                break
        assert saw_banner, "Did not see 'QB-BIOS ITF' banner during POST"
        assert saw_mem_ok, "Did not see 'MEMORY 640KB OK' during V30 POST"
        assert saw_beep_unmuted, "PiPo beep never unmuted during POST"
        assert peak_beep > 0.01, f"Expected audible PiPo beep waveform, peak={peak_beep:.5f}"

    # (b) 8 MHz PIT clock mode: verify PIT ch1 reload == 998 and 0000:0501 bit 7 == 1
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_IMG,
        cpu="i286",
        ext_mem_kb=0,
        pit_clock_8mhz=True,
    ) as emu:
        snap = _run_to_itf_handoff(emu)
        assert int(snap.pit.channels[1].reload) == 998, (
            f"Expected 8MHz PIT ch1 reload 998, got {snap.pit.channels[1].reload}"
        )
        assert bool(snap.ppi.beep_muted), "BEEP should be muted at BIOS handoff"
        flag1 = emu.mem.read_phys(0x000501, 1)[0]
        assert flag1 == 0xA4, f"Expected 0000:0501=0xA4 (i286 8MHz 640KB), got 0x{flag1:02X}"

    # (c) 15 kHz CRT mode (DIPSW1-1 OFF -> dipsw[0] bit 0 = 1)
    dipsw_15k = (DEFAULT_DIPSW[0] | 0x01, DEFAULT_DIPSW[1], DEFAULT_DIPSW[2])
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_IMG,
        cpu="v30",
        dipsw=dipsw_15k,
    ) as emu:
        snap = _run_to_itf_handoff(emu)
        assert bool(snap.gdc.crt15khz), "Expected GDC 15kHz mode enabled"
        assert int(snap.gdc.crtc_bl) == 7 and int(snap.gdc.crtc_cl) == 8, (
            f"Expected 15kHz CRTC BL=7/CL=8, got BL={snap.gdc.crtc_bl}/CL={snap.gdc.crtc_cl}"
        )
        assert int(snap.gdc.mode_ff1) == 0x80, (
            f"Expected 15kHz mode_ff1=0x80, got 0x{snap.gdc.mode_ff1:02X}"
        )

    print(
        f"[PASS] 2. Banner, PiPo beep (peak={peak_beep:.3f}), 8MHz PIT (reload=998), and 15kHz CRT mode"
    )


def test_golden_baseline_diff(
    itf_rom: Path, font_rom: Path, sound_rom: Path, bios_rom: Path
) -> None:
    real_v30 = json.loads(V30_BASELINE_JSON.read_text(encoding="utf-8"))
    qb_v30 = capture_baseline(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_IMG,
        hd0=None,
        cpu="v30",
        ext_mem_kb=0,
        deterministic_rtc=DEFAULT_RTC_STR,
    )

    real_286 = capture_baseline(
        bios_rom=bios_rom,
        itf_rom=DEFAULT_REAL_ROM_DIR / "itf_ux.rom",
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_IMG,
        hd0=None,
        cpu="i286",
        ext_mem_kb=2048,
        deterministic_rtc=DEFAULT_RTC_STR,
    )
    qb_286 = capture_baseline(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_IMG,
        hd0=None,
        cpu="i286",
        ext_mem_kb=2048,
        deterministic_rtc=DEFAULT_RTC_STR,
    )

    for label, real_data, qb_data in (("V30 0KB", real_v30, qb_v30), ("i286 2048KB", real_286, qb_286)):
        # Check itf_to_bios hardware registers & work area key bytes
        r_itf = real_data["checkpoints"]["itf_to_bios"]
        q_itf = qb_data["checkpoints"]["itf_to_bios"]
        assert q_itf["pc"] == "FD80:0002", f"{label}: unexpected handoff PC {q_itf['pc']}"
        assert q_itf["snapshot"]["sys_io"]["itf_bank"] == 0
        assert (
            q_itf["bios_work_area_0400_05ff"]["key_fields"]
            == r_itf["bios_work_area_0400_05ff"]["key_fields"]
        ), f"{label}: itf_to_bios key_fields mismatch"

        rs, qs = r_itf["snapshot"], q_itf["snapshot"]
        for u in ("master", "slave"):
            assert qs["pic"][u]["icw"] == rs["pic"][u]["icw"], f"{label}: PIC {u} ICW mismatch"
            assert qs["pic"][u]["imr"] == rs["pic"][u]["imr"], f"{label}: PIC {u} IMR mismatch"
            assert qs["pic"][u]["int_offset"] == rs["pic"][u]["int_offset"]
        for ch in range(3):
            for k in ("reload", "mode", "rl_mode", "active"):
                assert qs["pit"]["channels"][ch][k] == rs["pit"]["channels"][ch][k], (
                    f"{label}: PIT ch{ch}.{k} mismatch"
                )
        assert qs["dmac"]["command"] == rs["dmac"]["command"]
        assert qs["dmac"]["dma_1mb_boundary"] == rs["dmac"]["dma_1mb_boundary"]
        for ch in range(4):
            assert qs["dmac"]["channels"][ch]["masked"] == rs["dmac"]["channels"][ch]["masked"]
            assert qs["dmac"]["channels"][ch]["bound"] == rs["dmac"]["channels"][ch]["bound"]
        for k in ("mode_ff1", "mode_ff2", "crt15khz", "degpal", "crtc", "anapal_grb"):
            assert qs["gdc"][k] == rs["gdc"][k], f"{label}: GDC.{k} mismatch"
        for unit in ("master", "slave"):
            for k in ("sync", "scroll", "csrform", "pitch", "display_enabled"):
                assert qs["gdc"][unit][k] == rs["gdc"][unit][k], f"{label}: GDC.{unit}.{k} mismatch"

        # Check ipl_entry: entire 512-byte BIOS work area (0000:0400-05FF) must match byte-for-byte!
        r_ipl = real_data["checkpoints"]["ipl_entry"]
        q_ipl = qb_data["checkpoints"]["ipl_entry"]
        assert q_ipl["pc"] == "1FC0:0000"
        assert q_ipl["boot_device_0584"] == r_ipl["boot_device_0584"]
        assert (
            q_ipl["bios_work_area_0400_05ff"]["raw_hex"]
            == r_ipl["bios_work_area_0400_05ff"]["raw_hex"]
        ), f"{label}: ipl_entry 0000:0400-05FF work area differs from real UX21 baseline!"
        assert (
            q_ipl["ivt_0000_007f"]["raw_hex"] == r_ipl["ivt_0000_007f"]["raw_hex"]
        ), f"{label}: ipl_entry IVT differs from real UX21 baseline!"

    print(
        "[PASS] 3. Golden baseline comparison: 0 byte diffs in 0000:0400-05FF & IVT at IPL entry (V30 & i286)"
    )


def test_ext_mem_probe_matrix(
    itf_rom: Path, font_rom: Path, sound_rom: Path, bios_rom: Path
) -> None:
    cases = [
        ("v30", 0, False, 0x00, 0x40, 0x64),
        ("i286", 0, False, 0x00, 0x41, 0x24),
        ("i286", 2048, False, 0x10, 0x41, 0x24),
        ("i286", 4096, False, 0x20, 0x41, 0x24),
        ("i286", 14976, False, 0x75, 0x41, 0x24),  # 14.625 MB max
        ("i286", 14976, True, 0x70, 0x41, 0x24),   # 14.0 MB clamped by 15MB hole
    ]
    for cpu, ext_kb, hole15m, exp_blocks, exp_sys_type, exp_flag1 in cases:
        with open_session(
            bios_rom=bios_rom,
            itf_rom=itf_rom,
            font_rom=font_rom,
            sound_rom=sound_rom,
            fd0=FD98_IMG,
            cpu=cpu,
            ext_mem_kb=ext_kb,
            mem_hole_15m=hole15m,
        ) as emu:
            snap = _run_to_itf_handoff(emu)
            got_blocks = emu.mem.read_phys(0x000401, 1)[0]
            got_sys_type = emu.mem.read_phys(0x000480, 1)[0]
            got_flag1 = emu.mem.read_phys(0x000501, 1)[0]
            assert got_blocks == exp_blocks, (
                f"cpu={cpu} ext={ext_kb} hole={hole15m}: 0401h got 0x{got_blocks:02X}, expected 0x{exp_blocks:02X}"
            )
            assert got_sys_type == exp_sys_type, (
                f"cpu={cpu}: 0480h got 0x{got_sys_type:02X}, expected 0x{exp_sys_type:02X}"
            )
            assert got_flag1 == exp_flag1, (
                f"cpu={cpu}: 0501h got 0x{got_flag1:02X}, expected 0x{exp_flag1:02X}"
            )
            assert not snap.sys_io.a20_enabled, "A20 must be disabled after PM memory probe"
            assert not snap.cpu.protected_mode, "CPU must be back in Real Mode after PM probe"
            # Verify temporary GDT, sentinel, and internal PM signature were zeroed
            assert emu.mem.read_phys(0x000000, 2) == b"\x00\x00"
            assert emu.mem.read_phys(0x000408, 4) == b"\x00\x00\x00\x00"
            assert emu.mem.read_phys(0x000600, 0x40) == b"\x00" * 0x40

            screen = emu.read_text_screen_utf8(include_when_display_off=True)
            if exp_blocks > 0:
                expected_str = f"MEMORY 640KB + {exp_blocks * 128}KB OK"
                assert expected_str in screen, f"Expected {expected_str!r} in screen:\n{screen}"

    print("[PASS] 4. 80286 extended memory probe matrix (0KB / 2MB / 4MB / 14.6MB / 15MB hole)")


def test_resets_and_memsw_protection(
    itf_rom: Path, font_rom: Path, sound_rom: Path, bios_rom: Path
) -> None:
    # (a) Soft reset preserves custom Memory Switch; Hard reset restores initial Memory Switch
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_IMG,
        cpu="i286",
        ext_mem_kb=2048,
        memsw=DEFAULT_MEMSW,
    ) as emu:
        _, _, f1 = wait_for_dos_prompt(emu, prompt_re=DOS_PROMPT_RE, timeout_frames=1200)
        custom_msw = [0x4C, 0x05, 0x04, 0x08, 0x01, 0x00, 0x00, 0x6E]
        for i, val in enumerate(custom_msw):
            emu.mem.write_phys(0xA3FE2 + i * 4, bytes([val]))

        # Soft reset must preserve custom_msw
        emu.reset(ResetKind.SOFT)
        snap_soft = _run_to_itf_handoff(emu)
        assert list(snap_soft.sys_io.memsw) == custom_msw, (
            f"Soft reset clobbered Memory Switch: got {list(snap_soft.sys_io.memsw)}, expected {custom_msw}"
        )
        assert not snap_soft.sys_io.msw_accessable, "MSW write lock must be restored after ITF"
        _, _, f2 = wait_for_dos_prompt(emu, prompt_re=DOS_PROMPT_RE, timeout_frames=1200)

        # Hard reset must restore configured initial DEFAULT_MEMSW
        emu.reset(ResetKind.HARD)
        snap_hard = _run_to_itf_handoff(emu)
        assert list(snap_hard.sys_io.memsw) == list(DEFAULT_MEMSW), (
            f"Hard reset memsw mismatch: got {list(snap_hard.sys_io.memsw)}"
        )
        _, _, f3 = wait_for_dos_prompt(emu, prompt_re=DOS_PROMPT_RE, timeout_frames=1200)

    # (b) Corrupted / uninitialized Memory Switch auto-recovery (all 0x00, all 0xFF, bad SW3)
    for label, bad_msw in (
        ("all-0x00", (0x00,) * 8),
        ("all-0xFF", (0xFF,) * 8),
        ("invalid-SW3", (0x48, 0x05, 0x07, 0x00, 0x01, 0x00, 0x00, 0x6E)),
    ):
        with open_session(
            bios_rom=bios_rom,
            itf_rom=itf_rom,
            font_rom=font_rom,
            sound_rom=sound_rom,
            fd0=FD98_IMG,
            cpu="v30",
            memsw=bad_msw,
        ) as emu:
            snap = _run_to_itf_handoff(emu)
            assert list(snap.sys_io.memsw) == DEFAULT_MSW_LIST, (
                f"Corrupted MSW ({label}) was not repaired to defaults: {list(snap.sys_io.memsw)}"
            )
            assert not snap.sys_io.msw_accessable, "MSW write access left unlocked after repair!"

    print(
        f"[PASS] 5. Soft reset (MSW preserved, {f2}f), Hard reset ({f3}f), and corrupted MSW repair"
    )


def test_external_shut0_passthrough(
    itf_rom: Path, font_rom: Path, sound_rom: Path, bios_rom: Path
) -> None:
    """Verify external SHUT0=0 reset while itf_bank=1 preserves RAM and returns via BIOS."""
    with open_session(
        bios_rom=bios_rom,
        itf_rom=itf_rom,
        font_rom=font_rom,
        sound_rom=sound_rom,
        fd0=FD98_IMG,
        cpu="i286",
        ext_mem_kb=2048,
    ) as emu:
        # At power-on, itf_bank == 1. Prepare a return frame in RAM + sentinel bytes,
        # clear SHUT0 via a 2-instruction stub (`MOV AL, 0Eh; OUT 37h, AL; OUT F0h, AL`),
        # and confirm ITF does NOT clear RAM and returns cleanly to our target at 0200:0000!
        emu.mem.write_phys(0x01234, b"KEEP_RAM!")
        # Return stack at 0030:00F0 holding CS:IP = 0200:0000
        emu.mem.write_phys(0x003F0, struct.pack("<HH", 0x0000, 0x0200))
        # Save SS:SP = 0030:00F0 into 0000:0404..0407 (and ensure 0408..040B != "QBPM")
        emu.mem.write_phys(0x00404, struct.pack("<HH", 0x00F0, 0x0030))
        emu.mem.write_phys(0x00408, b"\x00\x00\x00\x00")
        # Return target at 0200:0000: HLT
        emu.mem.write_phys(0x02000, bytes([0xF4]))
        # Trigger stub at 0100:0000: B0 0E E6 37 E6 F0 F4 (OUT 37h, 0Eh; OUT F0h, AL; HLT)
        emu.mem.write_phys(0x01000, bytes([0xB0, 0x0E, 0xE6, 0x37, 0xE6, 0xF0, 0xF4]))
        emu.regs.update(cs=0x0100, ip=0x0000, ss=0x0030, sp=0x00E0)

        emu.breakpoints.add_exec_phys(0x02000, temporary=True)
        res = emu.run_until_break(max_frames=60, render=False)
        snap = emu.snapshot()
        assert res.stop_reason == StopReason.OBSERVER_BREAK, (
            f"External SHUT0=0 passthrough did not reach return target 0200:0000 "
            f"(stop={res.stop_reason.name}, pc={snap.cpu.cs:04X}:{snap.cpu.ip:04X})"
        )
        assert int(snap.sys_io.itf_bank) == 0, "ITF bank should be disabled after SHUT0 passthrough"
        assert emu.mem.read_phys(0x01234, 9) == b"KEEP_RAM!", (
            "External SHUT0=0 passthrough unexpectedly cleared conventional RAM!"
        )

    print("[PASS] 6. External 80286 SHUT0=0 shutdown passthrough (RAM preserved, clean RETF)")


def test_os_boot_matrix(
    itf_rom: Path, font_rom: Path, sound_rom: Path, bios_rom: Path
) -> None:
    os_cases = [
        ("FreeDOS(98) V30", FD98_IMG, "v30", 0, "FreeCom"),
        ("FreeDOS(98) i286+2MB", FD98_IMG, "i286", 2048, "FreeCom"),
        ("FreeDOS(98) i286+4MB", FD98_IMG, "i286", 4096, "FreeCom"),
        ("NEC MS-DOS 3.3D V30", DOS33D_IMG, "v30", 0, "3.30"),
        ("NEC MS-DOS 3.3D i286+2MB", DOS33D_IMG, "i286", 2048, "3.30"),
        ("NEC MS-DOS 5.00A i286+2MB", DOS50_IMG, "i286", 2048, "5.00"),
    ]
    for label, img, cpu, ext_kb, expected_token in os_cases:
        assert img.is_file(), f"Missing OS image: {img}"
        with open_session(
            bios_rom=bios_rom,
            itf_rom=itf_rom,
            font_rom=font_rom,
            sound_rom=sound_rom,
            fd0=img,
            cpu=cpu,
            ext_mem_kb=ext_kb,
        ) as emu:
            # Handle MS-DOS blank-disk Date/Time prompts if displayed
            ready = False
            boot_frames = 0
            for _ in range(240):
                emu.step_frames(5, render=False)
                boot_frames += 5
                screen = emu.read_text_screen_utf8()
                if "日付を入力してください" in screen or "Enter new date" in screen:
                    emu.type_text("\r", hold_frames=2, interval_frames=2, render=False)
                    emu.step_frames(30, render=False)
                    boot_frames += 30
                    screen2 = emu.read_text_screen_utf8()
                    if "時刻を入力してください" in screen2 or "Enter new time" in screen2:
                        emu.type_text("\r", hold_frames=2, interval_frames=2, render=False)
                    ready = True
                    break
                if any(DOS_PROMPT_RE.match(ln.rstrip()) for ln in screen.splitlines()[:24]):
                    ready = True
                    break
            assert ready, (
                f"{label}: timed out waiting for OS prompt:\n"
                f"{emu.read_text_screen_utf8(include_when_display_off=True)}"
            )

            boot_screen, prompt, settle_f = wait_for_dos_prompt(
                emu, prompt_re=DOS_PROMPT_RE, timeout_frames=600, settle_frames=8
            )
            boot_frames += settle_f
            if "i286+4MB" in label:
                assert "0x003F0000" in boot_screen, (
                    f"Expected 4MB XMS detection (0x003F0000) in FreeDOS(98):\n{boot_screen}"
                )
            emu.type_text("VER\r", hold_frames=2, interval_frames=2, render=False)
            cmd_screen, _, cmd_frames = wait_for_dos_prompt(
                emu,
                prompt_re=DOS_PROMPT_RE,
                timeout_frames=600,
                settle_frames=8,
                previous_screen=boot_screen,
            )
            assert expected_token in cmd_screen, (
                f"{label}: expected {expected_token!r} in VER output:\n{cmd_screen}"
            )
            print(f"       - {label:<26s}: prompt={prompt!r} boot={boot_frames}f VER={cmd_frames}f")

    print("[PASS] 7. OS boot matrix (FreeDOS(98) & NEC MS-DOS 3.3D / 5.00A on V30 & i286)")


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Phase 3 verification suite for qb_itf.rom.")
    parser.add_argument("--itf", type=Path, default=DEFAULT_ITF_ROM)
    parser.add_argument("--font", type=Path, default=DEFAULT_FONT_ROM)
    parser.add_argument("--sound", type=Path, default=DEFAULT_SOUND_ROM)
    parser.add_argument("--bios", type=Path, default=DEFAULT_BIOS_ROM)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    test_binary_layout(args.itf)
    test_banner_pipo_and_modes(args.itf, args.font, args.sound, args.bios)
    test_golden_baseline_diff(args.itf, args.font, args.sound, args.bios)
    test_ext_mem_probe_matrix(args.itf, args.font, args.sound, args.bios)
    test_resets_and_memsw_protection(args.itf, args.font, args.sound, args.bios)
    test_external_shut0_passthrough(args.itf, args.font, args.sound, args.bios)
    test_os_boot_matrix(args.itf, args.font, args.sound, args.bios)
    print("\nALL PHASE 3 (qb_itf.rom) VERIFICATION TESTS PASSED.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
