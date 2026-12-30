; =============================================================================
; QB-BIOS System ROM - Hardware IRQ & Exception Handlers (bios/irq_handlers.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800).
;
; Implements:
;   - int_dummy_iret : Safe default IRET for unused exceptions/software INTs
;   - int02_nmi      : NMI handler (safe IRET)
;   - int08_irq0_pit : IRQ0 interval timer countdown + INT 07h + Master EOI
;   - int09_irq1_kbd : IRQ1 8251A keyboard scancode -> bitmap, shift state,
;                      FD80:0E00 lookup, ring buffer (0000:0502-0527),
;                      STOP (INT 06h) / COPY (INT 05h), Master EOI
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
; Decrements 16-bit [WA_TIMER_CNT] before zero-check so CX=0 counts 65,536 ticks.
; Guards INT 07h callback against re-entrancy (WA_TIMER_FLAGS bit 2) when a
; continuous callback enables interrupts and runs longer than one interval.
; -----------------------------------------------------------------------------
int08_irq0_pit:
        push    ax
        push    ds
        xor     ax, ax
        mov     ds, ax

        test    byte [WA_TIMER_FLAGS], 0x01 ; Timer armed?
        jz      .eoi

        dec     word [WA_TIMER_CNT]     ; CX=0 -> 0xFFFF -> ... -> 0 (65536 ticks)
        jnz     .eoi

        ; Countdown expired: reload if continuous (bit 1), else disarm & mask IRQ0
        test    byte [WA_TIMER_FLAGS], 0x02
        jz      .oneshot_done
        mov     ax, [WA_TIMER_RELOAD]
        mov     [WA_TIMER_CNT], ax
        jmp     short .chk_reenter

.oneshot_done:
        and     byte [WA_TIMER_FLAGS], 0xFE ; Disarm one-shot timer
        in      al, 0x02
        or      al, 0x01                ; Mask IRQ0 after one-shot completes
        out     0x02, al

.chk_reenter:
        ; Prevent nested INT 07h re-entrancy if previous callback is still running
        test    byte [WA_TIMER_FLAGS], 0x04
        jnz     .eoi

        or      byte [WA_TIMER_FLAGS], 0x04 ; Mark callback active
        mov     al, 0x20                ; Master PIC EOI before user callback
        out     0x00, al

        ; Preserve remaining caller registers across user INT 07h callback
        push    bx
        push    cx
        push    dx
        push    si
        push    di
        push    bp
        push    es
        int     0x07
        cli
        xor     ax, ax
        mov     ds, ax
        and     byte [WA_TIMER_FLAGS], 0xFB ; Clear callback-active guard bit
        pop     es
        pop     bp
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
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
; INT 09h (IRQ1): Keyboard 8251A USART Interrupt Handler
; -----------------------------------------------------------------------------
; Reads 1-byte scancode from port 0x41:
;   bit 7 == 0: Make (key press)
;   bit 7 == 1: Break (key release)
; Updates:
;   - 0000:052A..0539: 128-bit key pressed bitmap
;   - 0000:053A      : Shift flags (bit0=SHIFT, 1=CAPS, 2=KANA, 3=GRPH, 4=CTRL)
;   - 0000:0502..0521: 16-entry ring buffer (lo=char, hi=scancode)
;   - 0000:0524/0526/0528: head, tail, count
; Dispatches STOP (0x60 -> INT 06h) and COPY (0x61 -> INT 05h).
; -----------------------------------------------------------------------------
int09_irq1_kbd:
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    di
        push    bp
        push    ds
        push    es

        cld
        xor     ax, ax
        mov     ds, ax

        in      al, 0x41                ; Read scancode from 8251A
        mov     bl, al
        and     bl, 0x7F                ; BL = key code 0x00..0x7F
        mov     bh, al
        and     bh, 0x80                ; BH = 0x00 (Make) or 0x80 (Break)

        ; 1. Update 16-byte key press bitmap at 0000:052A..0539
        mov     si, bx
        and     si, 0x007F
        mov     cl, 3
        shr     si, cl                  ; SI = byte index 0..15
        mov     cl, bl
        and     cl, 0x07                ; CL = bit index 0..7
        mov     al, 1
        shl     al, cl                  ; AL = bit mask
        or      bh, bh
        jnz     .bitmap_break
        or      [WA_KB_BITMAP + si], al
        jmp     short .check_modifiers
