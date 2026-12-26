#!/usr/bin/env python3
"""Generate V98-format PC-9801 CG-ROM (`qb_font.rom`, 288,768 bytes / 0x46800).

Sources (clean-room, zero real ROM data):
  - ANK 8x8  (0x00000-0x007FF): Misaki Gothic 8x8 BDF + PC-98 extended 8x8
  - ANK 8x16 (0x00800-0x017FF): Shinonome 8x16 BDF + PC-98 extended 8x16
  - Kanji 16x16 (0x01800-0x467FF):
      * JIS X 0208 (Rows 0x21..0x74): Shinonome 16x16 BDF
      * PC-98 Row 0x09 (0x29): half-width ASCII mirror (left 8x16)
      * PC-98 Row 0x0A (0x2A): half-width Katakana mirror (left 8x16)
      * PC-98 Row 0x0B (0x2B): PC-98 half-width box-drawing & blocks
      * NEC Row 13 (0x2D): original 16x16 + Shinonome mirrors + Misaki 2x fallback
      * User Gaiji (0x56..0x57 / JIS 0x76..0x77): strictly zero-filled
      * NEC IBM-extended (0x58..0x5C / JIS 0x78..0x7C): CP932 -> Shinonome / Row13 / Misaki 2x
"""

from __future__ import annotations

import argparse
import sys
from dataclasses import dataclass
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from font.pc98_ext_glyphs import (  # noqa: E402
    ANK_8X8_EXT,
    ANK_8X16_EXT,
    NEC_ROW13_16X16,
    NEC_ROW13_JIS_MIRRORS,
    ROW_0B_HALF_BOX_8X16,
)

V98_FONT_SIZE = 0x46800  # 288,768 bytes

DEFAULT_MISAKI_BDF = (
    REPO_ROOT / "font" / "sources" / "misaki_bdf_2021-05-05" / "misaki_gothic.bdf"
)
DEFAULT_SHINONOME_8X16_BDF = (
    REPO_ROOT / "font" / "sources" / "shinonome16" / "shnm8x16.bdf"
)
DEFAULT_SHINONOME_16X16_BDF = (
    REPO_ROOT / "font" / "sources" / "shinonome16" / "shnmk16.bdf"
)
DEFAULT_OUTPUT = REPO_ROOT / "build" / "qb_font.rom"

# JIS X 0201 half-width katakana (0xA1..0xDF) -> full-width Unicode codepoints
# so 8x8 ANK uses Misaki's crisp 7x7-in-8x8 glyphs instead of narrow 4px glyphs.
_HKANA_TO_FULLWIDTH_UNICODE: list[int] = [
    0x3002, 0x300C, 0x300D, 0x3001, 0x30FB, 0x30F2, 0x30A1, 0x30A3,  # A1..A8
    0x30A5, 0x30A7, 0x30A9, 0x30E3, 0x30E5, 0x30E7, 0x30C3, 0x30FC,  # A9..B0
    0x30A2, 0x30A4, 0x30A6, 0x30A8, 0x30AA, 0x30AB, 0x30AD, 0x30AF,  # B1..B8
    0x30B1, 0x30B3, 0x30B5, 0x30B7, 0x30B9, 0x30BB, 0x30BD, 0x30BF,  # B9..C0
    0x30C1, 0x30C4, 0x30C6, 0x30C8, 0x30CA, 0x30CB, 0x30CC, 0x30CD,  # C1..C8
    0x30CE, 0x30CF, 0x30D2, 0x30D5, 0x30D8, 0x30DB, 0x30DE, 0x30DF,  # C9..D0
    0x30E0, 0x30E1, 0x30E2, 0x30E4, 0x30E6, 0x30E8, 0x30E9, 0x30EA,  # D1..D8
    0x30EB, 0x30EC, 0x30ED, 0x30EF, 0x30F3, 0x309B, 0x309C,          # D9..DF
]
assert len(_HKANA_TO_FULLWIDTH_UNICODE) == (0xDF - 0xA1 + 1)


@dataclass(frozen=True)
class BdfGlyph:
    encoding: int
    dwidth_x: int
    bbx: tuple[int, int, int, int]  # (bw, bh, xoff, yoff)
    rows: tuple[str, ...]


@dataclass(frozen=True)
class BdfFont:
    ascent: int
    descent: int
    glyphs: dict[int, BdfGlyph]


