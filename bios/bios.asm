; =============================================================================
; QB-BIOS Rom Set - System BIOS ROM (96 KB / 0xE8000-0xFFFFF)
; =============================================================================
; Clean-room 16-bit x86 PC-9801VX/UX compatible System BIOS ROM for
; QuteBee-Debug and real-ROM emulators (e.g. Neko Project II with
; `#undef BIOS_SIMULATE`).
;
; Build:
;   nasm -f bin -I bios/ bios/bios.asm -o build/qb_bios.rom
;
; Exact 96 KB (98,304 bytes / 0x18000) physical layout:
;   [Section 1a: .basic_area] ROM+0x00000..0x00FFF (0xE8000-0xE8FFF, 4 KB)
;     - CS=0xE800 addressing (`vstart=0x0000`)
;     - E800:0000: INT 1Eh boot-failure message handler
;     - E800:0200: Clean-room QB-BIOS ROM header
;     - E800:0DD8: 55-byte copyright placeholder (`<-- Copyright is here ...>`)
;
;   [Section 1b: .lio_area]   ROM+0x01000..0x07FFF (0xE9000-0xEFFFF, 28 KB)
;     - CS=0xE900 addressing (`vstart=0x0000`)
;     - Complete clean-room PC-9801 Graphics LIO (INT A0h..AFh, INT CEh)
;
;   [Section 1c: .basic_tail] ROM+0x08000..0x0FFFF (0xF0000-0xF7FFF, 32 KB)
;     - CS=0xF000 addressing (`vstart=0x0000`)
;     - F000:0000..0FFF (ROM+0x08000..0x08FFF): 4 KB clean-room deterministic
;                  PRNG table (data-only; for PC-98 games that read F000:0000
;                  ROM bytes as a noise/RNG source, e.g. BEEP noise SEs)
;     - Remaining area (including F400:0000, F520:018E): 0xFF pad
;
;   [Section 2: .bios_f800]   ROM+0x10000..0x157FF (0xF8000-0xFD7FF, 22 KB)
;     - CS=0xF800 addressing (`vstart=0x0000`)
;     - F800:0000..18FF: BIOS runtime handlers (IRQ, INT 1Bh, ext ROM, boot)
;     - F800:1900..199C: PC-98 LIO vector table header (F990:0000) & 17 FAR JMP
;                        trampolines to SEG_LIO (0xE900)
;     - F800:199D..57FF: BIOS INT 18h/19h/1Ah/1Ch/1Fh handlers
;
;   [Section 3: .bios_fd80]   ROM+0x15800..0x17FFF (0xFD800-0xFFFFF, 10 KB)
;     - CS=0xFD80 addressing (`vstart=0x0000`)
;     - FD80:0000: BIOS entry & 80286 shutdown return (2-byte NOP fallthrough
;                  so both FD80:0000 and FD80:0002 entry points work)
;     - FD80:0E00: Keyboard scan-code translation table (0x300 bytes)
;     - FD80:1AAF: FDD 2HD parameter table
;     - FD80:1AD7: FDD 2DD parameter table
;     - FD80:27F0 (FFFF:0000): Hardware reset / shutdown vector (`JMP FD80:0000`)
; =============================================================================

        bits    16
        cpu     8086

; -----------------------------------------------------------------------------
; Shared Segment & Fixed Offset Constants
; -----------------------------------------------------------------------------
BASIC_HEAD_SIZE         equ     0x1000  ; 4 KB  (0xE8000-0xE8FFF)
LIO_AREA_SIZE           equ     0x7000  ; 28 KB (0xE9000-0xEFFFF)
BASIC_TAIL_SIZE         equ     0x8000  ; 32 KB (0xF0000-0xF7FFF)
BIOS_F800_SIZE          equ     0x5800  ; 22 KB (0xF8000-0xFD7FF)
BIOS_FD80_SIZE          equ     0x2800  ; 10 KB (0xFD800-0xFFFFF)

SEG_BASIC               equ     0xE800
SEG_LIO                 equ     0xE900
SEG_BIOS_F800           equ     0xF800
SEG_BIOS_FD80           equ     0xFD80
SEG_TVRAM               equ     0xA000
SEG_IPL                 equ     0x1FC0

BIOS_STACK_SEG          equ     0x0030
BIOS_STACK_TOP          equ     0x00FE

