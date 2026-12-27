#!/usr/bin/env python3
"""Shared test harness wrapping `./emu/qutebee_debug` (Headless FFI & GUI IPC).

Isolates each test run with a generated temporary `config.toml` so scripts never
depend on `./emu/config.toml` GUI state or disk assignments.
"""

from __future__ import annotations

import re
import sys
import tempfile
from collections.abc import Generator
from contextlib import contextmanager
from datetime import datetime
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
EMU_DIR = REPO_ROOT / "emu"
DEFAULT_QUTEBEE_BIN = EMU_DIR / "qutebee-debug"
DEFAULT_FFI_LIB = EMU_DIR / "libqutebee_ffi.dylib"
DEFAULT_REAL_ROM_DIR = EMU_DIR / "roms98" / "mixed"

if str(EMU_DIR) not in sys.path:
    sys.path.insert(0, str(EMU_DIR))

from qutebee_debug import (  # noqa: E402
    AccessKind,
    BaseSession,
    CSystemSnapshot,
    QuteBee,
    QuteBeeTimeoutError,
    RtcDateTime,
    StopReason,
)

DEFAULT_RTC_STR = "1995-01-01T00:00:00"
DEFAULT_PROMPT_RE = re.compile(r"^[A-Z]:?(?:\\[^\n]*)?>\s*$")
DEFAULT_DIPSW = (62, 227, 123)
# SW4 (memsw[3]) bit3 (0x08) enables the 0xCC000 Sound ROM for N88-BASIC(86).
DEFAULT_MEMSW = (72, 5, 4, 8, 1, 0, 0, 110)
DEFAULT_MEMSW_NO_SOUND_ROM = (72, 5, 4, 0, 1, 0, 0, 110)
NEC_COPYRIGHT_BYTES = b"Copyright (C) 1983 by NEC Corporation"
NEC_COPYRIGHT_OFFSET = 0x00DD8


def make_no_nec_test_bios(
    dst_path: Path,
    *,
    src_bios: Path | None = None,
    blank_basic_area: bool = False,
) -> Path:
    """Create a local temporary NEC-stripped, checksum-compensated test BIOS ROM.

    Replaces the NEC copyright string at 0xE8DD8 (offset 0x00DD8) — or blanks the
    entire E8000-F7FFF BASIC area when `blank_basic_area=True` — and adjusts one
    even and one odd byte in E8000-F7FFF so `itf_ux.rom`'s POST checksum
    (even sum mod 256 == 0, odd sum mod 256 == 0) remains valid.
    """
    src = src_bios or (DEFAULT_REAL_ROM_DIR / "bios_ux.rom")
    data = bytearray(src.read_bytes())
    if len(data) != 0x18000:
        raise ValueError(f"Expected 96KB BIOS ROM, got {len(data)} bytes: {src}")

    if blank_basic_area:
        data[0x00000:0x10000] = b"\xff" * 0x10000
        e_off, o_off = 0x0FFFE, 0x0FFFF
    else:
        pos = data.find(NEC_COPYRIGHT_BYTES)
        if pos != NEC_COPYRIGHT_OFFSET:
            raise ValueError(
                f"Expected NEC copyright at 0x{NEC_COPYRIGHT_OFFSET:05X}, found at {pos:#x}"
            )
        repl = b"QB-BIOS-NO-NEC-TEST-ROM-DUMMY-STRING!"
        assert len(repl) == len(NEC_COPYRIGHT_BYTES)
        data[pos : pos + len(repl)] = repl
        e_off = pos + len(repl) - 2
        if e_off % 2 != 0:
            e_off -= 1
        o_off = e_off + 1

    even_sum = sum(data[0x00000:0x10000:2]) & 0xFF
    odd_sum = sum(data[0x00001:0x10000:2]) & 0xFF
    data[e_off] = (data[e_off] - even_sum) & 0xFF
    data[o_off] = (data[o_off] - odd_sum) & 0xFF
    assert (sum(data[0x00000:0x10000:2]) & 0xFF) == 0
    assert (sum(data[0x00001:0x10000:2]) & 0xFF) == 0
    assert NEC_COPYRIGHT_BYTES not in data

    dst_path.parent.mkdir(parents=True, exist_ok=True)
    dst_path.write_bytes(data)
    return dst_path


