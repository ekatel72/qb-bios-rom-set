; =============================================================================
; QB-BIOS System ROM - C-Bus Expansion ROM Scanner (bios/ext_rom_scan.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800).
;
; Scans physical 0xD0000 - 0xDFFFF in 4 KB (0x0100 segment) increments (16 slots:
; D000h..DF00h) for PC-9801 expansion ROMs carrying signature `55 AA` at +0x0009.
;
; Standard PC-9801 expansion ROM initialization protocol:
;   - Note: 0xCC000 (Sound ROM) is NOT part of the 0xD0000-0xDFFFF `55 AA` scan.
;   - Pass 1 (+0x000C): `CALL FAR seg:000C` with DS=0000, BX=04D0h + slot_idx.
;                       Expansion ROM stores its board ID at [0000:BX] (e.g. 0xD9 for SASI).
;   - Pass 2 (+0x000F): `CALL FAR seg:000F` with DS=0000.
;                       Expansion ROM installs IRQ vector (e.g. INT 11h), registers its
;                       segment high byte in 0000:04B0..04BF, and initializes via INT 1Bh.
;   - Pass 3 (+0x0012): `CALL FAR seg:0012` with DS=0000 (post-init hook).
;
; If SASI (ID 0xD9 or 0000:04B0 != 0) is detected, IRQ9 (Slave PIC bit 1) is
; automatically unmasked so SASI interrupts work cleanly.
; =============================================================================

; -----------------------------------------------------------------------------
; ext_rom_scan_all (FAR): Scan D000h..DF00h and initialize all expansion ROMs
; -----------------------------------------------------------------------------
ext_rom_scan_all:
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    di
        push    bp
        push    ds
        push    es

        xor     ax, ax
        mov     ds, ax

        mov     cx, 0xD000              ; Current 4 KB segment (D000..DF00)
        xor     si, si                  ; Slot index 0..15

.scan_loop:
        mov     es, cx
        cmp     word [es:0x0009], 0xAA55 ; Little-endian bytes 55 AA at +0x09
        jne     .next_slot

        ; --- Valid PC-98 expansion ROM detected at segment CX ---
        ; Pass 1: CALL FAR CX:000C (ID probe; DS=0000, BX=04D0h+slot)
        push    cx
        push    si
        xor     ax, ax
        mov     ds, ax
        mov     bx, WA_EXT_ROM_ID
        add     bx, si
        mov     word [WA_EXT_JMP_OFF], 0x000C
        mov     [WA_EXT_JMP_SEG], cx
        call    far [WA_EXT_JMP_OFF]
        pop     si
        pop     cx

        ; Pass 2: CALL FAR CX:000F (board/driver init; DS=0000)
        push    cx
        push    si
        xor     ax, ax
        mov     ds, ax
        mov     word [WA_EXT_JMP_OFF], 0x000F
        mov     [WA_EXT_JMP_SEG], cx
        call    far [WA_EXT_JMP_OFF]
        pop     si
        pop     cx

        ; Pass 3: CALL FAR CX:0012 (secondary init; DS=0000)
        push    cx
        push    si
        xor     ax, ax
        mov     ds, ax
        mov     word [WA_EXT_JMP_OFF], 0x0012
        mov     [WA_EXT_JMP_SEG], cx
        call    far [WA_EXT_JMP_OFF]
        pop     si
        pop     cx

        ; Advance past ROM length indicated at +0x0B (in 2 KB units; min 4 KB = 1 slot)
        mov     es, cx
        xor     ax, ax
        mov     al, [es:0x000B]
        cmp     al, 2
        jbe     .next_slot
        ; Convert 2 KB units to 4 KB slots: (al + 1) >> 1
        inc     ax
        shr     ax, 1
        mov     bx, ax
        add     si, bx
        xchg    bl, bh                  ; BX = slots * 0x0100 segments (preserves CX)
        add     cx, bx
        cmp     si, 16
        jb      .scan_loop
        jmp     short .scan_done

.next_slot:
        inc     si
        add     cx, 0x0100              ; Next 4 KB block
        cmp     si, 16
        jb      .scan_loop

.scan_done:
        ; If any SASI expansion ROM registered itself (0000:04B0 or 0000:04B8 != 0),
        ; unmask IRQ9 (Slave PIC bit 1) so SASI hardware interrupts can be serviced.
        xor     ax, ax
        mov     ds, ax
        mov     al, [WA_DISK_EXT_SEG + 0]
        or      al, [WA_DISK_EXT_SEG + 8]
        jz      .no_sasi_irq
        in      al, 0x0A
        and     al, 0xFD                ; Clear bit 1 -> unmask IRQ9
        out     0x0A, al
        out     0x5F, al
.no_sasi_irq:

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