def load_bdf(path: Path) -> BdfFont:
    if not path.is_file():
        raise FileNotFoundError(f"BDF font file not found: {path}")
    ascent = 0
    descent = 0
    glyphs: dict[int, BdfGlyph] = {}

    cur_enc: int | None = None
    cur_dw = 0
    cur_bbx = (0, 0, 0, 0)
    cur_rows: list[str] = []
    in_bitmap = False

    with path.open("r", encoding="utf-8", errors="replace") as f:
        for raw in f:
            line = raw.strip()
            if not line:
                continue
            if line.startswith("FONT_ASCENT "):
                ascent = int(line.split()[1])
            elif line.startswith("FONT_DESCENT "):
                descent = int(line.split()[1])
            elif line.startswith("STARTCHAR "):
                cur_enc = None
                cur_dw = 0
                cur_bbx = (0, 0, 0, 0)
                cur_rows = []
                in_bitmap = False
            elif line.startswith("ENCODING "):
                cur_enc = int(line.split()[1])
            elif line.startswith("DWIDTH "):
                cur_dw = int(line.split()[1])
            elif line.startswith("BBX "):
                parts = line.split()
                cur_bbx = (int(parts[1]), int(parts[2]), int(parts[3]), int(parts[4]))
            elif line == "BITMAP":
                in_bitmap = True
            elif line == "ENDCHAR":
                if cur_enc is not None:
                    glyphs[cur_enc] = BdfGlyph(
                        encoding=cur_enc,
                        dwidth_x=cur_dw,
                        bbx=cur_bbx,
                        rows=tuple(cur_rows),
                    )
                cur_enc = None
                in_bitmap = False
            elif in_bitmap:
                cur_rows.append(line)

    return BdfFont(ascent=ascent, descent=descent, glyphs=glyphs)


def render_bdf_glyph(
    glyph: BdfGlyph,
    width: int,
    height: int,
    ascent: int,
    *,
    x_shift: int = 0,
    y_shift: int = 0,
) -> list[int]:
    """Render a BDF glyph into `height` integer bitmasks (MSB = leftmost pixel)."""
    bw, bh, xoff, yoff = glyph.bbx
    canvas = [0] * height
    top_row = ascent - (yoff + bh) + y_shift
    for r, hexstr in enumerate(glyph.rows):
        cy = top_row + r
        if not (0 <= cy < height):
            continue
        val = int(hexstr, 16)
        bits_w = len(hexstr) * 4
        for bx in range(bw):
            if (val >> (bits_w - 1 - bx)) & 1:
                cx = xoff + bx + x_shift
                if 0 <= cx < width:
                    canvas[cy] |= 1 << (width - 1 - cx)
    return canvas


def rows16_to_v98_halves(rows16: list[int]) -> tuple[bytes, bytes]:
    left = bytes((r >> 8) & 0xFF for r in rows16)
    right = bytes(r & 0xFF for r in rows16)
    return left, right


def upscale_8x8_to_16x16(rows8: list[int]) -> tuple[bytes, bytes]:
    """Clean 2x integer upscale from an 8x8 bitmap to V98 `(left_16B, right_16B)`."""
    left = bytearray(16)
    right = bytearray(16)
    for y in range(8):
        b = rows8[y] & 0xFF
        w16 = 0
        for x in range(8):
            if (b >> (7 - x)) & 1:
                w16 |= 0x3 << (14 - 2 * x)
        hi = (w16 >> 8) & 0xFF
        lo = w16 & 0xFF
        left[2 * y] = hi
        left[2 * y + 1] = hi
        right[2 * y] = lo
        right[2 * y + 1] = lo
    return bytes(left), bytes(right)


def v98_kanji_offset(jis_hi: int, jis_lo: int) -> int:
    """Compute byte offset in V98 `font.rom` for JIS `(jis_hi, jis_lo)`."""
    i = jis_hi - 0x20  # 0x01..0x5C
    j = jis_lo         # 0x20..0x7F
    if not (0x01 <= i <= 0x5C and 0x20 <= j <= 0x7F):
        raise ValueError(f"Out-of-range JIS code: ({jis_hi:#x}, {jis_lo:#x})")
    return 0x1800 + (0x60 * 32 * (i - 1)) + (32 * (j - 0x20))


def jis_to_sjis(jis_hi: int, jis_lo: int) -> bytes:
    s1 = ((jis_hi - 0x21) >> 1) + (0x81 if jis_hi < 0x5F else 0xC1)
    if jis_hi & 1:
        s2 = jis_lo + (0x1F if jis_lo < 0x60 else 0x20)
    else:
        s2 = jis_lo + 0x7E
    return bytes([s1, s2])