def parse_rtc_str(value: str) -> RtcDateTime:
    """Parse `YYYY-MM-DDTHH:MM:SS` into `qutebee_debug.RtcDateTime`."""
    dt = datetime.fromisoformat(value.strip().replace(" ", "T"))
    return RtcDateTime(dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second)


def _toml_str(path: Path) -> str:
    escaped = str(path.resolve()).replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def build_test_config_toml(
    *,
    bios_rom: Path,
    itf_rom: Path,
    font_rom: Path,
    sound_rom: Path | None = None,
    fd0: Path | None = None,
    fd1: Path | None = None,
    hd0: Path | None = None,
    hd1: Path | None = None,
    cpu: str = "v30",
    ext_mem_kb: int = 0,
    clock_mhz: float = 20.0,
    dipsw: tuple[int, int, int] = DEFAULT_DIPSW,
    memsw: tuple[int, ...] = DEFAULT_MEMSW,
    enable_sound86: bool = True,
    pit_clock_8mhz: bool = False,
    mem_hole_15m: bool = False,
    io_wait_enabled: bool = True,
) -> str:
    """Build an isolated config.toml independent of `./emu/config.toml`."""
    lines = [
        "[machine]",
        f"clock_mhz = {clock_mhz}",
        "",
        "[machine.pc98]",
        f"bios_rom = {_toml_str(bios_rom)}",
        f"itf_rom = {_toml_str(itf_rom)}",
        f"font_rom = {_toml_str(font_rom)}",
    ]
    if sound_rom is not None:
        lines.append(f"sound_rom = {_toml_str(sound_rom)}")
    if fd0 is not None:
        lines.append(f"fd0 = {_toml_str(fd0)}")
    if fd1 is not None:
        lines.append(f"fd1 = {_toml_str(fd1)}")
    if hd0 is not None:
        lines.append(f"hd0 = {_toml_str(hd0)}")
    if hd1 is not None:
        lines.append(f"hd1 = {_toml_str(hd1)}")
    lines.extend(
        [
            "fd0_write_protect = true",
            "fd1_write_protect = true",
            f"dipsw = [{', '.join(str(x) for x in dipsw)}]",
            f"memsw = [{', '.join(str(x) for x in memsw)}]",
            f"enable_sound86 = {'true' if enable_sound86 else 'false'}",
            "sound86_irq = 12",
            "sound86_adpcm = false",
            f'cpu = "{cpu}"',
            f"ext_mem_kb = {ext_mem_kb}",
            f"mem_hole_15m = {'true' if mem_hole_15m else 'false'}",
            "enable_mpu98ii = false",
            f"io_wait_enabled = {'true' if io_wait_enabled else 'false'}",
            f"pit_clock_8mhz = {'true' if pit_clock_8mhz else 'false'}",
        ]
    )
    return "\n".join(lines) + "\n"