; Fixed ROM offsets inside .basic_area (CS = 0xE800)
OFF_BASIC_ID            equ     0x0200
OFF_COPYRIGHT_PLACEHOLDER equ   0x0DD8
OFF_F000_NOISE_TABLE    equ     0x8000  ; Physical 0xF0000 (F000:0000, 4 KB)
F000_NOISE_TABLE_SIZE   equ     0x1000

; Fixed ROM offsets inside .bios_f800 (CS = 0xF800)
OFF_LIO_TABLE           equ     0x1900  ; Physical 0xF9900 (F990:0000)

; Fixed ROM offsets inside .bios_fd80 (CS = 0xFD80)
OFF_KEY_TABLE           equ     0x0E00  ; Physical 0xFE600 (0x300 bytes)
OFF_F2HD_TABLE          equ     0x1AAF  ; Physical 0xFF2AF
OFF_F2DD_TABLE          equ     0x1AD7  ; Physical 0xFF2D7
OFF_BIOS_ID             equ     0x27C0  ; Physical 0xFFFC0
OFF_RESET_VECTOR        equ     0x27F0  ; Physical 0xFFFF0 (FFFF:0000)

; -----------------------------------------------------------------------------
; PC-9801 BIOS Work Area Offsets (Segment 0000h)
; -----------------------------------------------------------------------------
WA_EXPMMSZ              equ     0x0401  ; Extended RAM count (128 KB blocks)
WA_SHUT_SP              equ     0x0404  ; 80286 shutdown saved SP
WA_SHUT_SS              equ     0x0406  ; 80286 shutdown saved SS
WA_SYS_TYPE             equ     0x0480  ; System type flags
WA_EXT_JMP_OFF          equ     0x04AC  ; Far-jump scratch offset for ext ROM
WA_EXT_JMP_SEG          equ     0x04AE  ; Far-jump scratch segment for ext ROM
WA_DISK_EXT_SEG         equ     0x04B0  ; 16-byte table: high byte of ext ROM seg
WA_EXT_ROM_ID           equ     0x04D0  ; 16-byte table: C-Bus ext ROM IDs (D000..DF00)
WA_TRAMPOLINE           equ     0x04F8  ; ITF bank-switch trampoline area

WA_BIOS_FLAG0           equ     0x0500  ; BIOS flag 0
WA_BIOS_FLAG1           equ     0x0501  ; BIOS flag 1 (clock / CPU / base mem)
WA_KB_BUF               equ     0x0502  ; Keyboard ring buffer (16 words = 32 B)
WA_KB_BUF_END           equ     0x0522  ; End of keyboard ring buffer
WA_KB_HEAD              equ     0x0524  ; Keyboard buffer head pointer
WA_KB_TAIL              equ     0x0526  ; Keyboard buffer tail pointer
WA_KB_COUNT             equ     0x0528  ; Keyboard buffer char count
WA_KB_BITMAP            equ     0x052A  ; 16-byte key press bitmap (052A..0539)
WA_KB_SHIFT             equ     0x053A  ; Shift/CAPS/KANA status flags
WA_PRXCRT               equ     0x054C  ; CRT mode / display flags
WA_PRXDUPD              equ     0x054D  ; Display / GDC state flags
WA_DISK_EQUIP           equ     0x055C  ; Word: bit0-3=1MB FDD, bit4-7=640K, bit8-11=SASI
WA_DISK_EQUIP_HI        equ     0x055D  ; High byte of DISK_EQUIP (SASI/HDD)
WA_DISK_INTL            equ     0x055E  ; FDC interrupt completion flags
WA_DISK_SASI_INT        equ     0x055F  ; SASI interrupt completion flag
WA_DISK_RESULT          equ     0x0564  ; FDC result buffer (1MB: 0564, 640K: 056C)
WA_DISK_BOOT            equ     0x0584  ; Boot device code (0x90/0x70/0x80/...)
WA_TIMER_CNT            equ     0x058A  ; Interval timer countdown word
WA_TIMER_RELOAD         equ     0x058C  ; Continuous interval timer reload word
WA_CSR_DISP             equ     0x0590  ; Cursor display bit (0x80=ON, 0x00=OFF)
WA_CSR_BLINK            equ     0x0591  ; Cursor blink mode (0=blink, 1=steady)
WA_CSR_SHAPE            equ     0x0592  ; Cursor shape hint (0=block, non-zero=underline)
WA_CSR_LR               equ     0x0593  ; Character cell height - 1 (15 / 7 / 19)
WA_IRQ_GUARD            equ     0x0594  ; Re-entrancy guard flags (bit0=INT 05h COPY active)
WA_TIMER_FLAGS          equ     0x0595  ; Interval timer flags (bit0=armed, 1=cont, 2=in_cb)
WA_KEY_TBL_PTR          equ     0x05C6  ; Far pointer to key table (FD80:0E00)
WA_F2DD_PTR             equ     0x05CC  ; Far pointer to 2DD param table (FD80:1AD7)
WA_F2HD_PTR             equ     0x05F8  ; Far pointer to 2HD param table (FD80:1AAF)