def build_v98_font_rom(
    misaki_bdf: Path,
    shnm8x16_bdf: Path,
    shnmk16_bdf: Path,
) -> tuple[bytes, dict[str, int]]:
    misaki = load_bdf(misaki_bdf)
    shnm8 = load_bdf(shnm8x16_bdf)
    shnm16 = load_bdf(shnmk16_bdf)

    rom = bytearray(V98_FONT_SIZE)
    stats: dict[str, int] = {
        "ank8_misaki": 0,
        "ank8_ext": 0,
        "ank16_shinonome": 0,
        "ank16_ext": 0,
        "kanji_shinonome": 0,
        "kanji_half_mirror": 0,
        "kanji_row11_box": 0,
        "kanji_row13_custom": 0,
        "kanji_row13_mirror": 0,
        "kanji_row13_misaki2x": 0,
        "kanji_ibm_shinonome": 0,
        "kanji_ibm_custom": 0,
        "kanji_ibm_misaki2x": 0,
    }

    # ------------------------------------------------------------------
    # 1. ANK 8x8 (0x00000 - 0x007FF)
    # ------------------------------------------------------------------
    for code in range(0x20, 0x7F):
        if code == 0x20:
            continue
        # Prefer Misaki's 8px-wide full-width ASCII forms (7x7 in 8x8 cell)
        if code == 0x5C:
            candidates = (0xFFE5, 0x00A5, 0x005C)  # ¥
        elif code == 0x7E:
            candidates = (0xFFE3, 0x203E, 0xFF5E, 0x007E)  # ‾
        else:
            candidates = (0xFF00 + (code - 0x20), code)
        for cp in candidates:
            g = misaki.glyphs.get(cp)
            if g is not None:
                x_shift = (8 - g.dwidth_x) // 2 if g.dwidth_x < 8 else 0
                rows = render_bdf_glyph(g, 8, 8, misaki.ascent, x_shift=x_shift)
                rom[code * 8 : code * 8 + 8] = bytes(rows)
                stats["ank8_misaki"] += 1
                break

    for idx, ucp in enumerate(_HKANA_TO_FULLWIDTH_UNICODE):
        code = 0xA1 + idx
        g = misaki.glyphs.get(ucp) or misaki.glyphs.get(0xFF61 + idx)
        if g is not None:
            x_shift = (8 - g.dwidth_x) // 2 if g.dwidth_x < 8 else 0
            rows = render_bdf_glyph(g, 8, 8, misaki.ascent, x_shift=x_shift)
            rom[code * 8 : code * 8 + 8] = bytes(rows)
            stats["ank8_misaki"] += 1

    for code, bmp8 in ANK_8X8_EXT.items():
        rom[code * 8 : code * 8 + 8] = bmp8
        stats["ank8_ext"] += 1

    # ------------------------------------------------------------------
    # 2. ANK 8x16 (0x00800 - 0x017FF)
    # ------------------------------------------------------------------
    for code in list(range(0x20, 0x7F)) + list(range(0xA1, 0xE0)):
        g = shnm8.glyphs.get(code)
        if g is not None:
            rows = render_bdf_glyph(g, 8, 16, shnm8.ascent)
            off = 0x0800 + code * 16
            rom[off : off + 16] = bytes(rows)
            stats["ank16_shinonome"] += 1

    for code, bmp16 in ANK_8X16_EXT.items():
        off = 0x0800 + code * 16
        rom[off : off + 16] = bmp16
        stats["ank16_ext"] += 1

    # ------------------------------------------------------------------
    # 3. Kanji 16x16: Shinonome JIS X 0208 (0x2121 .. 0x7426)
    # ------------------------------------------------------------------
    unicode_to_shinonome16: dict[int, tuple[bytes, bytes]] = {}
    jis_to_shinonome16: dict[int, tuple[bytes, bytes]] = {}

    for jis_code, g in shnm16.glyphs.items():
        jis_hi = (jis_code >> 8) & 0xFF
        jis_lo = jis_code & 0xFF
        if not (0x21 <= jis_hi <= 0x75 and 0x21 <= jis_lo <= 0x7E):
            continue
        rows16 = render_bdf_glyph(g, 16, 16, shnm16.ascent)
        left, right = rows16_to_v98_halves(rows16)
        off = v98_kanji_offset(jis_hi, jis_lo)
        rom[off : off + 16] = left
        rom[off + 16 : off + 32] = right
        jis_to_shinonome16[jis_code] = (left, right)
        stats["kanji_shinonome"] += 1

        try:
            ch = jis_to_sjis(jis_hi, jis_lo).decode("cp932")
            if len(ch) == 1 and ord(ch) not in unicode_to_shinonome16:
                unicode_to_shinonome16[ord(ch)] = (left, right)
        except UnicodeDecodeError:
            pass

    # ------------------------------------------------------------------
    # 4. PC-98 Half-Width Extended Rows 0x09..0x0B (JIS 0x29..0x2B)
    #    (stored in left 16 bytes; right 16 bytes remain 0)
    # ------------------------------------------------------------------
    for code in range(0x21, 0x7F):
        off = v98_kanji_offset(0x29, code)
        ank_off = 0x0800 + code * 16
        rom[off : off + 16] = rom[ank_off : ank_off + 16]
        stats["kanji_half_mirror"] += 1

    for idx in range(0xDF - 0xA1 + 1):
        jis_lo = 0x21 + idx
        off = v98_kanji_offset(0x2A, jis_lo)
        ank_off = 0x0800 + (0xA1 + idx) * 16
        rom[off : off + 16] = rom[ank_off : ank_off + 16]
        stats["kanji_half_mirror"] += 1

    for jis_lo, bmp16 in ROW_0B_HALF_BOX_8X16.items():
        off = v98_kanji_offset(0x2B, jis_lo)
        rom[off : off + 16] = bmp16
        stats["kanji_row11_box"] += 1

    # ------------------------------------------------------------------
    # 5. NEC Row 13 (JIS 0x2D / i=0x0D)
    # ------------------------------------------------------------------
    unicode_to_row13: dict[int, tuple[bytes, bytes]] = {}
    for jis_lo in range(0x21, 0x7F):
        jis_code = (0x2D << 8) | jis_lo
        try:
            ch = jis_to_sjis(0x2D, jis_lo).decode("cp932")
            ucp = ord(ch)
        except UnicodeDecodeError:
            ucp = None

        halves: tuple[bytes, bytes] | None = None
        if jis_code in NEC_ROW13_16X16:
            halves = NEC_ROW13_16X16[jis_code]
            stats["kanji_row13_custom"] += 1
        elif jis_code in NEC_ROW13_JIS_MIRRORS and NEC_ROW13_JIS_MIRRORS[jis_code] in jis_to_shinonome16:
            halves = jis_to_shinonome16[NEC_ROW13_JIS_MIRRORS[jis_code]]
            stats["kanji_row13_mirror"] += 1
        elif ucp is not None and ucp in misaki.glyphs:
            mg = misaki.glyphs[ucp]
            rows8 = render_bdf_glyph(mg, 8, 8, misaki.ascent)
            halves = upscale_8x8_to_16x16(rows8)
            stats["kanji_row13_misaki2x"] += 1

        if halves is not None:
            left, right = halves
            off = v98_kanji_offset(0x2D, jis_lo)
            rom[off : off + 16] = left
            rom[off + 16 : off + 32] = right
            if ucp is not None and ucp not in unicode_to_row13:
                unicode_to_row13[ucp] = halves

    # ------------------------------------------------------------------
    # 6. NEC IBM-Extended Rows 0x58..0x5C (JIS 0x78..0x7C)
    #    (Rows 0x56..0x57 / JIS 0x76..0x77 remain strictly zero for gaiji)
    # ------------------------------------------------------------------
    for jis_hi in range(0x78, 0x7D):
        for jis_lo in range(0x21, 0x7F):
            try:
                ch = jis_to_sjis(jis_hi, jis_lo).decode("cp932")
                ucp = ord(ch)
            except UnicodeDecodeError:
                continue

            halves = None
            if ucp in unicode_to_shinonome16:
                halves = unicode_to_shinonome16[ucp]
                stats["kanji_ibm_shinonome"] += 1
            elif ucp in unicode_to_row13:
                halves = unicode_to_row13[ucp]
                stats["kanji_ibm_custom"] += 1
            elif ucp in misaki.glyphs:
                mg = misaki.glyphs[ucp]
                rows8 = render_bdf_glyph(mg, 8, 8, misaki.ascent)
                halves = upscale_8x8_to_16x16(rows8)
                stats["kanji_ibm_misaki2x"] += 1

            if halves is not None:
                left, right = halves
                off = v98_kanji_offset(jis_hi, jis_lo)
                rom[off : off + 16] = left
                rom[off + 16 : off + 32] = right

    # Sanity check: Gaiji area (i=0x56..0x57 -> JIS 0x76..0x77) must be all zero
    gaiji_start = v98_kanji_offset(0x76, 0x20)
    gaiji_end = v98_kanji_offset(0x78, 0x20)
    assert all(b == 0 for b in rom[gaiji_start:gaiji_end]), "Gaiji region must be zero-filled!"
    assert len(rom) == V98_FONT_SIZE

    return bytes(rom), stats


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Generate V98-format qb_font.rom (288,768 bytes).")
    parser.add_argument("--misaki", type=Path, default=DEFAULT_MISAKI_BDF)
    parser.add_argument("--shnm8x16", type=Path, default=DEFAULT_SHINONOME_8X16_BDF)
    parser.add_argument("--shnmk16", type=Path, default=DEFAULT_SHINONOME_16X16_BDF)
    parser.add_argument("-o", "--output", type=Path, default=DEFAULT_OUTPUT)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    rom, stats = build_v98_font_rom(args.misaki, args.shnm8x16, args.shnmk16)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(rom)
    print(f"Generated {args.output} ({len(rom)} bytes / 0x{len(rom):05X})")
    for k, v in stats.items():
        print(f"  {k:<22s}: {v}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
