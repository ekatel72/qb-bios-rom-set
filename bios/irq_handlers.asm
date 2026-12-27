; =============================================================================
; QB-BIOS System ROM - Hardware IRQ & Exception Handlers (bios/irq_handlers.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800).
;
; Implements:
;   - int_dummy_iret : Safe default IRET for unused exceptions/software INTs
;   - int02_nmi      : NMI handler (safe IRET)
;   - int08_irq0_pit : IRQ0 interval timer countdown + Master EOI
;   - int09_irq1_kbd : IRQ1 keyboard USART drain + Master EOI (Phase 5 expands)
;   - int12_irq10_fd2: IRQ10 640 KB FDC completion + Slave/Master EOI
;   - int13_irq11_fd1: IRQ11 1 MB FDC completion + Slave/Master EOI
;   - int_irq_m_eoi  : Generic Master PIC IRQ EOI handler
;   - int_irq_s_eoi  : Generic Slave PIC IRQ EOI handler
; =============================================================================

; -----------------------------------------------------------------------------
; Default Safe IRET & NMI
; -----------------------------------------------------------------------------
int_dummy_iret:
int02_nmi:
        iret

; -----------------------------------------------------------------------------
; INT 08h (IRQ0): PIT Interval Timer
; -----------------------------------------------------------------------------
int08_irq0_pit:
        push    ax
        push    ds
        xor     ax, ax
        mov     ds, ax

        mov     ax, [WA_TIMER_CNT]
        or      ax, ax
        jz      .eoi
        dec     ax
        mov     [WA_TIMER_CNT], ax
        jnz     .eoi

        ; Send Master EOI before invoking INT 07h callback
        mov     al, 0x20
        out     0x00, al
        int     0x07
        pop     ds
        pop     ax
        iret

.eoi:
        mov     al, 0x20
        out     0x00, al
        pop     ds
        pop     ax
        iret

; -----------------------------------------------------------------------------
; INT 09h (IRQ1): Keyboard 8251A USART (minimal drain for Phase 4; Phase 5 expands)
; -----------------------------------------------------------------------------
int09_irq1_kbd:
        push    ax
        in      al, 0x41                ; Drain received scancode from 8251A
        mov     al, 0x20                ; Master PIC EOI
        out     0x00, al
        pop     ax
        iret

; -----------------------------------------------------------------------------
; INT 12h (IRQ10): 640 KB (2DD) FDC Interrupt Handler
; -----------------------------------------------------------------------------
int12_irq10_fd2:
        push    ax
        push    cx
        push    dx
        push    ds

        xor     ax, ax
        mov     ds, ax

        ; Check uPD765A MSR (port 0xC8) bit 4 (CB: Command Busy).
        ; - If CB == 1: Read/Write/Format/ReadID result phase is pending; do NOT
        ;   issue Sense Interrupt Status (main INT 1Bh loop reads the 7 bytes).
        ; - If CB == 0: Seek / Recalibrate completed; issue Sense Interrupt Status
        ;   (0x08) to acknowledge the interrupt and store ST0/PCN.
        in      al, 0xC8
        test    al, 0x10
        jnz     .flag_done

        mov     dx, 0x00C8              ; MSR port = 0xC8, Data port = 0xCA
        call    irq_fdc_sense_int
        mov     [WA_DISK_RESULT + 8], al ; Store ST0 in 640KB result slot
        mov     [WA_DISK_RESULT + 9], ah ; Store PCN

.flag_done:
        or      byte [WA_DISK_INTL], 0x04 ; Mark 640KB FDC interrupt received

        ; Slave PIC EOI (port 0x08); send Master EOI only if Slave ISR == 0
        mov     al, 0x20
        out     0x08, al
        mov     al, 0x0B                ; Read Slave ISR
        out     0x08, al
        in      al, 0x08
        or      al, al
        jnz     .done
        mov     al, 0x20
        out     0x00, al