@contextmanager
def open_session(
    *,
    bios_rom: Path | None = None,
    itf_rom: Path | None = None,
    font_rom: Path | None = None,
    sound_rom: Path | None = None,
    fd0: Path | None = None,
    fd1: Path | None = None,
    hd0: Path | None = None,
    hd1: Path | None = None,
    cpu: str = "v30",
    ext_mem_kb: int = 0,
    dipsw: tuple[int, int, int] = DEFAULT_DIPSW,
    memsw: tuple[int, ...] = DEFAULT_MEMSW,
    enable_sound86: bool = True,
    pit_clock_8mhz: bool = False,
    mem_hole_15m: bool = False,
    disable_audio_synth: bool = False,
    deterministic_rtc: str = DEFAULT_RTC_STR,
    use_gui: bool | None = None,
    transport: str = "unix",
) -> Generator[BaseSession, None, None]:
    """Open a QuteBee-Debug session (Headless FFI by default, or GUI IPC with `use_gui=True`).

    Note: passing `disable_audio_synth=True` causes QuteBee-Debug to force
    `enable_sound86 = false` and skip loading `sound_rom` (leaving 0xCC000-0xCFFFF
    unmapped as 0xFF). It defaults to `False` so `sound_rom` is mapped as configured.
    """
    bios_path = bios_rom or (DEFAULT_REAL_ROM_DIR / "bios_ux.rom")
    itf_path = itf_rom or (DEFAULT_REAL_ROM_DIR / "itf_ux.rom")
    font_path = font_rom or (DEFAULT_REAL_ROM_DIR / "font_ux.rom")
    sound_path = sound_rom if sound_rom is not None else (DEFAULT_REAL_ROM_DIR / "sound_ux.rom")
    rtc = parse_rtc_str(deterministic_rtc)

    if use_gui is None:
        use_gui = not DEFAULT_FFI_LIB.is_file()

    with tempfile.TemporaryDirectory(prefix="qb_bios_test_") as tmp_dir:
        cfg_path = Path(tmp_dir) / "test_config.toml"
        cfg_path.write_text(
            build_test_config_toml(
                bios_rom=bios_path,
                itf_rom=itf_path,
                font_rom=font_path,
                sound_rom=sound_path,
                fd0=fd0,
                fd1=fd1,
                hd0=hd0,
                hd1=hd1,
                cpu=cpu,
                ext_mem_kb=ext_mem_kb,
                dipsw=dipsw,
                memsw=memsw,
                enable_sound86=enable_sound86,
                pit_clock_8mhz=pit_clock_8mhz,
                mem_hole_15m=mem_hole_15m,
            ),
            encoding="utf-8",
        )

        if use_gui:
            session_ctx = QuteBee.launch_gui(
                cfg_path,
                paused=True,
                deterministic_rtc=rtc,
                disk_readonly=True,
                skip_sf2=True,
                disable_audio_synth=disable_audio_synth,
                transport=transport,
                gui_path=DEFAULT_QUTEBEE_BIN,
            )
        else:
            session_ctx = QuteBee.headless(
                cfg_path,
                deterministic_rtc=rtc,
                disk_readonly=True,
                skip_sf2=True,
                disable_audio_synth=disable_audio_synth,
                lib_path=DEFAULT_FFI_LIB,
            )

        with session_ctx as emu:
            yield emu


def active_prompt_line(
    screen_text: str, prompt_re: re.Pattern[str] = DEFAULT_PROMPT_RE
) -> str | None:
    """Return active DOS prompt line (ignoring PC-98 row 25 function-key bar)."""
    lines = screen_text.splitlines()
    for candidate_lines in (lines, lines[:24] if len(lines) >= 25 else []):
        for line in reversed(candidate_lines):
            stripped = line.rstrip()
            if stripped:
                if prompt_re.match(stripped):
                    return stripped
                break
    return None


def wait_for_dos_prompt(
    emu: BaseSession,
    *,
    prompt_re: re.Pattern[str] = DEFAULT_PROMPT_RE,
    timeout_frames: int = 3600,
    settle_frames: int = 10,
    previous_screen: str | None = None,
    render: bool = False,
) -> tuple[str, str, int]:
    """Step frames until a stable DOS prompt matching `prompt_re` appears."""
    elapsed = 0
    stable = 0
    last_text = ""
    while elapsed < timeout_frames:
        emu.step_frame(render=render)
        elapsed += 1
        text = emu.read_text_screen_utf8()
        prompt = active_prompt_line(text, prompt_re)
        changed = previous_screen is None or text != previous_screen
        if changed and prompt is not None:
            if text == last_text:
                stable += 1
            else:
                stable = 1
                last_text = text
            if stable >= settle_frames:
                return text, prompt, elapsed
        else:
            stable = 0
            last_text = text

    final_text = emu.read_text_screen_utf8(include_when_display_off=True)
    raise QuteBeeTimeoutError(
        f"Timed out after {timeout_frames} frames waiting for DOS prompt.\n"
        f"--- Last text screen ---\n{final_text}"
    )