.bitmap_break:
        not     al
        and     [WA_KB_BITMAP + si], al

.check_modifiers:
        ; 2. Check modifier keys (0x70=SHIFT, 0x71=CAPS, 0x72=KANA, 0x73=GRPH, 0x74=CTRL)
        cmp     bl, 0x70
        jb      .not_modifier
        cmp     bl, 0x74
        ja      .eoi_near               ; Ignore 0x75..0x7F

        mov     cl, bl
        sub     cl, 0x70                ; Bit 0..4
        mov     al, 1
        shl     al, cl
        or      bh, bh
        jnz     .mod_break
        or      [WA_KB_SHIFT], al
        jmp     .eoi
.mod_break:
        not     al
        and     [WA_KB_SHIFT], al
.eoi_near:
        jmp     .eoi

.not_modifier:
        ; Ignore Break events for non-modifier keys
        or      bh, bh
        jnz     .eoi_near

        ; 3. Special interrupt keys: STOP (0x60 -> INT 06h), COPY (0x61 -> INT 05h)
        cmp     bl, 0x60
        jne     .chk_copy
        mov     al, 0x20                ; Master EOI before INT 06h
        out     0x00, al
        int     0x06
        jmp     .done_no_eoi

.chk_copy:
        cmp     bl, 0x61
        jne     .translate_key
        test    byte [WA_IRQ_GUARD], 0x01 ; Prevent nested COPY (INT 05h) re-entrancy
        jnz     .eoi
        or      byte [WA_IRQ_GUARD], 0x01
        mov     al, 0x20                ; Master EOI before INT 05h
        out     0x00, al
        int     0x05
        cli
        xor     ax, ax
        mov     ds, ax
        and     byte [WA_IRQ_GUARD], 0xFE
        jmp     .done_no_eoi

.translate_key:
        ; 4. Translate scancode BL -> AL (ASCII/Kana char) via [WA_KEY_TBL_PTR]
        ;    and adjust AH (buffered BIOS key code) for SHIFT/CTRL + special keys
        ;    per PC-9801 BIOS INT 18h key code table:
        ;      - F1..F10 (62h..6Bh): SHIFT -> +20h (82h..8Bh), CTRL -> +30h (92h..9Bh)
        ;      - NFER/VF1..VF5 (51h..56h): SHIFT -> +70h (C1h..C6h), CTRL -> +80h (D1h..D6h)
        ;      - XFER (35h), HOME/CLR (3Eh), HELP (3Fh): SHIFT -> +70h, CTRL -> +80h
        xor     al, al                  ; Default char = 0x00 (function / special keys)
        mov     dl, bl                  ; DL = buffered AH key code (default = raw scancode)
        mov     ah, [WA_KB_SHIFT]

        cmp     bl, 0x62
        jb      .chk_ext_mod
        cmp     bl, 0x6B
        ja      .to_enqueue             ; 0x6C..0x6F: raw code, char=0
        test    ah, 0x10                ; CTRL + F1..F10?
        jz      .fn_chk_shift
        add     dl, 0x30                ; 0x92..0x9B
        jmp     short .to_enqueue
.fn_chk_shift:
        test    ah, 0x01                ; SHIFT + F1..F10?
        jz      .to_enqueue
        add     dl, 0x20                ; 0x82..0x8B
.to_enqueue:
        jmp     .enqueue_dl

.chk_ext_mod:
        cmp     bl, 0x60
        jae     .to_enqueue             ; Safety guard (0x60/0x61 already handled)
        cmp     bl, 0x51
        jb      .chk_35_3e_3f
        cmp     bl, 0x56
        ja      .lookup_tbl
        jmp     short .apply_70_80
.chk_35_3e_3f:
        cmp     bl, 0x35                ; XFER
        je      .apply_70_80
        cmp     bl, 0x3E                ; HOME/CLR
        je      .apply_70_80
        cmp     bl, 0x3F                ; HELP
        jne     .lookup_tbl
