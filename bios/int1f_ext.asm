; =============================================================================
; QB-BIOS System ROM - 80286 Extended Memory BIOS (bios/int1f_ext.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800).
;
; Phase 5 Step 5-4 implementation of INT 1Fh:
;   AH=90h : 80286 Protected-Mode Extended Memory Block Transfer
;            Input : ES:BX = 48-byte (6-entry) GDT supplied by caller:
;                              0x00: Dummy
;                              0x08: GDT descriptor (populated by BIOS)
;                              0x10: Source segment descriptor (caller)
;                              0x18: Destination segment descriptor (caller)
;                              0x20: BIOS CS descriptor (populated by BIOS)
;                              0x28: BIOS SS descriptor (populated by BIOS)
;                    CX    = transfer byte count (PC-98 INT 1Fh AH=90h uses bytes)
;            Output: CF=0, AH=00h on success; CF=1, AH=error on non-286 / failure
;            Preserves all caller registers except AH & FLAGS.CF.
;   Other AH values: safely return CF=1.
; =============================================================================

I1F_AX                  equ     0
I1F_BX                  equ     2
I1F_CX                  equ     4
I1F_DX                  equ     6
I1F_BP                  equ     8
I1F_ES                  equ     10
I1F_DI                  equ     12
I1F_SI                  equ     14
I1F_DS                  equ     16
I1F_FLAGS               equ     22

int1f_handler:
        cmp     ah, 0x90
        je      i1f_pm_block_copy

        ; Unsupported INT 1Fh function -> safely set caller CF = 1
        push    bp
        mov     bp, sp
        or      word [bp + 6], 0x0001
        pop     bp
        iret

; -----------------------------------------------------------------------------
; INT 1Fh AH=90h: 80286 Protected-Mode Extended Memory Block Transfer
; -----------------------------------------------------------------------------
i1f_pm_block_copy:
        push    ds
        push    si
        push    di
        push    es
        push    bp
        push    dx
        push    cx
        push    bx
        push    ax

        cld
        mov     bp, sp

        ; 1. Runtime 80286+ check (strictly 8086-safe):
        ;    On V30/8086, `PUSH SP` pushes SP-2 so popped AX != SP.
        push    sp
        pop     ax
        cmp     ax, sp
        jne     .err_not_286

        ; Zero byte count -> immediate success
        mov     cx, [bp + I1F_CX]
        or      cx, cx
        jz      .ret_ok

        ; 2. Disable interrupts & enable A20 line (24-bit addressing).
        ;    Note: On PC-9801 80286 machines, the subsequent `OUT 0xF0, 0`
        ;    shutdown reset naturally returns A20 to OFF (masked), which PC-98
        ;    XMS drivers rely on as the canonical A20-disable mechanism.
        cli
        xor     al, al
        out     0xF2, al
        out     0x5F, al

        ; 3. Populate BIOS slots in caller's GDT at ES:BX
        ;    Caller ES = [bp + I1F_ES], Caller BX = [bp + I1F_BX]
        mov     es, [bp + I1F_ES]
        mov     bx, [bp + I1F_BX]

        ; Compute 24-bit physical base of GDT = (ES << 4) + BX
        mov     ax, es
        mov     cl, 4
        shl     ax, cl                  ; AX = base[15:0]
        mov     dx, es
        shr     dx, cl
        shr     dx, cl
        shr     dx, cl                  ; DL = base[19:16]
        add     ax, bx
        adc     dl, 0
        and     dl, 0x0F

        ; Slot 0x08: 6-byte GDTR (limit=0x002F, base24=DL:AX) for LGDT [es:bx+8]
        mov     word [es:bx + 0x08], 0x002F
        mov     [es:bx + 0x0A], ax
        mov     [es:bx + 0x0C], dl
        mov     byte [es:bx + 0x0D], 0x00

        ; Slot 0x20: BIOS Code Segment (base = 0x0F8000, limit = 0xFFFF, R/X Ring 0)
        mov     word [es:bx + 0x20], 0xFFFF
        mov     word [es:bx + 0x22], 0x8000
        mov     byte [es:bx + 0x24], 0x0F
        mov     byte [es:bx + 0x25], 0x9A
        mov     word [es:bx + 0x26], 0x0000

        ; Slot 0x28: BIOS Stack Segment (base = SS << 4, limit = 0xFFFF, R/W Ring 0)
        mov     ax, ss
        mov     cl, 4
        shl     ax, cl
        mov     dx, ss
        shr     dx, cl
        shr     dx, cl
        shr     dx, cl
        and     dl, 0x0F
        mov     word [es:bx + 0x28], 0xFFFF
        mov     [es:bx + 0x2A], ax
        mov     [es:bx + 0x2C], dl
        mov     byte [es:bx + 0x2D], 0x92
        mov     word [es:bx + 0x2E], 0x0000

        ; 4. Prepare 80286 shutdown return frame (CS:IP -> F800:.pm_resume)
        ;    Save SS:SP in 0000:0404..0407 and set SHUT0 = 0 (port 0x37 <- 0x0E)
        xor     ax, ax
        mov     ds, ax
        mov     ax, cs
        push    ax
        mov     ax, .pm_resume
        push    ax
        mov     [WA_SHUT_SP], sp
        mov     [WA_SHUT_SS], ss

        mov     al, 0x0E                ; Port 0x35 bit 7 = 0 (SHUT0 active)
        out     0x37, al

        ; Reload transfer count CX before switching to Protected Mode
        mov     cx, [bp + I1F_CX]

        cpu     286
        ; 5. Load GDTR from [ES:BX+8] and enter 80286 Protected Mode
        lgdt    [es:bx + 0x08]
        smsw    ax
        or      ax, 0x0001              ; PE = 1
        lmsw    ax
        jmp     0x0020:.in_pm