; =============================================================================
; SECTION 1a: 0xE8000 - 0xE8FFF (4 KB, CS = 0xE800)
; =============================================================================
section .basic_area vstart=0x0000
%include "basic_stub.asm"

; =============================================================================
; SECTION 1b: 0xE9000 - 0xEFFFF (28 KB, CS = 0xE900) — Graphics LIO Implementation
; =============================================================================
section .lio_area follows=.basic_area align=1 vstart=0x0000
lio_area_start:
%include "lio_common.asm"
%include "lio_core.asm"
%include "lio_circle_paint.asm"
%include "lio_bitblt.asm"

%if ($ - $$) > LIO_AREA_SIZE
        %error "lio_area section exceeded 0x7000 bytes (28 KB)!"
%endif
        times   (LIO_AREA_SIZE - ($ - $$)) db 0xFF

; =============================================================================
; SECTION 1c: 0xF0000 - 0xF7FFF (32 KB, CS = 0xF000) — PRNG Noise Table & Tail
; =============================================================================
section .basic_tail follows=.lio_area align=1 vstart=0x0000
f000_noise_table:
%assign _prng 0x51423938
%rep F000_NOISE_TABLE_SIZE
        %assign _prng (_prng ^ ((_prng << 13) & 0xFFFFFFFF))
        %assign _prng (_prng ^ (_prng >> 17))
        %assign _prng (_prng ^ ((_prng << 5) & 0xFFFFFFFF))
        db      (_prng & 0xFF)
%endrep
f000_noise_table_end:

%if (f000_noise_table_end - f000_noise_table) != F000_NOISE_TABLE_SIZE
        %error "f000_noise_table size mismatch: expected 0x1000 (4096) bytes"
%endif

; Keep F400:0000 (+0x4000) and F520:018E (+0x538E) unused (0xFF)
%if ($ - $$) > BASIC_TAIL_SIZE
        %error "basic_tail section exceeded 0x8000 bytes (32 KB)!"
%endif
        times   (BASIC_TAIL_SIZE - ($ - $$)) db 0xFF

; =============================================================================
; SECTION 2: 0xF8000 - 0xFD7FF (22 KB, CS = 0xF800)
; =============================================================================
section .bios_f800 follows=.basic_tail align=1 vstart=0x0000
bios_f800_start:
%include "irq_handlers.asm"
%include "int1b_disk.asm"
%include "ext_rom_scan.asm"
%include "boot.asm"

; Pad up to PC-98 LIO vector table header at F800:1900 (physical 0xF9900 / F990:0000)
%if ($ - $$) > OFF_LIO_TABLE
        %error "bios_f800 pre-LIO code exceeded 0x1900 bytes!"
%endif
        times   (OFF_LIO_TABLE - ($ - $$)) db 0xFF

; F800:1900 (0xF9900 / F990:0000): PC-98 LIO Interrupt Vector Table Header
; Read by N88BASIC.EXE LIO loader at startup:
;   +0x00 (u16): Vector count (low byte AL = 17 = 0x11)
;   +0x02 (u16): Reserved (0x0000)
;   +0x04..0x47: 17 entries of (INT number:u16, trampoline offset in F990h:u16)
;   +0x48..0x9C: 17 x 5-byte `JMP FAR SEG_LIO:lio_xxx` trampolines (85 bytes)
lio_table_header:
        dw      17                              ; +0x00: 17 LIO vectors (INT A0h..AFh, INT CEh)
        dw      0x0000                          ; +0x02: Reserved
        dw      0x00A0, (lio_tramp_a0 - lio_table_header) ; INT A0h: GINIT
        dw      0x00A1, (lio_tramp_a1 - lio_table_header) ; INT A1h: GSCREEN
        dw      0x00A2, (lio_tramp_a2 - lio_table_header) ; INT A2h: GVIEW
        dw      0x00A3, (lio_tramp_a3 - lio_table_header) ; INT A3h: GCOLOR1
        dw      0x00A4, (lio_tramp_a4 - lio_table_header) ; INT A4h: GCOLOR2
        dw      0x00A5, (lio_tramp_a5 - lio_table_header) ; INT A5h: GCLS
        dw      0x00A6, (lio_tramp_a6 - lio_table_header) ; INT A6h: GPSET
        dw      0x00A7, (lio_tramp_a7 - lio_table_header) ; INT A7h: GLINE
        dw      0x00A8, (lio_tramp_a8 - lio_table_header) ; INT A8h: GCIRCLE
        dw      0x00A9, (lio_tramp_a9 - lio_table_header) ; INT A9h: GPAINT1
        dw      0x00AA, (lio_tramp_aa - lio_table_header) ; INT AAh: GPAINT2
        dw      0x00AB, (lio_tramp_ab - lio_table_header) ; INT ABh: GGET
        dw      0x00AC, (lio_tramp_ac - lio_table_header) ; INT ACh: GPUT1
        dw      0x00AD, (lio_tramp_ad - lio_table_header) ; INT ADh: GPUT2
        dw      0x00AE, (lio_tramp_ae - lio_table_header) ; INT AEh: GROLL
        dw      0x00AF, (lio_tramp_af - lio_table_header) ; INT AFh: GPOINT2
        dw      0x00CE, (lio_tramp_ce - lio_table_header) ; INT CEh: GCOPY

