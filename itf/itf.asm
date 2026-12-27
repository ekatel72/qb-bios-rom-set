; =============================================================================
; QB-BIOS Rom Set - Initial Test Firmware (ITF) ROM (32 KB / 0xF8000-0xFFFFF)
; =============================================================================
; Clean-room 16-bit x86 PC-9801VX/UX compatible ITF ROM for QuteBee-Debug and
; real-ROM emulators (e.g. Neko Project II with `#undef BIOS_SIMULATE`).
;
; Memory layout (32,768 bytes / 0x8000, overlaid at 0xF8000-0xFFFFF when
; ITF bank is active via port 0x043D):
;   +0x0000 (F800:0000): Main ITF entry point (jumped to from FFFF:0000)
;   +0x7FC0 (F800:7FC0): Clean-room ROM identification banner
;   +0x7FF0 (FFFF:0000): Hardware reset vector (`JMP FAR F800:0000`)
;   Unused regions     : 0xFF (standard erased EPROM fill)
;
; Included modules:
;   - hw_init.asm      : NMI, DMAC, PIT, PIC, SysPort, KBD, GDC, CRTC, Palettes
;   - mem_check.asm    : 640KB base RAM clear, TVRAM/memsw protection,
;                        80286 protected-mode extended memory probe (0000:0401),
;                        BIOS work area pre-init, PiPo beep, status display
;   - bank_switch.asm  : 0000:04F8 trampoline (`OUT 043Dh, 12h; JMP FD80:0002`,
;                        or `JMP FFFF:0000` for external SHUT0=0 passthrough)
;
; Compatibility notes:
;   - Strictly 8086-compatible on all common paths (runs on NEC V30 & 80286+).
;   - 80286 instructions (LGDT/SMSW/LMSW) are strictly gated behind runtime
;     CPU detection (`PUSH SP` + port 0x42 bit 1).
;   - Uses `JMP FAR FD80:0002` in the 0000:04F8 trampoline for normal/warm
;     startup (the standard PC-9801 ITF->BIOS entry point, compatible with
;     real NEC BIOS ROMs, NP2 `biosfd80`, and clean-room `qb_bios.rom`), and
;     `JMP FAR FFFF:0000` only for external `SHUT0=0` shutdown passthrough.
; =============================================================================

        bits    16
        cpu     8086
        org     0x0000

ITF_ROM_SIZE            equ     0x8000
ITF_ID_OFFSET           equ     0x7FC0
ITF_RESET_VEC_OFFSET    equ     0x7FF0

ITF_SEG                 equ     0xF800
ITF_STACK_SEG           equ     0x0030
ITF_STACK_TOP           equ     0x00FE

; BIOS work area addresses (segment 0000h)
WA_EXPMMSZ              equ     0x0401  ; Extended memory size (128KB blocks)
WA_SHUT_SP              equ     0x0404  ; 80286 shutdown saved SP
WA_SHUT_SS              equ     0x0406  ; 80286 shutdown saved SS
WA_ITF_PM_SIG0          equ     0x0408  ; Internal ITF PM probe signature word 0
WA_ITF_PM_SIG1          equ     0x040A  ; Internal ITF PM probe signature word 1
WA_SYS_TYPE             equ     0x0480  ; System type flags (0x40=V30, 0x41=286)
WA_TRAMPOLINE           equ     0x04F8  ; 6-byte bank-switch trampoline
WA_BIOS_FLAG0           equ     0x0500  ; BIOS flag 0 (0x01)
WA_BIOS_FLAG1           equ     0x0501  ; BIOS flag 1 (clock/CPU/base mem)

; Internal signature written only while ITF itself performs PM memory probing
ITF_PM_SIG0_VAL         equ     0x4251  ; 'QB'
ITF_PM_SIG1_VAL         equ     0x4D50  ; 'PM'

; Temporary GDT location in low RAM during 80286 PM probe (zeroed immediately after)
ITF_TEMP_GDT_BASE       equ     0x0600
ITF_TEMP_GDTR_OFF       equ     0x0630

; TVRAM & battery-backed Memory Switch addresses (segment A000h)
TVRAM_SEG               equ     0xA000
TVRAM_CHAR_WORDS        equ     0x1000  ; A000:0000 - A000:1FFF (4096 words)
TVRAM_ATTR_START        equ     0x2000  ; A000:2000 - A000:3FDF (before MSW!)
TVRAM_ATTR_SAFE_WORDS   equ     0x0FF0  ; 4080 words (stops at 0x3FE0)
TVRAM_MSW_START         equ     0x3FE2  ; SW1 at A3FE2, stride 4 through A3FFE

