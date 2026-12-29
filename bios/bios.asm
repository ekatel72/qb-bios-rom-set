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
;   [Section 1: .basic_area]  ROM+0x00000..0x0FFFF (0xE8000-0xF7FFF, 64 KB)
;     - CS=0xE800 addressing (`vstart=0x0000`)
;     - E800:0000: INT 1Eh boot-failure message handler
;     - E800:0200: Clean-room QB-BIOS ROM header
;     - E800:0DD8: 55-byte copyright placeholder (`<-- Copyright is here ...>`)
;     - F000:0000..0FFF (ROM+0x08000..0x08FFF): 4 KB clean-room deterministic
;                  PRNG table (data-only; for PC-98 games that read F000:0000
;                  ROM bytes as a noise/RNG source, e.g. BEEP noise SEs)
;     - Remaining area (including F400:0000, F520:018E): 0xFF pad
;
;   [Section 2: .bios_f800]   ROM+0x10000..0x157FF (0xF8000-0xFD7FF, 22 KB)
;     - CS=0xF800 addressing (`vstart=0x0000`)
;     - F800:0000..18FF: BIOS runtime handlers (IRQ, INT 1Bh, ext ROM, boot)
;     - F800:1900..194A: PC-98 LIO vector table header (F990:0000) & safe IRET stub
;     - F800:194B..57FF: BIOS INT 18h/19h/1Ah/1Ch/1Fh handlers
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
BASIC_AREA_SIZE         equ     0x10000 ; 64 KB (0xE8000-0xF7FFF)
BIOS_F800_SIZE          equ     0x5800  ; 22 KB (0xF8000-0xFD7FF)
BIOS_FD80_SIZE          equ     0x2800  ; 10 KB (0xFD800-0xFFFFF)

SEG_BASIC               equ     0xE800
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
WA_KEY_TBL_PTR          equ     0x05C6  ; Far pointer to key table (FD80:0E00)
WA_F2DD_PTR             equ     0x05CC  ; Far pointer to 2DD param table (FD80:1AD7)
WA_F2HD_PTR             equ     0x05F8  ; Far pointer to 2HD param table (FD80:1AAF)

; =============================================================================
; SECTION 1: 0xE8000 - 0xF7FFF (64 KB, CS = 0xE800)
; =============================================================================
section .basic_area vstart=0x0000
%include "basic_stub.asm"

; =============================================================================
; SECTION 2: 0xF8000 - 0xFD7FF (22 KB, CS = 0xF800)
; =============================================================================
section .bios_f800 follows=.basic_area align=1 vstart=0x0000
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
;   +0x04..0x47: 17 entries of (INT number:u16, handler offset in F990h:u16)
;   +0x48..    : Phase 1 safe IRET stub (returns AH=00h OK)
lio_table_header:
        dw      17                      ; +0x00: 17 LIO vectors (INT A0h..AFh, INT CEh)
        dw      0x0000                  ; +0x02: Reserved
        dw      0x00A0, lio_stub_off    ; INT A0h: GINIT
        dw      0x00A1, lio_stub_off    ; INT A1h: GSCREEN
        dw      0x00A2, lio_stub_off    ; INT A2h: GVIEW
        dw      0x00A3, lio_stub_off    ; INT A3h: GCOLOR1
        dw      0x00A4, lio_stub_off    ; INT A4h: GCOLOR2
        dw      0x00A5, lio_stub_off    ; INT A5h: GCLS
        dw      0x00A6, lio_stub_off    ; INT A6h: GPSET
        dw      0x00A7, lio_stub_off    ; INT A7h: GLINE
        dw      0x00A8, lio_stub_off    ; INT A8h: GCIRCLE
        dw      0x00A9, lio_stub_off    ; INT A9h: GPAINT1
        dw      0x00AA, lio_stub_off    ; INT AAh: GPAINT2
        dw      0x00AB, lio_stub_off    ; INT ABh: GGET
        dw      0x00AC, lio_stub_off    ; INT ACh: GPUT1
        dw      0x00AD, lio_stub_off    ; INT ADh: GPUT2
        dw      0x00AE, lio_stub_off    ; INT AEh: GROLL
        dw      0x00AF, lio_stub_off    ; INT AFh: GPOINT2
        dw      0x00CE, lio_stub_off    ; INT CEh: GCOPY

lio_stub_off            equ     ($ - lio_table_header)
lio_stub_iret:
        xor     ax, ax                  ; Return AH=00h (OK), AL=00h
        iret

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
