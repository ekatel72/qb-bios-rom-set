; =============================================================================
; QB-BIOS ITF - BIOS Bank Switch Trampoline Module (itf/bank_switch.asm)
; =============================================================================
; Installs the 6-byte bank-switch trampoline at 0000:04F8:
;   0000:04F8: EE             OUT DX, AL             ; DX=043Dh, AL=12h -> ITF OFF
;   0000:04F9: EA <off> <seg> JMP FAR <seg>:<off>    ; Enter BIOS ROM
;
; Entry points:
;   1. `itf_bank_switch_to_bios` (normal cold/soft reset completion):
;      - Sets BEEP mute, SHUT0=1, SHUT1=0, SS:SP=0030:00FE, DS=0000.
;      - Uses `JMP FAR FD80:0002` (standard PC-9801 ITF->BIOS entry point).
;        Note: Real NEC `bios_ux.rom` at `FFFF:0000` (`FD80:0000`) checks only
;        SHUT0 (bit 7) and re-enables ITF bank whenever SHUT0=1, so entering
;        `FFFF:0000` with SHUT0=1 would loop back to ITF. Jumping to `FD80:0002`
;        works cleanly with real NEC BIOS ROMs, NP2 `biosfd80`, and Phase 4
;        `qb_bios.rom`.
;   2. `itf_bank_switch_warm` (SHUT0=1, SHUT1=0 warm handoff):
;      - Preserves RAM & port 0x35 flags, disables ITF bank, jumps to `FD80:0002`.
;   3. `itf_bank_switch_shutdown` (external SHUT0=0 shutdown passthrough):
;      - Preserves RAM & port 0x35 flags, disables ITF bank, jumps to `FFFF:0000`
;        so BIOS ROM executes its 80286 shutdown return (`0000:0404` -> RETF).
; =============================================================================

itf_bank_switch_to_bios:
        cli
        cld

        ; Mute BEEP (bit 3 = 1), set SHUT0 = 1 (bit 7 = 1), clear SHUT1 = 0 (bit 5 = 0)
        mov     al, 0x07
        out     0x37, al
        mov     al, 0x0F
        out     0x37, al
        mov     al, 0x0A
        out     0x37, al

        ; Set canonical BIOS stack
        mov     ax, ITF_STACK_SEG
        mov     ss, ax
        mov     sp, ITF_STACK_TOP

itf_bank_switch_warm:
        cli
        cld
        xor     ax, ax
        mov     ds, ax

        ; Trampoline: OUT DX, AL ; JMP FAR FD80:0002
        mov     word [WA_TRAMPOLINE + 0], 0xEAEE
        mov     word [WA_TRAMPOLINE + 2], 0x0002
        mov     word [WA_TRAMPOLINE + 4], 0xFD80

        mov     dx, 0x043D              ; NEC ITF bank control port
        mov     al, 0x12                ; Disable ITF bank -> enable bios.rom
        jmp     0x0000:WA_TRAMPOLINE

itf_bank_switch_shutdown:
        cli
        cld
        xor     ax, ax
        mov     ds, ax

        ; Trampoline: OUT DX, AL ; JMP FAR FFFF:0000 (BIOS shutdown vector)
        mov     word [WA_TRAMPOLINE + 0], 0xEAEE
        mov     word [WA_TRAMPOLINE + 2], 0x0000
        mov     word [WA_TRAMPOLINE + 4], 0xFFFF

        mov     dx, 0x043D
        mov     al, 0x12
        jmp     0x0000:WA_TRAMPOLINE
