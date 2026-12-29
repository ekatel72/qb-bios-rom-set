#!/usr/bin/env python3
"""Non-destructive NEC PC-98 MS-DOS & N88-BASIC(86) machine-check bypass patcher.

Reads a user-owned PC-98 floppy/hard-disk image OR a standalone binary file
(`IO.SYS`, `N88BASIC.EXE`, `BASICC.COM`, `N88BASIC.LIB`), copies it to a
separate output file (never modifying the source in place), verifies known NEC
ROM machine-check patterns, and patches the exact bytes in-place (preserving
FAT cluster allocation, directory entries, attributes, and updating embedded
self-checksums where present).

Supported inputs:
  - Raw FDD images (`.img`: 2HD 1.25MB, 2DD 640KB, 2HD 1.44MB)
  - Anex86 FDD images (`.fdi`: 4096-byte header + raw sectors)
  - Raw SASI / IDE HDD images (`.img`)
  - HDD containers: `.hdi` (Anex86), `.nhd` (T98-Next), `.thd` (T98), `.vhd` (Virtual98)
  - Standalone binaries: `.exe`, `.com`, `.lib`, `.sys`

Supported targets & patterns:
  - `IO.SYS` (NEC MS-DOS 3.10–3.30C, 3.30D, 5.00A, 5.00A-H)
  - `N88BASIC.EXE` (MS-DOS N88-BASIC(86), incl. dual check routines + 16-bit self-checksums)
  - `BASICC.COM` (MS-DOS N88-BASIC(86) compiler)
  - `N88BASIC.LIB` (MS-DOS N88-BASIC(86) runtime library)

Exit codes:
  0: Successfully patched (or `--check` found patchable target(s))
  1: Error (invalid args, unsupported input, no target file, or no matching pattern)
  2: Already patched (no changes written)
"""

from __future__ import annotations

import argparse
import os
import shutil
import struct
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO, Optional

SASI_SECTOR_SIZE = 256
IDE_SECTOR_SIZE = 512

SASI_SPECS = [
    (0, "SASI 5MB", 33, 4, 153),
    (1, "SASI 10MB", 33, 4, 310),
    (2, "SASI 15MB", 33, 6, 310),
    (3, "SASI 20MB", 33, 8, 310),
    (4, "SASI 20MB (4H)", 33, 4, 615),
    (5, "SASI 30MB", 33, 6, 615),
    (6, "SASI 40MB (SASI Max)", 33, 8, 615),
]

IDE_RAW_SPECS = [
    ("IDE 64MB", 256, 16, 32),
    ("IDE 128MB", 512, 16, 32),
    ("IDE 256MB", 1024, 16, 32),
    ("IDE 512MB", 2048, 16, 32),
    ("IDE 1GB", 4096, 16, 32),
]

IDE_FALLBACK_HS = [(16, 32), (16, 63), (8, 32), (8, 17), (16, 17), (8, 33)]

FLOPPY_SIZES = {
    77 * 2 * 8 * 1024: "2HD 1.25MB (PC-98 Standard)",
    80 * 2 * 8 * 512: "2DD 640KB",
    80 * 2 * 18 * 512: "2HD 1.44MB",
}

NHD_SIG = b"T98HDDIMAGE.R0\x00"
VHD_SIG = b"VHD1."
THD_HEADER_SIZE = 0x100
FDI_DEFAULT_HEADER_SIZE = 0x1000
HDD_MAX_BYTES = 2 * 1024 * 1024 * 1024
DIR_ENTRY_SIZE = 32

STANDALONE_SUFFIXES = frozenset({".exe", ".com", ".lib", ".sys"})

TARGET_FILES83: dict[bytes, str] = {
    b"IO      SYS": "IO.SYS",
    b"N88BASICEXE": "N88BASIC.EXE",
    b"BASICC  COM": "BASICC.COM",
    b"N88BASICLIB": "N88BASIC.LIB",
}


@dataclass(frozen=True)
class VolumeFile:
    rel_path: str
    first_cluster: int
    size: int


class PatchError(Exception):
    """Fatal error during container parsing, FAT lookup, or pattern matching."""


class AlreadyPatchedError(Exception):
    """Raised when IO.SYS already has a known NEC machine-check bypass applied."""


@dataclass(frozen=True)
class Container:
    label: str
    body_offset: int
    sector_size: int
    surfaces: int = 0
    sectors: int = 0
    cylinders: int = 0
    is_floppy: bool = False

    @property
    def cylinder_bytes(self) -> int:
        return self.surfaces * self.sectors * self.sector_size


