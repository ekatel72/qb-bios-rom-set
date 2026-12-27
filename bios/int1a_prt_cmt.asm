; =============================================================================
; QB-BIOS System ROM - Printer & CMT BIOS (bios/int1a_prt_cmt.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800).
;
; Clean-room implementation of INT 1Ah:
;   AH=10h : Printer initialize (set PSTB high on port 0x46 -> AH=01h Ready)
;   AH=11h : Print 1 character AL (port 0x40 data + port 0x46 PSTB pulse -> AH=01h)
;   AH=12h : Sense printer status (returns AH=01h Ready)
;   AH=00h..06h (CMT): Safe non-blocking stub return
;
; Compatibility note:
;   When MEMB_BIOS_FLAG0 (0000:0500) bit 0 is set, NEC MS-DOS (3.3D / 5.00A)
;   IO.SYS hooks INT 1Ah by executing `STI; PUSH DS; PUSH DX` itself and
;   far-jumping to `(original_int1a_off + 0x19)` (the Printer BIOS entry point
;   immediately following the 25-byte CMT dispatch prologue). Therefore:
;     - `int1a_handler + 0x00` MUST begin with `STI; PUSH DS; PUSH DX` (`FB 1E 52`)
;     - `int1a_handler + 0x19` MUST be the Printer BIOS entry point
;     - Both paths exit via `POP DX; POP DS; IRET`.
; =============================================================================

int1a_handler:
        sti                             ; +0x00 (1B) \  Canonical 3-byte
        push    ds                      ; +0x01 (1B)  > PC-98 INT 1Ah
        push    dx                      ; +0x02 (1B) /  prologue

        ; If AH bit 4 is set (AH >= 10h: Printer BIOS), jump to +0x19.
        test    ah, 0x10                ; +0x03 (3B)
        jnz     .prt_entry              ; +0x06 (2B)

        ; CMT functions (AH=00h..06h): safe non-blocking stub
        cmp     ah, 0x04
        je      .cmt_sense
        xor     ah, ah
        jmp     short .cmt_done
.cmt_sense:
        mov     ah, 0x02                ; Tape not ready / no data
.cmt_done:
        pop     dx
        pop     ds
        iret

        ; Pad CMT prologue to exactly +0x19 bytes so MS-DOS IO.SYS
        ; `orig_int1a_off + 0x19` lands directly on `.prt_entry`.
%if ($ - int1a_handler) > 0x19
        %error "int1a_handler CMT prologue exceeded 0x19 bytes!"
%endif
        times   (0x19 - ($ - int1a_handler)) nop

.prt_entry:
        ; +0x19: Printer BIOS entry (DS & DX already pushed on stack)
        mov     dl, ah
        and     dl, 0x0F
        cmp     dl, 0x00
        je      .prt_init_or_block
        cmp     dl, 0x01
        je      .prt_out
        cmp     dl, 0x02
        je      .prt_sense

        xor     ah, ah
        jmp     short .done

.prt_init_or_block:
        cmp     ah, 0x30
        je      .prt_block
        ; AH=10h: Printer initialize
        push    ax
        mov     al, 0x0D                ; Printer F/F set
        out     0x37, al
        out     0x5F, al
        mov     al, 0x82                ; Printer 8255 reset
        out     0x46, al
        out     0x5F, al
        mov     al, 0x0F                ; PSTB high (inactive)
        out     0x46, al
        out     0x5F, al
        mov     al, 0x0C                ; Printer F/F clear
        out     0x37, al
        out     0x5F, al
        pop     ax
        mov     ah, 0x01                ; Ready
        jmp     short .done

.prt_block:
        ; AH=30h: Print CX bytes from ES:BX
        or      cx, cx
        jz      .prt_busy
        push    bx
        push    cx
.blk_loop:
        mov     al, [es:bx]
        out     0x40, al
        out     0x5F, al
        mov     al, 0x0E
        out     0x46, al
        out     0x5F, al
        mov     al, 0x0F
        out     0x46, al
        out     0x5F, al
        inc     bx
        loop    .blk_loop
        pop     cx
        pop     bx
        xor     ah, ah                  ; AH=00h block print OK
        jmp     short .done
.prt_busy:
        mov     ah, 0x02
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