.apply_70_80:
        test    ah, 0x10                ; CTRL?
        jz      .ext_chk_shift
        add     dl, 0x80
        jmp     short .to_enqueue
.ext_chk_shift:
        test    ah, 0x01                ; SHIFT?
        jz      .to_enqueue
        add     dl, 0x70
        jmp     short .to_enqueue

.lookup_tbl:
        ; Choose layer 0..7 from WA_KB_SHIFT (AH):
        ;   bit4=CTRL(7), bit3=GRPH(6), bit2=KANA(4/5), bit1=CAPS(2/3), bit0=SHIFT(1)
        xor     cx, cx                  ; Layer = 0 (Normal)
        test    ah, 0x10                ; CTRL?
        jz      .chk_grph
        mov     cl, 7
        jmp     short .lookup_layer
.chk_grph:
        test    ah, 0x08                ; GRPH?
        jz      .chk_kana
        mov     cl, 6
        jmp     short .lookup_layer
.chk_kana:
        test    ah, 0x04                ; KANA?
        jz      .chk_caps
        mov     cl, 4
        test    ah, 0x01                ; KANA + SHIFT?
        jz      .lookup_layer
        mov     cl, 5
        jmp     short .lookup_layer
.chk_caps:
        test    ah, 0x02                ; CAPS?
        jz      .chk_shift
        mov     cl, 2
        test    ah, 0x01                ; CAPS + SHIFT?
        jz      .lookup_layer
        mov     cl, 3
        jmp     short .lookup_layer
.chk_shift:
        test    ah, 0x01                ; SHIFT?
        jz      .lookup_layer
        mov     cl, 1

.lookup_layer:
        ; Table offset = layer * 96 + BL
        mov     al, 96
        mul     cl                      ; AX = layer * 96
        xor     bh, bh
        add     ax, bx                  ; AX = layer * 96 + scancode
        les     si, [WA_KEY_TBL_PTR]    ; ES:SI = FD80:0E00
        add     si, ax
        mov     al, [es:si]             ; AL = translated character code

.enqueue_dl:
        ; 5. Push (AH = key code DL, AL = char) into 16-entry ring buffer
        cmp     byte [WA_KB_COUNT], 16
        jae     .eoi                    ; Buffer full -> drop
        mov     ah, dl
        mov     di, [WA_KB_TAIL]
        mov     [di], ax                ; [tail] = AL (char), [tail+1] = AH (key code)
        add     di, 2
        cmp     di, WA_KB_BUF_END
        jb      .tail_ok
        mov     di, WA_KB_BUF
.tail_ok:
        mov     [WA_KB_TAIL], di
        inc     byte [WA_KB_COUNT]

.eoi:
        mov     al, 0x20                ; Master PIC EOI
        out     0x00, al

.done_no_eoi:
        pop     es
        pop     ds
        pop     bp
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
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

        in      al, 0xC8
        test    al, 0x10                ; CB == 1 -> result phase handled by INT 1Bh
        jnz     .flag_done

        mov     dx, 0x00C8
        call    irq_fdc_sense_int
        mov     [WA_DISK_RESULT + 8], al
        mov     [WA_DISK_RESULT + 9], ah

.flag_done:
        or      byte [WA_DISK_INTL], 0x04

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

        in      al, 0x90
        test    al, 0x10                ; CB == 1 -> result phase handled by INT 1Bh
        jnz     .flag_done

        mov     dx, 0x0090
        call    irq_fdc_sense_int
        mov     [WA_DISK_RESULT + 0], al
        mov     [WA_DISK_RESULT + 1], ah

.flag_done:
        or      byte [WA_DISK_INTL], 0x08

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
        add     bx, 2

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
        mov     al, 0x08
        xchg    dx, bx
        out     dx, al
        xchg    dx, bx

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
        in      al, dx
        xchg    dx, bx
        mov     ah, al
        cmp     al, 0x80
        je      .no_pcn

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
        in      al, dx
        xchg    dx, bx
        xchg    al, ah
        pop     bx
        ret

.no_pcn:
        xor     ah, ah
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
