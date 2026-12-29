#!/usr/bin/env python3
"""End-to-end verification test suite for `tools/qb_dospatch.py`.

Verifies:
  1) CLI inspection (`--check`) & safety guards (no in-place overwrite, no source mutation,
     FDI 4096-byte header support, safe failure on non-matching images).
  2) Unpatched `dos33d.img` fails to boot on a NEC-copyright-stripped, checksum-compensated
     test BIOS ROM (confirming the NEC machine check triggers).
  3) `tools/qb_dospatch.py` creates a non-destructive patched copy of `dos33d.img` that
     boots cleanly on BOTH:
       - NEC-copyright-stripped test BIOS ROM (`0xE8DD8` overwritten + checksum fixed)
       - Full BASIC-area-blanked test BIOS ROM (`0xE8000-0xF7FFF` filled with 0xFF + checksum fixed)
     and executes `VER` and `DIR` at the MS-DOS prompt.
  4) Existing `dos33d_dispelled.img` and `dos50_sip_applied.img` also boot cleanly and run
     `VER` / `DIR` on the NEC-stripped & BASIC-blanked test BIOS ROMs (confirming no
     secondary NEC checks).
"""

from __future__ import annotations

import argparse
import hashlib
import re
import struct
import sys
import tempfile
import time
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tools import qb_dospatch  # noqa: E402
from tools.qb_harness import (  # noqa: E402
    make_no_nec_test_bios,
    open_session,
    wait_for_dos_prompt,
)

BIN98_DIR = REPO_ROOT / "emu" / "bin98"
DOS33D_IMG = BIN98_DIR / "dos33d.img"
DOS33D_DISPELLED_IMG = BIN98_DIR / "dos33d_dispelled.img"
DOS50_SIP_IMG = BIN98_DIR / "dos50_sip_applied.img"
DOSBASIC_FDI = BIN98_DIR / "dosbasic.fdi"
FD98_IMG = BIN98_DIR / "fd98_2hd.img"

MSDOS_PROMPT_RE = re.compile(r"^[A-Z]:?(?:\\[^\n]*)?>\s*$")