; =============================================================================
; +0x0000 (F800:0000): Reset / Entry Point
; =============================================================================
itf_entry:
        cli
        cld

        ; Inspect System Port C (port 0x35) shutdown status flags:
        ;   bit 7 (0x80) = SHUT0 (0 => 80286 protected-mode shutdown return)
        ;   bit 5 (0x20) = SHUT1 (0 => warm reset / ITF already done -> BIOS)
        in      al, 0x35
        test    al, 0x80
        jz      .shut0_active
        test    al, 0x20
        jz      .warm_handoff_to_bios
        jmp     short .cold_boot_start

.shut0_active:
        ; Check if this shutdown reset belongs to our own 80286 PM memory probe
        xor     ax, ax
        mov     ds, ax
        cmp     word [WA_ITF_PM_SIG0], ITF_PM_SIG0_VAL
        jne     .shut0_external_bios
        cmp     word [WA_ITF_PM_SIG1], ITF_PM_SIG1_VAL
        jne     .shut0_external_bios

        ; Clear internal signature and resume ITF protected-mode probe in real mode
        mov     word [WA_ITF_PM_SIG0], 0x0000
        mov     word [WA_ITF_PM_SIG1], 0x0000
        mov     ss, [WA_SHUT_SS]
        mov     sp, [WA_SHUT_SP]
        retf

.shut0_external_bios:
        ; External 80286 shutdown reset (SHUT0=0) while ITF bank is active:
        ; preserve RAM & port 0x35, disable ITF bank, jump to BIOS FFFF:0000
        ; so BIOS ROM executes its own shutdown return path.
        jmp     itf_bank_switch_shutdown

.warm_handoff_to_bios:
        ; Warm reset (SHUT0=1, SHUT1=0): skip RAM clear, disable ITF bank,
        ; and enter BIOS initialization directly at FD80:0002.
        jmp     itf_bank_switch_warm

; -----------------------------------------------------------------------------
; Normal Cold / Soft Reset Initialization Sequence
; -----------------------------------------------------------------------------
.cold_boot_start:
        ; 1. Clear all 640 KB of conventional RAM (00000h - 9FFFFh) without
        ;    using the stack (return address held in BP).
        mov     bp, .after_base_clear
        jmp     mem_clear_conventional_ram

.after_base_clear:
        ; 2. Establish clean BIOS stack (0030:00FE) and zero data segment
        mov     ax, ITF_STACK_SEG
        mov     ss, ax
        mov     sp, ITF_STACK_TOP
        xor     ax, ax
        mov     ds, ax
        mov     es, ax

        ; 3. Initialize core PC-9801 hardware (NMI, DMAC, PIT, PIC, SysPort,
        ;    Printer, Keyboard 8251A, GDC, CRTC, Mode FF1/FF2, GRCG, Palettes)
        call    hw_init_all

        ; 4. Clear TVRAM (protecting A3FE0-A3FFF), validate/repair Memory Switch
        ;    if uninitialized or corrupted, and clear Graphics VRAM
        call    mem_init_vram_and_memsw

        ; 5. Show ITF banner on text screen
        call    itf_display_banner

        ; 6. Detect CPU (V30 vs 80286), verify base 640 KB RAM, and probe
        ;    extended RAM (on 80286+) recording 128 KB blocks in 0000:0401
        call    mem_detect_and_init_work_area

        ; 7. Display detected memory count on text screen
        call    itf_display_mem_summary

        ; 8. Play PC-9801 "PiPo" startup beep (2 kHz -> 1 kHz, obeying DIPSW)
        call    hw_play_pipo_beep

        ; 9. Hand off to system BIOS ROM (`bios.rom`) via 0000:04F8 trampoline:
        ;    set SHUT0=1 / SHUT1=0, disable ITF bank (0x043D <- 0x12),
        ;    and `JMP FAR FD80:0002`.
        jmp     itf_bank_switch_to_bios

; =============================================================================
; Include Submodules
; =============================================================================
%include "hw_init.asm"
%include "mem_check.asm"
%include "bank_switch.asm"

; =============================================================================
; Pad unused space up to +0x7FC0 with 0xFF
; =============================================================================
        times   (ITF_ID_OFFSET - ($ - $$)) db 0xFF

; =============================================================================
; +0x7FC0: Clean-room identification banner (no third-party copyright strings)
; =============================================================================
itf_rom_id:
        db      "QB-BIOS ITF ROM v0.1 (CLEAN-ROOM)", 0

; =============================================================================
; Pad unused space up to +0x7FF0 (FFFF:0000) with 0xFF
; =============================================================================
        times   (ITF_RESET_VEC_OFFSET - ($ - $$)) db 0xFF

; =============================================================================
; +0x7FF0 (FFFF:0000): Hardware Reset Vector
; =============================================================================
itf_reset_vector:
        jmp     ITF_SEG:itf_entry       ; EA 00 00 00 F8
        db      "2026/12/27", 0xFF      ; Build date / fill (total 16 bytes)

%if ($ - $$) != ITF_ROM_SIZE
        %error "qb_itf.rom size mismatch: expected exactly 0x8000 (32768) bytes"
%endif