def detect_container(file_len: int, head: bytes, suffix: str) -> Container:
    suf = suffix.lower()

    # Anex86 FDI floppy container (typically 4096-byte header)
    if suf == ".fdi" and len(head) >= 32:
        dummy, _fdd_type, hs, fdd_size, ssz, sec, sur, cyl = struct.unpack_from("<8I", head, 0)
        if (
            dummy == 0
            and hs >= 32
            and hs + fdd_size <= file_len
            and ssz in (256, 512, 1024)
            and 0 < sec < 256
            and sur in (1, 2)
            and 0 < cyl <= 100
        ):
            return Container("FDI (Anex86 FDD)", hs, ssz, sur, sec, cyl, is_floppy=True)

    # NHD (T98-Next HDD)
    if head[:15] == NHD_SIG and len(head) >= 0x11E:
        hs, cyl = struct.unpack_from("<II", head, 0x110)
        sur, sec, ssz = struct.unpack_from("<HHH", head, 0x118)
        return Container("NHD (T98-Next)", hs, ssz, sur, sec, cyl)

    # VHD (Virtual98 HDD)
    if head[:5] == VHD_SIG and len(head) >= 0xDC:
        ssz = struct.unpack_from("<H", head, 0x8E)[0]
        sec, sur = head[0x90], head[0x91]
        cyl = struct.unpack_from("<H", head, 0x92)[0]
        return Container("VHD (Virtual98)", 0xDC, ssz, sur, sec, cyl)

    # HDI (Anex86 HDD)
    if len(head) >= 32 and suf != ".fdi":
        hs = struct.unpack_from("<I", head, 8)[0]
        ssz, sec, sur, cyl = struct.unpack_from("<IIII", head, 16)
        if (
            32 <= hs <= file_len
            and ssz in (SASI_SECTOR_SIZE, IDE_SECTOR_SIZE)
            and 0 < sec < 256
            and 0 < sur <= 16
            and 0 < cyl <= 0xFFFF
            and hs + cyl * sur * sec * ssz <= file_len
        ):
            return Container("HDI (Anex86)", hs, ssz, sur, sec, cyl)

    # THD (T98 HDD)
    if file_len > THD_HEADER_SIZE and len(head) >= 2:
        cyl = struct.unpack_from("<H", head, 0)[0]
        if cyl > 0 and THD_HEADER_SIZE + cyl * 8 * 33 * SASI_SECTOR_SIZE == file_len:
            return Container("THD (T98)", THD_HEADER_SIZE, SASI_SECTOR_SIZE, 8, 33, cyl)

    # Raw FDD
    if file_len in FLOPPY_SIZES:
        return Container(f"RAW FDD ({FLOPPY_SIZES[file_len]})", 0, IDE_SECTOR_SIZE, 2, 8, 0, is_floppy=True)
    if file_len < 4 * 1024 * 1024 and file_len % 128 == 0:
        return Container("RAW FDD", 0, IDE_SECTOR_SIZE, 0, 0, 0, is_floppy=True)

    # Raw SASI HDD
    for _mt, label, sec, sur, cyl in SASI_SPECS:
        if file_len == sec * sur * cyl * SASI_SECTOR_SIZE:
            return Container(f"RAW {label}", 0, SASI_SECTOR_SIZE, sur, sec, cyl)

    # Raw IDE HDD
    if 0 < file_len <= HDD_MAX_BYTES and file_len % IDE_SECTOR_SIZE == 0:
        total_sectors = file_len // IDE_SECTOR_SIZE
        for label, cyl, sur, sec in IDE_RAW_SPECS:
            if total_sectors == cyl * sur * sec:
                return Container(f"RAW {label}", 0, IDE_SECTOR_SIZE, sur, sec, cyl)
        if total_sectors * IDE_SECTOR_SIZE > 40 * 1024 * 1024:
            for sur, sec in IDE_FALLBACK_HS:
                if total_sectors % (sur * sec) == 0:
                    cyl = total_sectors // (sur * sec)
                    if 1 <= cyl <= 0xFFFF:
                        return Container("RAW IDE HDD", 0, IDE_SECTOR_SIZE, sur, sec, cyl)

    raise PatchError(f"Unsupported disk image format (size={file_len} bytes, suffix={suffix!r})")