.in_pm:
        ; Executing in 80286 Protected Mode (CS = 0x0020 -> base 0x0F8000)
        mov     ax, 0x0028              ; BIOS Stack segment
        mov     ss, ax
        mov     ax, 0x0010              ; Caller Source descriptor
        mov     ds, ax
        mov     ax, 0x0018              ; Caller Destination descriptor
        mov     es, ax

        xor     si, si
        xor     di, di
        shr     cx, 1                   ; Word count (CF = odd byte flag)
        rep     movsw
        jnc     .copy_done
        movsb
.copy_done:
        ; Trigger 80286 CPU-only reset to return cleanly to Real Mode
        xor     al, al
        out     0xF0, al
        hlt
        jmp     short $
        cpu     8086

; Real-mode resume point reached via bios_entry SHUT0=0 RETF
; Note: 80286 CPU reset zeroes GP registers (including BP), while `bios_entry`
; restores SS:SP and pops the CS:IP frame, so SP points right back to I1F_AX.
.pm_resume:
        cli
        cld
        mov     bp, sp                  ; Re-establish frame pointer after CPU reset
        ; Clear saved shutdown pointer (A20 remains OFF after CPU reset, matching PC-98 hardware)
        xor     ax, ax
        mov     ds, ax
        mov     word [WA_SHUT_SP], 0x0000
        mov     word [WA_SHUT_SS], 0x0000

.ret_ok:
        mov     byte [bp + I1F_AX + 1], 0x00 ; AH = 00h (success)
        and     word [bp + I1F_FLAGS], 0xFFFE ; CF = 0
        jmp     short .ret_common

.err_not_286:
        mov     byte [bp + I1F_AX + 1], 0x03 ; Error (not 80286)
        or      word [bp + I1F_FLAGS], 0x0001 ; CF = 1

.ret_common:
        pop     ax
        pop     bx
        pop     cx
        pop     dx
        pop     bp
        pop     es
        pop     di
        pop     si
        pop     ds
        iret
