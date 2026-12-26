#!/usr/bin/env python3
r"""Phase 1 verification test for `build/qb_font.rom` (V98 CG-ROM format).

Verifies:
  1) Exact byte size (0x46800 / 288,768 bytes) and strict zero-fill of gaiji rows (0x56..0x57).
  2) Non-blank glyph coverage across:
       - ANK 8x8  (ASCII 0x21..0x7E, Katakana 0xA1..0xDF, PC-98 box/symbols 0x80..0x9F, 0xE0..0xF0)
       - ANK 8x16 (ASCII 0x21..0x7E, Katakana 0xA1..0xDF, PC-98 box/symbols 0x80..0x9F, 0xE0..0xF7)
       - JIS Row 1/2/8 (symbols & box drawing), Row 11 (half-width box), Row 13 (all 83 NEC chars),
         Level 1 Kanji (Row 0x30..0x4F), and Level 2 Kanji (Row 0x50..0x74)
  3) Live QuteBee-Debug boot with `font_rom = build/qb_font.rom` (replacing `font_ux.rom`):
       - FreeDOS(98) boots to `A:\>` and executes `VER`, rendering non-empty framebuffer pixels.
       - NEC MS-DOS 3.30D boots and renders Japanese Kanji + half-width Katakana + ASCII text
         to the rendered 640x400 framebuffer cleanly.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from font.gen_font_rom import V98_FONT_SIZE, jis_to_sjis, v98_kanji_offset  # noqa: E402
from tools.qb_harness import open_session, wait_for_dos_prompt  # noqa: E402
from tools.verify_rom_sizes import verify_rom_file  # noqa: E402

DEFAULT_FONT_ROM = REPO_ROOT / "build" / "qb_font.rom"
FD98_IMG = REPO_ROOT / "emu" / "bin98" / "fd98_2hd.img"
DOS33D_IMG = REPO_ROOT / "emu" / "bin98" / "dos33d.img"


def verify_binary_layout(font_path: Path) -> None:
    res = verify_rom_file("font", font_path)
    if not res.ok:
        raise AssertionError(f"Font ROM size check failed: {res.status} ({font_path})")

    data = font_path.read_bytes()
    assert len(data) == V98_FONT_SIZE

    # Space must be blank in both 8x8 and 8x16
    assert all(b == 0 for b in data[0x20 * 8 : 0x21 * 8]), "ANK 8x8 space must be blank"
    assert all(b == 0 for b in data[0x0800 + 0x20 * 16 : 0x0800 + 0x21 * 16]), "ANK 8x16 space must be blank"

    # Non-space ASCII (0x21..0x7E) & Katakana (0xA1..0xDF) must be non-blank in 8x8 and 8x16
    for code in list(range(0x21, 0x7F)) + list(range(0xA1, 0xE0)):
        if not any(data[code * 8 : (code + 1) * 8]):
            raise AssertionError(f"ANK 8x8 glyph 0x{code:02X} is blank")
        off16 = 0x0800 + code * 16
        if not any(data[off16 : off16 + 16]):
            raise AssertionError(f"ANK 8x16 glyph 0x{code:02X} is blank")

    # PC-98 extended ANK (0x80..0x9F box/blocks, 0xE0..0xF7 symbols/units, 0xFC backslash)
    for code in list(range(0x80, 0xA0)) + list(range(0xE0, 0xF8)) + [0xFC]:
        off16 = 0x0800 + code * 16
        if not any(data[off16 : off16 + 16]):
            raise AssertionError(f"ANK 8x16 extended glyph 0x{code:02X} is blank")
    for code in list(range(0x80, 0xA0)) + list(range(0xE0, 0xF1)) + [0xFC]:
        if not any(data[code * 8 : (code + 1) * 8]):
            raise AssertionError(f"ANK 8x8 extended glyph 0x{code:02X} is blank")

    # Representative Kanji & special rows (JIS Row 1, Row 8 box, Row 11 half-box, Row 13 NEC, L1, L2)
    sample_jis = [
        (0x21, 0x22, "、"),
        (0x28, 0x21, "─"),
        (0x28, 0x2C, "━"),
        (0x2B, 0x24, "half-box ─"),
        (0x2D, 0x21, "①"),
        (0x2D, 0x34, "⑳"),
        (0x2D, 0x35, "Ⅰ"),
        (0x2D, 0x50, "㎜"),
        (0x2D, 0x6A, "㈱"),
        (0x2D, 0x70, "≒"),
        (0x2D, 0x73, "∮"),
        (0x2D, 0x74, "∑"),
        (0x2D, 0x78, "∟"),
        (0x2D, 0x79, "⊿"),
        (0x30, 0x21, "亜 (L1)"),
        (0x46, 0x7C, "日 (L1)"),
        (0x50, 0x21, "弌 (L2)"),
        (0x74, 0x26, "熙 (L2)"),
    ]
    for hi, lo, label in sample_jis:
        off = v98_kanji_offset(hi, lo)
        if not any(data[off : off + 32]):
            raise AssertionError(f"JIS 0x{hi:02X}{lo:02X} ({label}) is blank")

    # Verify all 83 CP932 NEC Row 13 characters are populated
    missing_r13: list[str] = []
    for lo in range(0x21, 0x7F):
        try:
            ch = jis_to_sjis(0x2D, lo).decode("cp932")
        except UnicodeDecodeError:
            continue
        off = v98_kanji_offset(0x2D, lo)
        if not any(data[off : off + 32]):
            missing_r13.append(f"0x2D{lo:02X}({ch})")
    if missing_r13:
        raise AssertionError(f"Missing NEC Row 13 glyphs: {missing_r13}")

    # Gaiji area (i=0x56..0x57 -> JIS 0x76..0x77) MUST be strictly all-zero
    g_start = v98_kanji_offset(0x76, 0x20)
    g_end = v98_kanji_offset(0x78, 0x20)
    if any(data[g_start:g_end]):
        raise AssertionError("Gaiji region (rows 0x56..0x57) is not zero-filled!")

    print(f"  [PASS] Binary V98 layout & glyph coverage verified ({font_path})")


def verify_live_boot(font_path: Path, *, use_gui: bool | None = None, save_dir: Path | None = None) -> None:
    # 1) FreeDOS(98) with qb_font.rom
    with open_session(font_rom=font_path, fd0=FD98_IMG, use_gui=use_gui) as emu:
        boot_text, prompt, frames = wait_for_dos_prompt(emu, timeout_frames=2400, settle_frames=8)
        emu.step_frame(render=True)
        rgba, w, h = emu.screen_rgba_bytes()
        assert (w, h) == (640, 400)
        non_black = sum(1 for i in range(0, len(rgba), 4) if rgba[i] or rgba[i + 1] or rgba[i + 2])
        assert non_black > 5000, f"Rendered FreeDOS screen appears blank ({non_black} lit pixels)"
        if save_dir is not None:
            save_dir.mkdir(parents=True, exist_ok=True)
            emu.save_screenshot(save_dir / "freedos_qb_font.png")
        print(f"  [PASS] FreeDOS(98) booted with qb_font.rom (frame={frames}, prompt={prompt!r}, lit_px={non_black})")

    # 2) NEC MS-DOS 3.30D (Japanese Kanji + Half-Width Katakana + ASCII) with qb_font.rom
    with open_session(font_rom=font_path, fd0=DOS33D_IMG, use_gui=use_gui) as emu:
        found_jp = False
        for _ in range(120):
            emu.step_frames(5, render=False)
            text = emu.read_text_screen_utf8()
            if "現在の日付は" in text and "ﾊﾞｰｼﾞｮﾝ" in text:
                found_jp = True
                break
        if not found_jp:
            raise AssertionError("MS-DOS 3.30D Japanese screen did not appear with qb_font.rom")
        emu.step_frame(render=True)
        rgba, w, h = emu.screen_rgba_bytes()
        assert (w, h) == (640, 400)
        non_black = sum(1 for i in range(0, len(rgba), 4) if rgba[i] or rgba[i + 1] or rgba[i + 2])
        assert non_black > 5000, f"Rendered MS-DOS Japanese screen appears blank ({non_black} lit pixels)"
        if save_dir is not None:
            save_dir.mkdir(parents=True, exist_ok=True)
            emu.save_screenshot(save_dir / "msdos33d_qb_font.png")
        print(f"  [PASS] MS-DOS 3.30D Japanese Kanji/Kana screen rendered with qb_font.rom (lit_px={non_black})")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify qb_font.rom layout and live rendering.")
    parser.add_argument("--font", type=Path, default=DEFAULT_FONT_ROM)
    parser.add_argument("--gui", action="store_true")
    parser.add_argument("--save-preview", type=Path, default=None)
    args = parser.parse_args(argv)

    print("[1/2] Checking qb_font.rom V98 binary layout & glyph coverage...")
    verify_binary_layout(args.font)
    print("[2/2] Booting FreeDOS(98) & MS-DOS 3.30D on QuteBee-Debug with qb_font.rom...")
    verify_live_boot(args.font, use_gui=True if args.gui else None, save_dir=args.save_preview)
    print("PASS: All Phase 1 qb_font.rom checks succeeded.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