def _sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def _wait_msdos_ready_and_run_commands(
    bios_rom: Path,
    fd0: Path,
    *,
    expected_ver_substr: str,
    use_gui: bool | None = None,
    boot_timeout_frames: int = 1200,
) -> None:
    """Boot MS-DOS, pass Date/Time prompts if shown, then run VER and DIR."""
    t0 = time.perf_counter()
    with open_session(bios_rom=bios_rom, fd0=fd0, use_gui=use_gui) as emu:
        # Advance until either Date/Time prompt or direct A> prompt appears.
        date_or_prompt_hit = False
        for _ in range(boot_timeout_frames // 5):
            emu.step_frames(5, render=False)
            screen = emu.read_text_screen_utf8()
            if "日付を入力してください" in screen or "Enter new date" in screen:
                emu.type_text("\r", hold_frames=2, interval_frames=2, render=False)
                emu.step_frames(30, render=False)
                screen2 = emu.read_text_screen_utf8()
                if "時刻を入力してください" in screen2 or "Enter new time" in screen2:
                    emu.type_text("\r", hold_frames=2, interval_frames=2, render=False)
                date_or_prompt_hit = True
                break
            if any(MSDOS_PROMPT_RE.match(ln.rstrip()) for ln in screen.splitlines()[:24]):
                date_or_prompt_hit = True
                break

        if not date_or_prompt_hit:
            final = emu.read_text_screen_utf8(include_when_display_off=True)
            raise AssertionError(
                f"MS-DOS did not reach date/command prompt for {fd0.name}:\n{final}"
            )

        boot_screen, prompt_line, _ = wait_for_dos_prompt(
            emu,
            prompt_re=MSDOS_PROMPT_RE,
            timeout_frames=600,
            settle_frames=8,
            render=bool(use_gui),
        )

        # Execute VER
        emu.type_text("VER\r", hold_frames=2, interval_frames=2, render=False)
        ver_screen, _, _ = wait_for_dos_prompt(
            emu,
            prompt_re=MSDOS_PROMPT_RE,
            timeout_frames=600,
            settle_frames=8,
            previous_screen=boot_screen,
            render=bool(use_gui),
        )
        if expected_ver_substr not in ver_screen:
            raise AssertionError(
                f"Expected {expected_ver_substr!r} in VER output for {fd0.name}:\n{ver_screen}"
            )

        # Execute DIR
        emu.type_text("DIR\r", hold_frames=2, interval_frames=2, render=False)
        dir_screen, _, _ = wait_for_dos_prompt(
            emu,
            prompt_re=MSDOS_PROMPT_RE,
            timeout_frames=600,
            settle_frames=8,
            previous_screen=ver_screen,
            render=bool(use_gui),
        )
        if "COMMAND" not in dir_screen:
            raise AssertionError(
                f"Expected 'COMMAND' in DIR output for {fd0.name}:\n{dir_screen}"
            )

        print(
            f"  [PASS] {fd0.name} on {bios_rom.name}: prompt={prompt_line!r}, "
            f"VER({expected_ver_substr}) & DIR OK ({time.perf_counter() - t0:.2f}s)"
        )


def _assert_unpatched_fails_on_no_nec_rom(bios_rom: Path, fd0: Path, *, use_gui: bool | None) -> None:
    with open_session(bios_rom=bios_rom, fd0=fd0, use_gui=use_gui) as emu:
        emu.step_frames(450, render=False)
        screen = emu.read_text_screen_utf8(include_when_display_off=True)
        if "MS-DOS" in screen or "Command" in screen or "日付を入力してください" in screen:
            raise AssertionError(
                f"Unpatched {fd0.name} unexpectedly booted on {bios_rom.name}:\n{screen}"
            )
    print(f"  [PASS] Unpatched {fd0.name} blocked as expected on {bios_rom.name}")


def _test_cli_and_fdi(tmp_dir: Path) -> Path:
    print("[1/4] Verifying qb_dospatch.py CLI checks, non-destructive guards, and FDI support...")
    orig_hash = _sha256(DOS33D_IMG)

    assert qb_dospatch.main(["--check", str(DOS33D_IMG)]) == 0
    assert qb_dospatch.main(["--check", str(DOS33D_DISPELLED_IMG)]) == 2
    assert qb_dospatch.main(["--check", str(DOS50_SIP_IMG)]) == 2
    assert qb_dospatch.main(["--check", str(FD98_IMG)]) == 1

    # Refuse in-place overwrite
    assert qb_dospatch.main([str(DOS33D_IMG), "-o", str(DOS33D_IMG)]) == 1

    # Patch dos33d.img -> new file
    patched_img = tmp_dir / "dos33d_qb_patched.img"
    assert qb_dospatch.main([str(DOS33D_IMG), "-o", str(patched_img)]) == 0
    assert patched_img.is_file()
    assert _sha256(DOS33D_IMG) == orig_hash, "Source dos33d.img was modified!"

    # Refuse overwrite without --force
    assert qb_dospatch.main([str(DOS33D_IMG), "-o", str(patched_img)]) == 1
    # Re-checking patched copy reports already patched (exit 2)
    assert qb_dospatch.main(["--check", str(patched_img)]) == 2

    # Verify exact 2-byte diff vs source (and identical to dos33d_dispelled.img IO.SYS bypass)
    src_bytes = DOS33D_IMG.read_bytes()
    dst_bytes = patched_img.read_bytes()
    assert len(src_bytes) == len(dst_bytes)
    diffs = [(i, src_bytes[i], dst_bytes[i]) for i in range(len(src_bytes)) if src_bytes[i] != dst_bytes[i]]
    assert len(diffs) == 2, f"Expected exact 2-byte diff, got {len(diffs)}"
    assert [(a, b) for _, a, b in diffs] == [(0x0E, 0xEB), (0x1F, 0x4D)]
    print(f"  [PASS] Raw IMG patch diff verified (2 bytes @ img+0x{diffs[0][0]:06X}: 0E 1F -> EB 4D)")

    # Verify Anex86 FDI (4096-byte header) support
    fdi_src = tmp_dir / "dos33d_test.fdi"
    fdi_dst = tmp_dir / "dos33d_test_patched.fdi"
    fdi_hdr = bytearray(0x1000)
    struct.pack_into("<8I", fdi_hdr, 0, 0, 0x90, 0x1000, len(src_bytes), 1024, 8, 2, 77)
    fdi_src.write_bytes(bytes(fdi_hdr) + src_bytes)
    assert qb_dospatch.main([str(fdi_src), "-o", str(fdi_dst)]) == 0
    fdi_out = fdi_dst.read_bytes()
    assert fdi_out[:0x1000] == bytes(fdi_hdr), "FDI header was altered!"
    assert fdi_out[0x1000:] == dst_bytes, "FDI body mismatch vs raw patched image!"
    print("  [PASS] Anex86 .fdi (4096B header) patching verified")

    # Verify N88-BASIC(86) disk image (dosbasic.fdi) & standalone EXE/COM patching
    if DOSBASIC_FDI.is_file():
        bas_orig_hash = _sha256(DOSBASIC_FDI)
        assert qb_dospatch.main(["--check", str(DOSBASIC_FDI)]) == 0
        bas_patched = tmp_dir / "dosbasic_qb_patched.fdi"
        assert qb_dospatch.main([str(DOSBASIC_FDI), "-o", str(bas_patched)]) == 0
        assert _sha256(DOSBASIC_FDI) == bas_orig_hash, "Source dosbasic.fdi was modified!"
        assert qb_dospatch.main(["--check", str(bas_patched)]) == 2

        # Exact 9-byte diff: BASICC.COM (2B: 1E EB -> EB 28)
        #   + N88BASIC.EXE #1 (2B code + 1B checksum low byte: AC12 -> ACF8)
        #   + N88BASIC.EXE #2 (2B code + 2B checksum: AE59 -> AF3F)
        b_src = DOSBASIC_FDI.read_bytes()
        b_dst = bas_patched.read_bytes()
        assert len(b_src) == len(b_dst)
        b_diffs = [i for i in range(len(b_src)) if b_src[i] != b_dst[i]]
        assert len(b_diffs) == 9, f"Expected exact 9-byte diff in dosbasic.fdi, got {len(b_diffs)}"

        # Standalone N88BASIC.EXE & BASICC.COM patching (non-destructive)
        with DOSBASIC_FDI.open("rb") as f:
            head = f.read(4096)
            cont = qb_dospatch.detect_container(DOSBASIC_FDI.stat().st_size, head, ".fdi")
            vol = qb_dospatch.find_fat_volumes(f, cont, DOSBASIC_FDI.stat().st_size)[0]
            n88_raw, _ = vol.read_file(*vol.find_root_file(b"N88BASICEXE"))
            bc_raw, _ = vol.read_file(*vol.find_root_file(b"BASICC  COM"))
        n88_src = tmp_dir / "N88BASIC.EXE"
        n88_dst = tmp_dir / "N88BASIC_patched.EXE"
        n88_src.write_bytes(n88_raw)
        assert qb_dospatch.main(["--check", str(n88_src)]) == 0
        assert qb_dospatch.main([str(n88_src), "-o", str(n88_src)]) == 1
        assert qb_dospatch.main([str(n88_src), "-o", str(n88_dst)]) == 0
        assert n88_src.read_bytes() == n88_raw
        assert qb_dospatch.main(["--check", str(n88_dst)]) == 2

        bc_src = tmp_dir / "BASICC.COM"
        bc_dst = tmp_dir / "BASICC_patched.COM"
        bc_src.write_bytes(bc_raw)
        assert qb_dospatch.main(["--check", str(bc_src)]) == 0
        assert qb_dospatch.main([str(bc_src), "-o", str(bc_dst)]) == 0
        assert bc_src.read_bytes() == bc_raw
        assert qb_dospatch.main(["--check", str(bc_dst)]) == 2
        print("  [PASS] N88BASIC.EXE (dual check + checksums) & BASICC.COM FDI/standalone patching verified")

    return patched_img


def run_all(*, use_gui: bool | None = None) -> None:
    with tempfile.TemporaryDirectory(prefix="qb_dospatch_") as td:
        tmp_dir = Path(td)
        patched_dos33d = _test_cli_and_fdi(tmp_dir)

        no_nec_rom = make_no_nec_test_bios(tmp_dir / "bios_no_nec.rom", blank_basic_area=False)
        blank_basic_rom = make_no_nec_test_bios(
            tmp_dir / "bios_blank_basic.rom", blank_basic_area=True
        )

        print("[2/4] Confirming unpatched dos33d.img fails on NEC-stripped test ROM...")
        _assert_unpatched_fails_on_no_nec_rom(no_nec_rom, DOS33D_IMG, use_gui=use_gui)

        print("[3/4] Booting qb_dospatch-patched dos33d on NEC-stripped & BASIC-blanked test ROMs...")
        _wait_msdos_ready_and_run_commands(
            no_nec_rom, patched_dos33d, expected_ver_substr="3.30", use_gui=use_gui
        )
        _wait_msdos_ready_and_run_commands(
            blank_basic_rom, patched_dos33d, expected_ver_substr="3.30", use_gui=use_gui
        )

        print("[4/4] Verifying dos33d_dispelled.img & dos50_sip_applied.img on both test ROMs...")
        _wait_msdos_ready_and_run_commands(
            no_nec_rom, DOS33D_DISPELLED_IMG, expected_ver_substr="3.30", use_gui=use_gui
        )
        _wait_msdos_ready_and_run_commands(
            blank_basic_rom, DOS33D_DISPELLED_IMG, expected_ver_substr="3.30", use_gui=use_gui
        )
        _wait_msdos_ready_and_run_commands(
            no_nec_rom, DOS50_SIP_IMG, expected_ver_substr="5.00", use_gui=use_gui
        )
        _wait_msdos_ready_and_run_commands(
            blank_basic_rom, DOS50_SIP_IMG, expected_ver_substr="5.00", use_gui=use_gui
        )

    print("PASS: All qb_dospatch and NEC-stripped ROM boot tests succeeded.")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run qb_dospatch verification suite.")
    parser.add_argument("--gui", action="store_true", help="Run via GUI IPC instead of Headless FFI")
    args = parser.parse_args(argv)
    run_all(use_gui=True if args.gui else None)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