lio_tramp_a0:   jmp     SEG_LIO:lio_ginit
lio_tramp_a1:   jmp     SEG_LIO:lio_gscreen
lio_tramp_a2:   jmp     SEG_LIO:lio_gview
lio_tramp_a3:   jmp     SEG_LIO:lio_gcolor1
lio_tramp_a4:   jmp     SEG_LIO:lio_gcolor2
lio_tramp_a5:   jmp     SEG_LIO:lio_gcls
lio_tramp_a6:   jmp     SEG_LIO:lio_gpset
lio_tramp_a7:   jmp     SEG_LIO:lio_gline
lio_tramp_a8:   jmp     SEG_LIO:lio_gcircle
lio_tramp_a9:   jmp     SEG_LIO:lio_gpaint1
lio_tramp_aa:   jmp     SEG_LIO:lio_gpaint2
lio_tramp_ab:   jmp     SEG_LIO:lio_gget
lio_tramp_ac:   jmp     SEG_LIO:lio_gput1
lio_tramp_ad:   jmp     SEG_LIO:lio_gput2
lio_tramp_ae:   jmp     SEG_LIO:lio_groll
lio_tramp_af:   jmp     SEG_LIO:lio_gpoint2
lio_tramp_ce:   jmp     SEG_LIO:lio_gcopy

; BIOS INT handlers in the region after LIO (F800:194B..57FF)
%include "int18_crt_kbd.asm"
%include "int1c_rtc_timer.asm"
%include "int19_rs232.asm"
%include "int1a_prt_cmt.asm"
%include "int1f_ext.asm"

; Pad remainder of .bios_f800 (22 KB total) with 0xFF
%if ($ - $$) > BIOS_F800_SIZE
        %error "bios_f800 section exceeded 0x5800 bytes!"
%endif
        times   (BIOS_F800_SIZE - ($ - $$)) db 0xFF

; =============================================================================
; SECTION 3: 0xFD800 - 0xFFFFF (10 KB, CS = 0xFD80)
; =============================================================================
section .bios_fd80 follows=.bios_f800 align=1 vstart=0x0000
%include "entry.asm"
%include "tables.asm"

; Pad to clean-room BIOS ROM ID banner at FD80:27C0 (0xFFFC0)
%if ($ - $$) > OFF_BIOS_ID
        %error "bios_fd80 code/tables exceeded OFF_BIOS_ID (0x27C0)!"
%endif
        times   (OFF_BIOS_ID - ($ - $$)) db 0xFF

bios_rom_id:
        db      "QB-BIOS SYSTEM ROM v0.1 (CLEAN-ROOM)", 0

; Pad to hardware reset / shutdown vector at FD80:27F0 (FFFF:0000)
%if ($ - $$) > OFF_RESET_VECTOR
        %error "bios_fd80 ID exceeded OFF_RESET_VECTOR (0x27F0)!"
%endif
        times   (OFF_RESET_VECTOR - ($ - $$)) db 0xFF

bios_reset_vector:
        jmp     SEG_BIOS_FD80:bios_entry ; EA 00 00 80 FD
        db      "2026/12/27", 0xFF       ; Total 16 bytes -> reaches 0x2800

%if ($ - $$) != BIOS_FD80_SIZE
        %error "bios_fd80 section size mismatch: expected 0x2800 bytes"
%endif
