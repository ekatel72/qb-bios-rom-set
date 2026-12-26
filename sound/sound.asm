; =============================================================================
; QB-BIOS Rom Set - PC-9801-26K / 86 Compatible Sound ROM (16 KB / 0xCC000)
; =============================================================================
; Stage 2: Clean-room INT D2h Sound BIOS (OPN 0x0188/0x018A control, IRQ
; auto-detection, FM/SSG voice & note synthesis, Timer B playback) + safe
; N88-BASIC(86) CC00:0000 init stub.
;
; Memory layout (16,384 bytes / 0x4000, mapped at 0xCC000-0xCFFFF):
;   +0x0000 (CC00:0000): N88-BASIC(86) extension init entry (CALL FAR when
;                        Memory Switch SW4 [0xA3FEE] bit 3 is set).
;                        Installs the INT D2h vector from +0x2E00 and returns
;                        cleanly via RETF without modifying BASIC work memory.
;   +0x2E00 (CEE0:0000): Sound BIOS header table (NP2 / real PC-98 compatible)
;                        followed by the INT D2h entry point at +0x2E08.
;   +0x3FC0            : Clean-room ROM identification string.
;   Unused regions     : 0xFF (standard erased EPROM fill).
;
; Notes:
;   - Strictly 8086-compatible 16-bit code (no 186/286+ instructions).
;   - Position-independent across base segments (computes CS + 0x02E0 so the
;     same ROM works at 0xCC000 as well as 0xC8000/0xD0000/0xD4000).
;   - Intentionally has NO 55 AA header at +0x0009 (real PC-98 BIOS only scans
;     0xD0000-0xDFFFF for 55 AA extension ROMs).
; =============================================================================

        bits    16
        cpu     8086
        org     0x0000

SOUND_ROM_SIZE          equ     0x4000
SOUND_BIOS_OFFSET       equ     0x2E00
SOUND_BIOS_SEG_DELTA    equ     (SOUND_BIOS_OFFSET >> 4) ; 0x02E0 -> CEE0h at CC00h
SOUND_ID_OFFSET         equ     0x3FC0

; -----------------------------------------------------------------------------
; +0x0000 (CC00:0000): N88-BASIC(86) Sound ROM Extension Init Entry
; -----------------------------------------------------------------------------
; Invoked via CALL FAR CC00:0000 during N88-BASIC(86) startup when SW4 bit 3
; (0x08) is enabled. Preserves all caller registers and CPU flags.
; -----------------------------------------------------------------------------
sound_rom_basic_init:
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    di
        push    bp
        push    ds
        push    es
        pushf

        ; Point DS to the Sound BIOS table segment (CS + 0x02E0 == 0xCEE0 at 0xCC000)
        mov     ax, cs
        add     ax, SOUND_BIOS_SEG_DELTA
        mov     ds, ax

        ; Validate table entry count (word at [DS:0000] == 1)
        mov     cx, [0x0000]
        or      cx, cx
        jz      .done

        ; ES = 0000h (Interrupt Vector Table)
        xor     ax, ax
        mov     es, ax

        ; Install each (int_num, handler_off) pair starting at [DS:0004]
        mov     si, 0x0004
        cli
.install_loop:
        mov     bx, [si]                ; interrupt number (e.g. 0x00D2)
        and     bx, 0x00FF              ; guard against out-of-range vector
        shl     bx, 1
        shl     bx, 1                   ; IVT offset = vector * 4
        mov     ax, [si + 2]            ; handler offset (e.g. 0x0008)
        mov     [es:bx], ax             ; store IP
        mov     ax, ds                  ; handler segment (e.g. 0xCEE0)
        mov     [es:bx + 2], ax         ; store CS
        add     si, 4
        loop    .install_loop

.done:
        popf                            ; restores caller's IF and other flags
        pop     es
        pop     ds
        pop     bp
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        retf

; -----------------------------------------------------------------------------
; Pad unused space up to +0x2E00 with 0xFF
; -----------------------------------------------------------------------------
        times   (SOUND_BIOS_OFFSET - ($ - $$)) db 0xFF

; -----------------------------------------------------------------------------
; +0x2E00 (CEE0:0000): Sound BIOS Table and INT D2h Implementation
; -----------------------------------------------------------------------------
%include "int_d2.asm"

; -----------------------------------------------------------------------------
; Pad unused space up to +0x3FC0 with 0xFF
; -----------------------------------------------------------------------------
        times   (SOUND_ID_OFFSET - ($ - $$)) db 0xFF

; -----------------------------------------------------------------------------
; +0x3FC0: Clean-room identification banner (no third-party copyright strings)
; -----------------------------------------------------------------------------
sound_rom_id:
        db      "QB-BIOS SOUND ROM v0.2 (STAGE2)", 0

; -----------------------------------------------------------------------------
; Pad remainder to exact 16 KB (0x4000 bytes) with 0xFF
; -----------------------------------------------------------------------------
        times   (SOUND_ROM_SIZE - ($ - $$)) db 0xFF

%if ($ - $$) != SOUND_ROM_SIZE
        %error "qb_sound.rom size mismatch: expected exactly 0x4000 (16384) bytes"
%endif