def snapshot_to_dict(snap: CSystemSnapshot) -> dict[str, Any]:
    """Convert `qutebee_debug.CSystemSnapshot` into a JSON-serializable dict."""
    c = snap.cpu
    g = snap.gdc
    s = snap.sys_io
    p = snap.ppi

    def _pic_unit(u: Any) -> dict[str, Any]:
        return {
            "imr": int(u.imr),
            "irr": int(u.irr),
            "isr": int(u.isr),
            "irq_line": int(u.irq_line),
            "icw": [int(x) for x in u.icw],
            "icw_step": int(u.icw_step),
            "int_offset": int(u.int_offset),
            "read_mode": int(u.read_mode),
            "priority_base": int(u.priority_base),
            "special_mask_mode": int(u.special_mask_mode),
            "poll_mode": int(u.poll_mode),
        }

    def _gdc_unit(u: Any) -> dict[str, Any]:
        return {
            "csrw": int(u.csrw),
            "sync": [int(x) for x in u.sync],
            "scroll": [int(x) for x in u.scroll],
            "csrform": [int(x) for x in u.csrform],
            "pitch": int(u.pitch),
            "cmd": int(u.cmd),
            "fifo_len": int(u.fifo_len),
            "display_enabled": bool(u.display_enabled),
            "drawing_busy": bool(u.drawing_busy),
        }

    return {
        "frame_number": int(snap.frame_number),
        "total_cycles": int(snap.total_cycles),
        "cpu_freq_hz": int(snap.cpu_freq_hz),
        "target_frame_rate_hz": float(snap.target_frame_rate_hz),
        "io_wait_enabled": bool(snap.io_wait_enabled),
        "cpu": {
            "ax": int(c.ax),
            "bx": int(c.bx),
            "cx": int(c.cx),
            "dx": int(c.dx),
            "sp": int(c.sp),
            "bp": int(c.bp),
            "si": int(c.si),
            "di": int(c.di),
            "es": int(c.es),
            "cs": int(c.cs),
            "ss": int(c.ss),
            "ds": int(c.ds),
            "ip": int(c.ip),
            "flags": int(c.flags),
            "msw": int(c.msw),
            "cpu_model": "i286" if int(c.cpu_model) == 1 else "v30",
            "protected_mode": bool(c.protected_mode),
            "hlt_state": int(c.hlt_state),
            "phys_pc": int(c.phys_pc),
            "cycles": int(c.cycles),
        },
        "pic": {
            "master": _pic_unit(snap.pic.master),
            "slave": _pic_unit(snap.pic.slave),
        },
        "pit": {
            "base_freq_hz": float(snap.pit.base_freq_hz),
            "cpu_freq_hz": int(snap.pit.cpu_freq_hz),
            "is_8mhz": bool(snap.pit.is_8mhz),
            "channels": [
                {
                    "ch": i,
                    "reload": int(ch.reload),
                    "pending_reload": int(ch.pending_reload),
                    "counter": int(ch.counter),
                    "latch": int(ch.latch),
                    "mode": int(ch.mode),
                    "rl_mode": int(ch.rl_mode),
                    "output": int(ch.output),
                    "gate": int(ch.gate),
                    "active": bool(ch.active),
                }
                for i, ch in enumerate(snap.pit.channels)
            ],
        },
        "dmac": {
            "flipflop": int(snap.dmac.flipflop),
            "command": int(snap.dmac.command),
            "dma_1mb_boundary": int(snap.dmac.dma_1mb_boundary),
            "controller_disabled": bool(snap.dmac.controller_disabled),
            "channels": [
                {
                    "ch": i,
                    "page": int(ch.page),
                    "addr": int(ch.addr),
                    "reload_addr": int(ch.reload_addr),
                    "count": int(ch.count),
                    "reload_count": int(ch.reload_count),
                    "addr_inc": int(ch.addr_inc),
                    "mode": int(ch.mode),
                    "autoinit": bool(ch.autoinit),
                    "masked": bool(ch.masked),
                    "bound": bool(ch.bound),
                }
                for i, ch in enumerate(snap.dmac.channels)
            ],
        },
        "ppi": {
            "sys_port_c": int(p.sys_port_c),
            "beep_muted": bool(p.beep_muted),
            "printer_data_latch": int(p.printer_data_latch),
            "printer_port_c": int(p.printer_port_c),
            "printer_is_8mhz": bool(p.printer_is_8mhz),
            "printer_is_v30": bool(p.printer_is_v30),
        },
        "sys_io": {
            "dipsw": [int(x) for x in s.dipsw],
            "beep_vol": int(s.beep_vol),
            "memsw": [int(x) for x in s.memsw],
            "nmi_enabled": bool(s.nmi_enabled),
            "a20_enabled": bool(s.a20_enabled),
            "itf_bank": int(s.itf_bank),
            "mem_hole_15m": bool(s.mem_hole_15m),
            "bank_80000": int(s.bank_80000),
            "bank_a0000": int(s.bank_a0000),
            "port0439": int(s.port0439),
            "port043b": int(s.port043b),
            "port0467": int(s.port0467),
            "ext_mem_128k_blocks": int(s.ext_mem_128k_blocks),
            "msw_accessable": bool(s.msw_accessable),
            "ext_mem_kb": int(s.ext_mem_kb),
        },
        "gdc": {
            "master": _gdc_unit(g.master),
            "slave": _gdc_unit(g.slave),
            "grcg": {
                "modereg": int(g.grcg.modereg),
                "tile": [int(x) for x in g.grcg.tile],
                "tile_counter": int(g.grcg.tile_counter),
            },
            "mode_ff1": int(g.mode_ff1),
            "mode_ff2": int(g.mode_ff2),
            "crt15khz": bool(g.crt15khz),
            "disp_bank": int(g.disp_bank),
            "access_bank": int(g.access_bank),
            "pal_index": int(g.pal_index),
            "degpal": [int(x) for x in g.degpal],
            "crtc": {
                "pl": int(g.crtc_pl),
                "bl": int(g.crtc_bl),
                "cl": int(g.crtc_cl),
                "ssl": int(g.crtc_ssl),
                "sur": int(g.crtc_sur),
                "sdr": int(g.crtc_sdr),
            },
            "anapal_grb": [[int(c) for c in row] for row in g.anapal_grb],
        },
        "cbus": {
            "slot_count": int(snap.cbus.slot_count),
            "slots": [
                {
                    "slot_id": int(sl.slot_id),
                    "kind": int(sl.kind),
                    "enabled": bool(sl.enabled),
                    "irq": int(sl.irq),
                    "dma_channel": int(sl.dma_channel),
                    "port_first": int(sl.port_first),
                    "port_last": int(sl.port_last),
                    "ext_rom_base": int(sl.ext_rom_base),
                    "ext_rom_size": int(sl.ext_rom_size),
                }
                for sl in snap.cbus.slots[: int(snap.cbus.slot_count)]
            ],
        },
    }


__all__ = [
    "AccessKind",
    "BaseSession",
    "CSystemSnapshot",
    "DEFAULT_DIPSW",
    "DEFAULT_FFI_LIB",
    "DEFAULT_MEMSW",
    "DEFAULT_MEMSW_NO_SOUND_ROM",
    "DEFAULT_PROMPT_RE",
    "DEFAULT_QUTEBEE_BIN",
    "DEFAULT_REAL_ROM_DIR",
    "DEFAULT_RTC_STR",
    "EMU_DIR",
    "NEC_COPYRIGHT_BYTES",
    "NEC_COPYRIGHT_OFFSET",
    "QuteBee",
    "QuteBeeTimeoutError",
    "REPO_ROOT",
    "RtcDateTime",
    "StopReason",
    "active_prompt_line",
    "build_test_config_toml",
    "make_no_nec_test_bios",
    "open_session",
    "parse_rtc_str",
    "snapshot_to_dict",
    "wait_for_dos_prompt",
]