@dataclass
class FatVolume:
    f: BinaryIO
    base: int
    bytes_per_sector: int
    sectors_per_cluster: int
    reserved_sectors: int
    fat_count: int
    root_entries: int
    total_sectors: int
    sectors_per_fat: int
    fat_type: str
    cluster_count: int
    data_start_sector: int
    fat_bytes: bytes

    @classmethod
    def try_parse(cls, f: BinaryIO, base: int, file_len: int) -> Optional[FatVolume]:
        if base < 0 or base + 512 > file_len:
            return None
        f.seek(base)
        boot = f.read(512)
        if len(boot) < 64:
            return None
        bps = struct.unpack_from("<H", boot, 0x0B)[0]
        spc = boot[0x0D]
        res = struct.unpack_from("<H", boot, 0x0E)[0]
        fats = boot[0x10]
        root_ent = struct.unpack_from("<H", boot, 0x11)[0]
        tot16 = struct.unpack_from("<H", boot, 0x13)[0]
        media = boot[0x15]
        spf = struct.unpack_from("<H", boot, 0x16)[0]
        tot32 = struct.unpack_from("<I", boot, 0x20)[0]

        if bps not in (256, 512, 1024, 2048):
            return None
        if spc == 0 or (spc & (spc - 1)) != 0:
            return None
        if res == 0 or fats not in (1, 2) or root_ent == 0 or spf == 0:
            return None
        if media < 0xE0:
            return None

        total_sectors = tot16 if tot16 != 0 else tot32
        root_sectors = (root_ent * DIR_ENTRY_SIZE + bps - 1) // bps
        data_start = res + fats * spf + root_sectors
        if total_sectors <= data_start:
            return None
        if base + total_sectors * bps > file_len:
            return None

        data_sectors = total_sectors - data_start
        cluster_count = data_sectors // spc
        if cluster_count < 2 or cluster_count >= 0xFFF5:
            return None
        fat_type = "FAT12" if cluster_count < 4085 else "FAT16"

        f.seek(base + res * bps)
        fat_bytes = f.read(spf * bps)
        if len(fat_bytes) != spf * bps:
            return None

        return cls(
            f=f,
            base=base,
            bytes_per_sector=bps,
            sectors_per_cluster=spc,
            reserved_sectors=res,
            fat_count=fats,
            root_entries=root_ent,
            total_sectors=total_sectors,
            sectors_per_fat=spf,
            fat_type=fat_type,
            cluster_count=cluster_count,
            data_start_sector=data_start,
            fat_bytes=fat_bytes,
        )

    @property
    def cluster_size(self) -> int:
        return self.sectors_per_cluster * self.bytes_per_sector

    def cluster_offset(self, cluster: int) -> int:
        return self.base + (self.data_start_sector + (cluster - 2) * self.sectors_per_cluster) * self.bytes_per_sector

    def fat_next(self, cluster: int) -> int:
        if self.fat_type == "FAT12":
            off = cluster + (cluster // 2)
            word = struct.unpack_from("<H", self.fat_bytes, off)[0]
            return (word >> 4) if (cluster & 1) else (word & 0x0FFF)
        return struct.unpack_from("<H", self.fat_bytes, cluster * 2)[0]

    def is_eof(self, val: int) -> bool:
        return val >= (0xFF8 if self.fat_type == "FAT12" else 0xFFF8)

    def cluster_chain(self, first_cluster: int) -> list[int]:
        chain: list[int] = []
        seen: set[int] = set()
        c = first_cluster
        while 2 <= c < 2 + self.cluster_count:
            if c in seen:
                raise PatchError(f"FAT cluster loop detected at cluster {c}")
            seen.add(c)
            chain.append(c)
            nxt = self.fat_next(c)
            if self.is_eof(nxt):
                break
            c = nxt
        return chain

    def find_root_file(self, name83: bytes) -> Optional[tuple[int, int]]:
        """Find exact 11-byte 8.3 filename in root dir; returns `(first_cluster, size)`."""
        root_off = self.base + (self.reserved_sectors + self.fat_count * self.sectors_per_fat) * self.bytes_per_sector
        self.f.seek(root_off)
        raw = self.f.read(self.root_entries * DIR_ENTRY_SIZE)
        for idx in range(self.root_entries):
            ent = raw[idx * DIR_ENTRY_SIZE : (idx + 1) * DIR_ENTRY_SIZE]
            if not ent or ent[0] == 0x00:
                break
            if ent[0] == 0xE5 or ent[11] == 0x0F or (ent[11] & 0x18):
                continue
            if ent[0:11].upper() == name83:
                first_cluster = struct.unpack_from("<H", ent, 26)[0]
                size = struct.unpack_from("<I", ent, 28)[0]
                return first_cluster, size
        return None

    def find_target_files(
        self,
        targets: dict[bytes, str] = TARGET_FILES83,
        *,
        max_depth: int = 8,
    ) -> list[VolumeFile]:
        """Find matching 8.3 target files across root directory and subdirectories."""
        found: list[VolumeFile] = []
        visited_dir_clusters: set[int] = set()

        def _scan_dir_bytes(raw: bytes, prefix: str, depth: int) -> None:
            subdirs: list[tuple[str, int]] = []
            for off in range(0, len(raw) - DIR_ENTRY_SIZE + 1, DIR_ENTRY_SIZE):
                ent = raw[off : off + DIR_ENTRY_SIZE]
                if ent[0] == 0x00:
                    break
                if ent[0] == 0xE5 or ent[11] == 0x0F:
                    continue
                attr = ent[11]
                if attr & 0x08:  # Volume label
                    continue
                name83 = ent[0:11].upper()
                first_cluster = struct.unpack_from("<H", ent, 26)[0]
                size = struct.unpack_from("<I", ent, 28)[0]
                if attr & 0x10:  # Subdirectory
                    if depth >= max_depth or first_cluster < 2 or first_cluster in visited_dir_clusters:
                        continue
                    dname = ent[0:8].decode("ascii", errors="ignore").rstrip()
                    dext = ent[8:11].decode("ascii", errors="ignore").rstrip()
                    if dname in ("", ".", ".."):
                        continue
                    full_dir = f"{dname}.{dext}" if dext else dname
                    subdirs.append((f"{prefix}{full_dir}\\", first_cluster))
                elif name83 in targets and size > 0 and first_cluster >= 2:
                    found.append(VolumeFile(f"{prefix}{targets[name83]}", first_cluster, size))

            for sub_prefix, sub_cluster in subdirs:
                visited_dir_clusters.add(sub_cluster)
                try:
                    chain = self.cluster_chain(sub_cluster)
                except PatchError:
                    continue
                chunks: list[bytes] = []
                for c in chain:
                    self.f.seek(self.cluster_offset(c))
                    chunks.append(self.f.read(self.cluster_size))
                _scan_dir_bytes(b"".join(chunks), sub_prefix, depth + 1)

        root_off = self.base + (self.reserved_sectors + self.fat_count * self.sectors_per_fat) * self.bytes_per_sector
        self.f.seek(root_off)
        root_raw = self.f.read(self.root_entries * DIR_ENTRY_SIZE)
        _scan_dir_bytes(root_raw, "", 0)
        return found

    def read_file(self, first_cluster: int, size: int) -> tuple[bytes, list[int]]:
        chain = self.cluster_chain(first_cluster)
        csz = self.cluster_size
        chunks: list[bytes] = []
        remaining = size
        for c in chain:
            self.f.seek(self.cluster_offset(c))
            take = min(csz, remaining)
            chunks.append(self.f.read(take))
            remaining -= take
            if remaining <= 0:
                break
        data = b"".join(chunks)
        if len(data) != size:
            raise PatchError(f"Short read for file: got {len(data)} bytes, expected {size}")
        return data, chain

    def write_file_patch(self, chain: list[int], file_offset: int, patch_bytes: bytes) -> list[tuple[int, int]]:
        """Write `patch_bytes` at `file_offset` within `chain`, returning `[(img_offset, length), ...]`."""
        csz = self.cluster_size
        written: list[tuple[int, int]] = []
        pos = 0
        while pos < len(patch_bytes):
            cur = file_offset + pos
            c_idx = cur // csz
            within = cur % csz
            if c_idx >= len(chain):
                raise PatchError(f"Patch offset 0x{cur:X} exceeds cluster chain length")
            take = min(len(patch_bytes) - pos, csz - within)
            img_off = self.cluster_offset(chain[c_idx]) + within
            self.f.seek(img_off)
            self.f.write(patch_bytes[pos : pos + take])
            written.append((img_off, take))
            pos += take
        return written


def find_fat_volumes(f: BinaryIO, cont: Container, file_len: int) -> list[FatVolume]:
    volumes: list[FatVolume] = []
    seen: set[int] = set()

    def _try(off: int) -> None:
        if off in seen:
            return
        v = FatVolume.try_parse(f, off, file_len)
        if v is not None:
            seen.add(off)
            volumes.append(v)

    _try(cont.body_offset)
    if cont.is_floppy:
        return volumes

    # PC-98 partition table in physical sector 1 (16 entries x 32 bytes)
    part_off = cont.body_offset + cont.sector_size
    if part_off + 512 <= file_len:
        f.seek(part_off)
        ptab = f.read(512)
        for i in range(16):
            ent = ptab[i * 32 : (i + 1) * 32]
            mid, sid = ent[0], ent[1]
            if mid == 0 and sid == 0:
                continue
            sct = ent[8]
            head = ent[9]
            cyl = struct.unpack_from("<H", ent, 10)[0]
            if cont.sectors:
                lba = (cyl * cont.surfaces + head) * cont.sectors + max(sct, 1) - 1
                if lba > 0:
                    _try(cont.body_offset + lba * cont.sector_size)

    if cont.cylinders and cont.cylinder_bytes:
        for cyl in range(cont.cylinders):
            off = cont.body_offset + cyl * cont.cylinder_bytes
            if off < file_len:
                _try(off)

    volumes.sort(key=lambda v: v.base)
    return volumes


# ---------------------------------------------------------------------------
# NEC PC-98 MS-DOS IO.SYS machine-check pattern matcher
# ---------------------------------------------------------------------------
# Verified directly via QuteBee-Debug watchpoint trace + NDISASM on NEC MS-DOS
# 3.3D and 5.00A IO.SYS:
#
#   +0x00 (11B): 06 1E 50 53 51 52 56 57 55 9C FC   push es..pushf; cld
#   +0x0B  (2B): 0E 1F                              push cs; pop ds   <-- patch to EB 4D (jmp +0x4D -> +0x5A)
#   +0x0D (19B): B8 20 F5 8E C0 90 BE ?? ?? BF 8E 01 B9 27 00 F3 A6 75 4E
#   +0x20 (19B): B8 80 FD 8E C0 90 BE ?? ?? BF C0 17 B9 10 00 F3 A6 74 27
#   +0x33 (32B): B8 00 E8 8E C0 90 BE ?? ?? BF E2 0D B9 25 00 51 F3 A6 59 74 12
#                BE ?? ?? 90 BF D8 0D F3 A6 74 07
#   +0x53  (7B): 90 90 90 90 EB ?? 90               (unpatched fail jmp; SIP patches EB ?? -> 90 90)
#   +0x5A (10B): 9D 5D 5F 5E 5A 59 5B 58 1F 07      popf; pop bp..pop es

@dataclass(frozen=True)
class SelfChecksumSpec:
    """Optional trailing 16-bit byte-sum self-checksum routine attached to a check block."""

    rel_offset: int
    template: tuple[Optional[int], ...]
    si_imm_rel: int       # offset (from routine start) of u16 start address immediate (`mov si, imm16`)
    cx_imm_rel: int       # offset (from routine start) of u16 end address immediate (`mov cx, imm16`)
    chk_addr_rel: int     # offset (from routine start) of u16 stored-checksum address (`cmp [imm16], bx`)
    stored_rel: int       # offset (from routine start) of stored u16 checksum word


@dataclass(frozen=True)
class PatternRule:
    name: str
    description: str
    template: tuple[Optional[int], ...]
    patch_rel_offset: int
    expected_unpatched: bytes
    patch_bytes: bytes
    already_patched_checks: tuple[tuple[int, bytes, str], ...]
    unpatched_fail_checks: tuple[tuple[int, bytes], ...] = ()
    anchor_len: int = 10
    self_checksum: Optional[SelfChecksumSpec] = None


def _parse_pattern(spec: str) -> tuple[Optional[int], ...]:
    out: list[Optional[int]] = []
    for tok in spec.split():
        out.append(None if tok == "??" else int(tok, 16))
    return tuple(out)


def _match_template(data: bytes, pos: int, tpl: tuple[Optional[int], ...]) -> bool:
    if pos < 0 or pos + len(tpl) > len(data):
        return False
    return all(tpl[i] is None or data[pos + i] == tpl[i] for i in range(len(tpl)))


N88BASIC_SELF_CHECKSUM = SelfChecksumSpec(
    rel_offset=0xCA,
    template=_parse_pattern(
        # +0xCA: push ax; push bx; push cx; push ds; xor bx,bx; xor ax,ax; push cs; pop ds
        "50 53 51 1E 33 DB 33 C0 0E 1F "
        # +0xD4: mov si, start; mov cx, end; sub cx, si; lodsb; add bx, ax; loop -5
        "BE ?? ?? B9 ?? ?? 2B CE AC 03 D8 E2 FB "
        # +0xE1: cmp [chk_addr], bx; jz +3; jmp fail; pop ds; pop cx; pop bx; pop ax; ret
        "39 1E ?? ?? 74 03 E9 67 FF 1F 59 5B 58 C3"
    ),
    si_imm_rel=0xD5,
    cx_imm_rel=0xD8,
    chk_addr_rel=0xE3,
    stored_rel=0xEF,
)


NEC_CHECK_RULES: tuple[PatternRule, ...] = (
    PatternRule(
        name="nec-msdos-33d-500a-rom-check",
        description=(
            "NEC MS-DOS 3.3D / 5.00A / 5.00A-H IO.SYS ROM check "
            "(F520:018E + FD80:17C0 + E800:0DE2/0DD8 -> bypass to epilogue)"
        ),
        template=_parse_pattern(
            # +0x00 prologue
            "06 1E 50 53 51 52 56 57 55 9C FC "
            # +0x0B patch site (0E 1F unpatched / EB 4D bypassed)
            "?? ?? "
            # +0x0D Check 1: F520:018E (0x27 bytes)
            "B8 20 F5 8E C0 90 BE ?? ?? BF 8E 01 B9 27 00 F3 A6 75 4E "
            # +0x20 Check 2: FD80:17C0 (0x10 bytes)
            "B8 80 FD 8E C0 90 BE ?? ?? BF C0 17 B9 10 00 F3 A6 74 27 "
            # +0x33 Check 3 & 4: E800:0DE2 & E800:0DD8 (0x25 bytes)
            "B8 00 E8 8E C0 90 BE ?? ?? BF E2 0D B9 25 00 51 F3 A6 59 74 12 "
            "BE ?? ?? 90 BF D8 0D F3 A6 74 07 "
            # +0x53 fail jump slot:
            #   3.3D / 5.00A   : 90 90 90 90 EB ?? 90
            #   5.00A-H        : 90 90 90 90 90 EB ??
            #   SIP patched    : 90 90 90 90 90 90 90
            "90 90 90 90 ?? ?? ?? "
            # +0x5A epilogue
            "9D 5D 5F 5E 5A 59 5B 58 1F 07"
        ),
        patch_rel_offset=0x0B,
        expected_unpatched=bytes([0x0E, 0x1F]),
        patch_bytes=bytes([0xEB, 0x4D]),
        already_patched_checks=(
            (0x0B, bytes([0xEB, 0x4D]), "prologue jump bypass (EB 4D)"),
            (0x57, bytes([0x90, 0x90, 0x90]), "SIP fail-jump NOP bypass (90 90 90)"),
        ),
        unpatched_fail_checks=(
            (0x57, bytes([0xEB])),  # 3.3D / 5.00A: 90*4 + EB xx + 90
            (0x58, bytes([0xEB])),  # 5.00A-H:      90*5 + EB xx
        ),
        anchor_len=11,
    ),
    PatternRule(
        name="nec-msdos-310-330c-rom-check",
        description=(
            "NEC MS-DOS 3.10 / 3.30A-C IO.SYS ROM check "
            "(mov ax,cs; mov ds,ax variant -> bypass to epilogue)"
        ),
        template=_parse_pattern(
            # +0x00 prologue
            "06 1E 50 53 51 52 56 57 55 9C FC "
            # +0x0B patch site (8C C8 8E D8 unpatched / EB 49 90 90 bypassed)
            "?? ?? ?? ?? "
            # +0x0F Check 1: F520:018E (0x27 bytes)
            "BE ?? ?? B8 20 F5 8E C0 BF 8E 01 B9 27 00 F3 A6 75 49 "
            # +0x21 Check 2: FD80:17C0 (0x10 bytes)
            "B8 80 FD 8E C0 BE ?? ?? BF C0 17 B9 10 00 F3 A6 74 23 "
            # +0x33 Check 3 & 4: E800:0DE2 & E800:0DD8 (0x25 bytes)
            "B8 00 E8 8E C0 BE ?? ?? BF E2 0D B9 25 00 51 56 F3 A6 5E 59 74 0D "
            "FC BF D8 0D F3 A6 74 05 "
            # +0x51 fail dispatch (B8 ?? ?? 50 C3 unpatched / 90*5 if NOP-bypassed)
            "?? ?? ?? ?? ?? "
            # +0x56 epilogue
            "9D 5D 5F 5E 5A 59 5B 58 1F 07"
        ),
        patch_rel_offset=0x0B,
        expected_unpatched=bytes([0x8C, 0xC8, 0x8E, 0xD8]),
        patch_bytes=bytes([0xEB, 0x49, 0x90, 0x90]),
        already_patched_checks=(
            (0x0B, bytes([0xEB, 0x49]), "prologue jump bypass (EB 49)"),
            (0x51, bytes([0x90, 0x90, 0x90, 0x90, 0x90]), "fail-return NOP bypass (90*5)"),
        ),
        unpatched_fail_checks=(
            (0x51, bytes([0xB8])),  # mov ax, fail_addr; push ax; ret
        ),
        anchor_len=11,
    ),
    PatternRule(
        name="nec-n88basic-rom-check",
        description=(
            "MS-DOS N88-BASIC(86) (N88BASIC.EXE / N88BASIC.LIB) obfuscated ROM check "
            "(fail-block bypass 1E 07 -> EB 20 + 16-bit self-checksum update)"
        ),
        template=_parse_pattern(
            # +0x00 prologue: push ax..es; push cs; pop ds; cld
            "50 51 56 57 55 1E 06 0E 1F FC "
            # +0x0A..+0x1B Check 1 setup + call (obfuscated F520:018E)
            "?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? "
            # +0x1C jnz hi-res check
            "75 5D "
            # +0x1E..+0x2F Check 2 setup + call (obfuscated FD80:17C0)
            "?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? "
            # +0x30 jz epilogue
            "74 41 "
            # +0x32..+0x43 Check 3 setup + call (obfuscated E800:0DE2)
            "?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? "
            # +0x44 jz epilogue
            "74 2D "
            # +0x46..+0x4E Check 4 setup + call (obfuscated E800:0DD8)
            "?? ?? ?? ?? ?? ?? ?? ?? ?? "
            # +0x4F jz epilogue
            "74 22 "
            # +0x51 fail-block entry: 1E 07 (push ds; pop es) -> EB 20 (jmp +0x73)
            "?? ?? "
            # +0x53..+0x58 mov di/si imm16 pair
            "?? ?? ?? ?? ?? ?? "
            # +0x59 mov cx, 0x000F; rep movsb; mov si, imm16
            "B9 0F 00 F3 A4 BE ?? ?? "
            # +0x61 fail loop: out 37h,6; out 37h,0Bh; call far [..]; repe cmpsb; jnz -8
            "B0 06 E6 37 50 B0 0B E6 37 58 FF 1E ?? ?? F3 A6 75 F8 "
            # +0x73 epilogue: pop es..pop ax; ret
            "07 1F 5D 5F 5E 59 58 C3"
        ),
        patch_rel_offset=0x51,
        expected_unpatched=bytes([0x1E, 0x07]),
        patch_bytes=bytes([0xEB, 0x20]),
        already_patched_checks=(
            (0x51, bytes([0xEB, 0x20]), "fail-block jump bypass (EB 20)"),
        ),
        anchor_len=10,
        self_checksum=N88BASIC_SELF_CHECKSUM,
    ),
    PatternRule(
        name="nec-basicc-rom-check",
        description=(
            "MS-DOS N88-BASIC(86) Compiler (BASICC.COM) obfuscated ROM check "
            "(fail-block bypass 1E EB -> EB 28)"
        ),
        template=_parse_pattern(
            # +0x00 prologue: push ax..es; push cs; pop ds; cld
            "50 51 56 57 55 1E 06 0E 1F FC "
            # +0x0A..+0x1B Check 1 setup + call
            "?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? "
            # +0x1C jnz hi-res check
            "75 77 "
            # +0x1E..+0x35 Check 2 setup + call (with EB 00 anti-trace jumps)
            "?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? "
            # +0x36 jz epilogue
            "74 55 "
            # +0x38..+0x4F Check 3 setup + call
            "?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? "
            # +0x50 jz epilogue
            "74 3B "
            # +0x52..+0x60 Check 4 setup + call
            "?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? ?? "
            # +0x61 jz epilogue
            "74 2A "
            # +0x63 fail-block entry: 1E EB (push ds; jmp $+2) -> EB 28 (jmp +0x8D)
            "?? ?? "
            # +0x65..+0x6E 00 07 EB 00 BE ?? ?? BF ?? ??
            "?? ?? ?? ?? ?? ?? ?? ?? ?? ?? "
            # +0x6F mov cx, 0x000F; rep movsb; mov si, imm16
            "B9 0F 00 F3 A4 BE ?? ?? "
            # +0x77 fail loop with EB 00 spacers
            "B0 06 E6 37 EB 00 50 B0 0B E6 37 58 EB 00 FF 1E ?? ?? F3 A6 75 F8 "
            # +0x8D epilogue: pop es..pop ax; ret
            "07 1F 5D 5F 5E 59 58 C3"
        ),
        patch_rel_offset=0x63,
        expected_unpatched=bytes([0x1E, 0xEB]),
        patch_bytes=bytes([0xEB, 0x28]),
        already_patched_checks=(
            (0x63, bytes([0xEB, 0x28]), "fail-block jump bypass (EB 28)"),
        ),
        anchor_len=10,
    ),
)


@dataclass(frozen=True)
class PatchMatch:
    rule: PatternRule
    routine_offset: int
    patch_offset: int
    status: str  # "unpatched" | "already_patched"
    detail: str
    target_name: str = ""
    extra_writes: tuple[tuple[int, bytes, bytes], ...] = ()  # (offset, expected, replacement)

    def all_writes(self) -> tuple[tuple[int, bytes, bytes], ...]:
        return (
            (self.patch_offset, self.rule.expected_unpatched, self.rule.patch_bytes),
        ) + self.extra_writes


def _compute_checksum_write(
    data: bytes,
    pos: int,
    rule: PatternRule,
    *,
    is_already_patched: bool,
) -> tuple[Optional[tuple[int, bytes, bytes]], str]:
    """Verify trailing self-checksum (if present) and compute updated word if patching."""
    cs = rule.self_checksum
    if cs is None:
        return None, ""
    if not _match_template(data, pos + cs.rel_offset, cs.template):
        return None, ""
    stored_off = pos + cs.stored_rel
    if stored_off + 2 > len(data):
        return None, ""

    si_val = struct.unpack_from("<H", data, pos + cs.si_imm_rel)[0]
    cx_end = struct.unpack_from("<H", data, pos + cs.cx_imm_rel)[0]
    chk_addr = struct.unpack_from("<H", data, pos + cs.chk_addr_rel)[0]
    stored_bytes = data[stored_off : stored_off + 2]
    stored_sum = struct.unpack("<H", stored_bytes)[0]

    region_len = (cx_end - si_val) & 0xFFFF
    region_start = stored_off - ((chk_addr - si_val) & 0xFFFF)
    if region_start < 0 or region_start + region_len > len(data):
        return None, ""

    actual_sum = sum(data[region_start : region_start + region_len]) & 0xFFFF
    if is_already_patched:
        if actual_sum == stored_sum:
            return None, f", checksum OK (0x{stored_sum:04X})"
        new_bytes = struct.pack("<H", actual_sum)
        return (
            (stored_off, stored_bytes, new_bytes),
            f", checksum mismatch 0x{stored_sum:04X} -> 0x{actual_sum:04X}",
        )

    if actual_sum != stored_sum:
        raise PatchError(
            f"Self-checksum verification failed at 0x{stored_off:05X}: "
            f"computed 0x{actual_sum:04X}, stored 0x{stored_sum:04X}"
        )

    patch_off = pos + rule.patch_rel_offset
    if region_start <= patch_off and patch_off + len(rule.patch_bytes) <= region_start + region_len:
        new_sum = (stored_sum + sum(rule.patch_bytes) - sum(rule.expected_unpatched)) & 0xFFFF
        new_bytes = struct.pack("<H", new_sum)
        return (
            (stored_off, stored_bytes, new_bytes),
            f" + checksum@0x{stored_off:05X}: {stored_sum:04X}->{new_sum:04X}",
        )
    return None, ""


def scan_binary(data: bytes, *, target_name: str = "") -> list[PatchMatch]:
    matches: list[PatchMatch] = []
    for rule in NEC_CHECK_RULES:
        tpl = rule.template
        tlen = len(tpl)
        anchor = bytes(b for b in tpl[: rule.anchor_len] if b is not None)
        assert len(anchor) == rule.anchor_len
        start = 0
        while True:
            pos = data.find(anchor, start)
            if pos == -1 or pos + tlen > len(data):
                break
            start = pos + 1
            if not _match_template(data, pos, tpl):
                continue

            patch_off = pos + rule.patch_rel_offset
            already: Optional[str] = None
            for rel, sig, desc in rule.already_patched_checks:
                if data[pos + rel : pos + rel + len(sig)] == sig:
                    already = desc
                    break

            fail_ok = not rule.unpatched_fail_checks or any(
                data[pos + rel : pos + rel + len(sig)] == sig
                for rel, sig in rule.unpatched_fail_checks
            )

            if already is not None:
                cs_write, cs_note = _compute_checksum_write(
                    data, pos, rule, is_already_patched=True
                )
                if cs_write is not None:
                    # Code was patched previously, but stored checksum still needs fixing
                    matches.append(
                        PatchMatch(
                            rule=rule,
                            routine_offset=pos,
                            patch_offset=cs_write[0],
                            status="unpatched",
                            detail=f"checksum repair{cs_note}",
                            target_name=target_name,
                            extra_writes=(cs_write,),
                        )
                    )
                else:
                    matches.append(
                        PatchMatch(
                            rule=rule,
                            routine_offset=pos,
                            patch_offset=patch_off,
                            status="already_patched",
                            detail=f"{already}{cs_note}",
                            target_name=target_name,
                        )
                    )
            elif (
                data[patch_off : patch_off + len(rule.expected_unpatched)] == rule.expected_unpatched
                and fail_ok
            ):
                cs_write, cs_note = _compute_checksum_write(
                    data, pos, rule, is_already_patched=False
                )
                extra = (cs_write,) if cs_write is not None else ()
                matches.append(
                    PatchMatch(
                        rule=rule,
                        routine_offset=pos,
                        patch_offset=patch_off,
                        status="unpatched",
                        detail=(
                            f"{rule.expected_unpatched.hex().upper()} -> "
                            f"{rule.patch_bytes.hex().upper()}{cs_note}"
                        ),
                        target_name=target_name,
                        extra_writes=extra,
                    )
                )
    return matches


def scan_iosys(data: bytes) -> list[PatchMatch]:
    """Backward-compatible alias for scanning `IO.SYS` bytes."""
    return scan_binary(data, target_name="IO.SYS")


def is_standalone_binary(path: Path) -> bool:
    return path.suffix.lower() in STANDALONE_SUFFIXES


def _select_volume(volumes: list[FatVolume], partition: Optional[int]) -> FatVolume:
    if not volumes:
        raise PatchError("No valid FAT12/FAT16 volume found in image")
    if partition is not None:
        if not (0 <= partition < len(volumes)):
            raise PatchError(f"Partition index {partition} out of range (0..{len(volumes) - 1})")
        return volumes[partition]
    if len(volumes) == 1:
        return volumes[0]
    for v in volumes:
        if v.find_target_files():
            return v
    raise PatchError(
        f"Found {len(volumes)} FAT volumes, none containing target DOS/BASIC files; pass --partition N"
    )


def inspect_standalone(src: Path) -> tuple[int, list[PatchMatch]]:
    if not src.is_file():
        raise PatchError(f"Input file not found: {src}")
    data = src.read_bytes()
    matches = scan_binary(data, target_name=src.name.upper())
    return len(data), matches


def inspect_image(
    src: Path, *, partition: Optional[int] = None
) -> tuple[Container, FatVolume, list[VolumeFile], list[PatchMatch]]:
    if not src.is_file():
        raise PatchError(f"Input image not found: {src}")
    file_len = src.stat().st_size
    with src.open("rb") as f:
        head = f.read(4096)
        cont = detect_container(file_len, head, src.suffix)
        volumes = find_fat_volumes(f, cont, file_len)
        vol = _select_volume(volumes, partition)
        target_files = vol.find_target_files()
        if not target_files:
            raise PatchError("No target files (IO.SYS / N88BASIC.EXE / BASICC.COM / N88BASIC.LIB) found on FAT volume")
        matches: list[PatchMatch] = []
        for vf in target_files:
            file_bytes, _chain = vol.read_file(vf.first_cluster, vf.size)
            matches.extend(scan_binary(file_bytes, target_name=vf.rel_path))
    return cont, vol, target_files, matches


def _apply_match_to_buffer(buf: bytearray, m: PatchMatch) -> None:
    writes = (
        m.extra_writes
        if m.extra_writes and m.patch_offset == m.extra_writes[0][0]
        else m.all_writes()
    )
    for off, expected, replacement in writes:
        cur = bytes(buf[off : off + len(expected)])
        if cur != expected:
            raise PatchError(f"Verification mismatch at {m.target_name}+0x{off:05X}")
        buf[off : off + len(replacement)] = replacement


def patch_standalone_file(src: Path, dst: Path, *, force: bool = False) -> list[PatchMatch]:
    """Copy standalone binary `src` to `dst` (never modifying `src`) and patch `dst`."""
    if not src.is_file():
        raise PatchError(f"Input file not found: {src}")
    if src.resolve() == dst.resolve():
        raise PatchError("Refusing to patch input file in-place; specify a different --output path")
    if dst.exists() and not force:
        raise PatchError(f"Output file already exists (use --force to overwrite): {dst}")

    _size, matches = inspect_standalone(src)
    if not matches:
        raise PatchError(
            f"No recognized NEC machine-check pattern found in {src.name}; file was NOT modified"
        )
    unpatched = [m for m in matches if m.status == "unpatched"]
    if not unpatched:
        details = ", ".join(f"{m.target_name}+0x{m.routine_offset:05X} ({m.detail})" for m in matches)
        raise AlreadyPatchedError(f"{src.name} is already patched: {details}")

    buf = bytearray(src.read_bytes())
    for m in unpatched:
        _apply_match_to_buffer(buf, m)

    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp_dst = dst.with_name(f".{dst.name}.tmp.{os.getpid()}")
    try:
        with tmp_dst.open("wb") as f:
            f.write(buf)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_dst, dst)
    except Exception:
        if tmp_dst.exists():
            tmp_dst.unlink()
        raise

    return unpatched