.done:
        pop     ds
        pop     dx
        pop     cx
        pop     ax
        iret

; -----------------------------------------------------------------------------
; INT 13h (IRQ11): 1 MB (2HD / 1.44 MB) FDC Interrupt Handler
; -----------------------------------------------------------------------------
int13_irq11_fd1:
        push    ax
        push    cx
        push    dx
        push    ds

        xor     ax, ax
        mov     ds, ax

        ; Check uPD765A MSR (port 0x90) bit 4 (CB: Command Busy)
        in      al, 0x90
        test    al, 0x10
        jnz     .flag_done

        mov     dx, 0x0090              ; MSR port = 0x90, Data port = 0x92
        call    irq_fdc_sense_int
        mov     [WA_DISK_RESULT + 0], al ; Store ST0 in 1MB result slot
        mov     [WA_DISK_RESULT + 1], ah ; Store PCN

.flag_done:
        or      byte [WA_DISK_INTL], 0x08 ; Mark 1MB FDC interrupt received

        ; Slave PIC EOI + conditional Master EOI
        mov     al, 0x20
        out     0x08, al
        mov     al, 0x0B                ; Read Slave ISR
        out     0x08, al
        in      al, 0x08
        or      al, al
        jnz     .done
        mov     al, 0x20
        out     0x00, al
.done:
        pop     ds
        pop     dx
        pop     cx
        pop     ax
        iret

; -----------------------------------------------------------------------------
; Helper: Issue Sense Interrupt Status (0x08) to uPD765A
; Input : DX = MSR port (0x90 or 0xC8; Data port = DX + 2)
; Output: AL = ST0, AH = PCN (0x80 if invalid/not pending)
; -----------------------------------------------------------------------------
irq_fdc_sense_int:
        push    bx
        mov     bx, dx
        add     bx, 2                   ; BX = Data port

        ; Wait for RQM=1, DIO=0
        mov     cx, 0x2000
.wait_w:
        in      al, dx
        and     al, 0xC0
        cmp     al, 0x80
        je      .send_cmd
        loop    .wait_w
        mov     ax, 0x0080
        pop     bx
        ret

.send_cmd:
        mov     al, 0x08                ; Sense Interrupt Status
        xchg    dx, bx
        out     dx, al
        xchg    dx, bx

        ; Read ST0
        mov     cx, 0x2000
.wait_r1:
        in      al, dx
        and     al, 0xC0
        cmp     al, 0xC0
        je      .read_st0
        loop    .wait_r1
        mov     ax, 0x0080
        pop     bx
        ret

.read_st0:
        xchg    dx, bx
        in      al, dx                  ; AL = ST0
        xchg    dx, bx
        mov     ah, al
        cmp     al, 0x80                ; Invalid command => no PCN byte follows
        je      .no_pcn

        ; Read PCN
        mov     cx, 0x2000
.wait_r2:
        in      al, dx
        and     al, 0xC0
        cmp     al, 0xC0
        je      .read_pcn
        loop    .wait_r2
        mov     al, ah
        xor     ah, ah
        pop     bx
        ret

.read_pcn:
        xchg    dx, bx
        in      al, dx                  ; AL = PCN
        xchg    dx, bx
        xchg    al, ah                  ; AL = ST0, AH = PCN
        pop     bx
        ret

.no_pcn:
        xor     ah, ah                  ; AL = 0x80, AH = 0
        pop     bx
        ret

; -----------------------------------------------------------------------------
; Generic Master / Slave PIC EOI Handlers
; -----------------------------------------------------------------------------
int_irq_m_eoi:
        push    ax
        mov     al, 0x20
        out     0x00, al
        pop     ax
        iret

int_irq_s_eoi:
        push    ax
        mov     al, 0x20
        out     0x08, al
        mov     al, 0x0B
        out     0x08, al
        in      al, 0x08
        or      al, al
        jnz     .done
        mov     al, 0x20
        out     0x00, al
.done:
        pop     ax
        iret
