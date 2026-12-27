; =============================================================================
; QB-BIOS System ROM - Printer & CMT BIOS (bios/int1a_prt_cmt.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800).
;
; Phase 5 Step 5-4 minimal implementation of INT 1Ah:
;   AH=10h : Printer initialize (set PSTB high on port 0x46 -> AH=01h Ready)
;   AH=11h : Print 1 character AL (port 0x40 data + port 0x46 PSTB pulse -> AH=01h)
;   AH=12h : Sense printer status (returns AH=01h Ready)
;   AH=00h..06h (CMT): Safe non-blocking stub return
;
; Compatibility note:
;   NEC MS-DOS (3.3D / 5.00A) IO.SYS hooks INT 1Ah by executing `STI; PUSH DS;
;   PUSH DX` itself and far-jumping to `(original_int1a_off + 3)`. Therefore
;   `int1a_handler` MUST begin with those exact 3 bytes and exit via
;   `POP DX; POP DS; IRET`.
; =============================================================================

int1a_handler:
        sti                             ; +0 (1 byte)  \  Canonical 3-byte
        push    ds                      ; +1 (1 byte)   > PC-98 INT 1Ah
        push    dx                      ; +2 (1 byte)  /  hookable prologue

        cmp     ah, 0x10
        je      .prt_init
        cmp     ah, 0x11
        je      .prt_out
        cmp     ah, 0x12
        je      .prt_sense

        ; CMT or unknown function: safe return
        xor     ah, ah
        jmp     short .done

.prt_init:
        push    ax
        mov     al, 0x0F                ; Printer port C bit 7 = 1 (PSTB inactive)
        out     0x46, al
        out     0x5F, al
        pop     ax
        mov     ah, 0x01                ; Ready
        jmp     short .done

.prt_out:
        push    ax
        out     0x40, al                ; Latch character byte
        out     0x5F, al
        mov     al, 0x0E                ; PSTB low (strobe active)
        out     0x46, al
        out     0x5F, al
        mov     al, 0x0F                ; PSTB high (strobe inactive)
        out     0x46, al
        out     0x5F, al
        pop     ax
        mov     ah, 0x01                ; Printed OK / Ready
        jmp     short .done

.prt_sense:
        mov     ah, 0x01                ; Printer Ready

.done:
        pop     dx
        pop     ds
        iret