def patch_disk_image(
    src: Path,
    dst: Path,
    *,
    partition: Optional[int] = None,
    force: bool = False,
) -> list[PatchMatch]:
    """Copy `src` to `dst` (never modifying `src`) and patch matched DOS/BASIC binaries on `dst`."""
    if not src.is_file():
        raise PatchError(f"Input image not found: {src}")

    src_resolved = src.resolve()
    dst_resolved = dst.resolve()
    if src_resolved == dst_resolved:
        raise PatchError("Refusing to patch input image in-place; specify a different --output path")
    if dst.exists() and not force:
        raise PatchError(f"Output file already exists (use --force to overwrite): {dst}")

    # Inspect source read-only first so we never create dst if pattern doesn't match.
    cont, _vol_ro, _target_files, matches = inspect_image(src, partition=partition)
    if not matches:
        raise PatchError(
            "No recognized NEC machine-check pattern found in target files; image was NOT modified"
        )
    unpatched = [m for m in matches if m.status == "unpatched"]
    if not unpatched:
        details = ", ".join(
            f"{m.target_name}+0x{m.routine_offset:05X} ({m.detail})" for m in matches
        )
        raise AlreadyPatchedError(f"All recognized targets are already patched: {details}")

    by_file: dict[str, list[PatchMatch]] = {}
    for m in unpatched:
        by_file.setdefault(m.target_name, []).append(m)

    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp_dst = dst.with_name(f".{dst.name}.tmp.{os.getpid()}")
    try:
        shutil.copy2(src, tmp_dst)
        file_len = tmp_dst.stat().st_size
        with tmp_dst.open("r+b") as f:
            volumes = find_fat_volumes(f, cont, file_len)
            vol = _select_volume(volumes, partition)
            vol_files = {vf.rel_path: vf for vf in vol.find_target_files()}
            for rel_path, file_matches in by_file.items():
                vf = vol_files.get(rel_path)
                if vf is None:
                    raise PatchError(f"{rel_path} disappeared on copied image")
                file_bytes, chain = vol.read_file(vf.first_cluster, vf.size)
                for m in file_matches:
                    writes = (
                        m.extra_writes
                        if m.extra_writes and m.patch_offset == m.extra_writes[0][0]
                        else m.all_writes()
                    )
                    for off, expected, replacement in writes:
                        cur = file_bytes[off : off + len(expected)]
                        if cur != expected:
                            raise PatchError(f"Verification mismatch at {rel_path}+0x{off:05X}")
                        vol.write_file_patch(chain, off, replacement)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_dst, dst)
    except Exception:
        if tmp_dst.exists():
            tmp_dst.unlink()
        raise

    return unpatched


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description=(
            "Create a non-destructive copy of a PC-98 MS-DOS / N88-BASIC(86) disk image "
            "or standalone binary (.EXE/.COM/.LIB/.SYS) with NEC machine checks bypassed."
        )
    )
    parser.add_argument(
        "input",
        type=Path,
        help="Source FDD/HDD disk image or standalone binary (read-only)",
    )
    parser.add_argument(
        "-o",
        "--output",
        type=Path,
        default=None,
        help="Destination path for patched copy (required unless --check is set)",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Inspect target(s) only without writing an output file",
    )
    parser.add_argument(
        "--partition",
        type=int,
        default=None,
        help="FAT volume index for multi-partition HDD images (0-based)",
    )
    parser.add_argument(
        "--force",
        action="store_true",
        help="Overwrite --output if it already exists (still refuses to overwrite input)",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    standalone = is_standalone_binary(args.input)
    try:
        if args.check:
            if standalone:
                size, matches = inspect_standalone(args.input)
                print(f"File     : {args.input} ({size} bytes)")
            else:
                cont, vol, target_files, matches = inspect_image(
                    args.input, partition=args.partition
                )
                print(f"Image    : {args.input}")
                print(f"Container: {cont.label} (volume {vol.fat_type} @ 0x{vol.base:X})")
                for vf in target_files:
                    print(f"Target   : {vf.rel_path} ({vf.size} bytes)")
            if not matches:
                print("Status   : NO MATCH (unrecognized or check-free binary)")
                return 1
            for m in matches:
                print(
                    f"Match    : [{m.status}] {m.target_name} rule={m.rule.name} "
                    f"routine=0x{m.routine_offset:05X} patch=0x{m.patch_offset:05X} ({m.detail})"
                )
            return 0 if any(m.status == "unpatched" for m in matches) else 2

        if args.output is None:
            print("ERROR: --output <PATH> is required (or use --check).", file=sys.stderr)
            return 1

        if standalone:
            applied = patch_standalone_file(args.input, args.output, force=args.force)
        else:
            applied = patch_disk_image(
                args.input,
                args.output,
                partition=args.partition,
                force=args.force,
            )
        print(f"Patched copy created: {args.output} (source untouched: {args.input})")
        for m in applied:
            print(
                f"  Applied {m.rule.name} at {m.target_name}+0x{m.patch_offset:05X} ({m.detail})"
            )
        return 0
    except AlreadyPatchedError as exc:
        print(f"ALREADY PATCHED: {exc}")
        return 2
    except PatchError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
