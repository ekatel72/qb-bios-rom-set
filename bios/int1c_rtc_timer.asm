; =============================================================================
; QB-BIOS System ROM - Calendar RTC & Interval Timer (bios/int1c_rtc_timer.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800).
;
; Clean-room implementation of INT 1Ch:
;   AH=00h : Read Calendar Clock (uPD4990A via ports 0x20 / 0x33)
;            Output: ES:BX -> 6 BCD bytes [YY, (MM<<4)|WW, DD, HH, mm, SS]
;   AH=01h : Set Calendar Clock (uPD4990A via port 0x20)
;            Input : ES:BX -> 6 BCD bytes [YY, (MM<<4)|WW, DD, HH, mm, SS]
;   AH=02h : Set One-Shot Interval Timer (ES:BX -> INT 07h callback, CX = ticks)
;   AH=03h : Set Continuous Interval Timer (ES:BX -> INT 07h callback, CX = ticks)
;
; uPD4990A serial protocol on PC-9801:
;   Port 0x20 (Write): bit 5 = DATA IN, bit 4 = CLK, bit 3 = STB, bits 2..0 = CMD
;     CMD 0x00 = Register Hold
;     CMD 0x01 = Register Shift
;     CMD 0x02 = Time Set & Counter Hold
;     CMD 0x03 = Time Read
;   Port 0x33 (Read): bit 0 = DATA OUT (48 bits LSB-first: SS,mm,HH,DD,MW,YY)
; =============================================================================

int1c_handler:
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
        xor     ax, ax
        mov     ds, ax

        mov     al, [bp + 1]            ; Caller AH
        cmp     al, 0x00
        je      i1c_rtc_read
        cmp     al, 0x01
        je      i1c_rtc_write
        cmp     al, 0x02
        je      i1c_timer_oneshot
        cmp     al, 0x03
        je      i1c_timer_cont

int1c_done:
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

; -----------------------------------------------------------------------------
; AH=00h: Read uPD4990A Calendar Clock into ES:BX (6 BCD bytes: YY..SS)
; -----------------------------------------------------------------------------
i1c_rtc_read:
        cli
        ; 1. Issue Time Read (CMD=3) with STB pulse
        mov     al, 0x03
        call    rtc_send_cmd
        ; 2. Issue Register Shift (CMD=1) with STB pulse
        mov     al, 0x01
        call    rtc_send_cmd

        ; 3. Shift out 6 bytes (48 bits, LSB-first): SS, mm, HH, DD, MW, YY
        ;    Store in reverse order into ES:BX+5 down to ES:BX+0 so buffer is
        ;    [YY, (MM<<4)|WW, DD, HH, mm, SS].
        mov     es, [bp + 10]           ; Caller ES
        mov     di, [bp + 2]            ; Caller BX
        add     di, 5                   ; Start at SS ([BX+5])
        mov     dx, 6                   ; 6 bytes

.byte_loop:
        mov     cx, 8
        xor     bl, bl
.bit_loop:
        in      al, 0x33                ; bit 0 = uPD4990A DATA OUT
        shr     al, 1                   ; CF = data bit
        rcr     bl, 1                   ; Shift into MSB of BL (LSB-first)
        ; Pulse CLK high then low while keeping CMD=1 (Shift)
        mov     al, 0x11
        out     0x20, al
        out     0x5F, al
        mov     al, 0x01
        out     0x20, al
        out     0x5F, al
        loop    .bit_loop

        mov     [es:di], bl
        dec     di
        dec     dx
        jnz     .byte_loop

        ; 4. Return uPD4990A to Register Hold (CMD=0)
        xor     al, al
        call    rtc_send_cmd
        sti
        jmp     int1c_done

; -----------------------------------------------------------------------------
; AH=01h: Write uPD4990A Calendar Clock from ES:BX (6 BCD bytes: YY..SS)
; -----------------------------------------------------------------------------
i1c_rtc_write:
        cli
        ; 1. Enter Register Shift (CMD=1)
        mov     al, 0x01
        call    rtc_send_cmd

        ; 2. Shift in 6 bytes (48 bits, LSB-first) starting from SS ([BX+5])
        mov     es, [bp + 10]           ; Caller ES
        mov     si, [bp + 2]            ; Caller BX
        add     si, 5                   ; Start at SS ([BX+5])
        mov     dx, 6

.w_byte_loop:
        mov     bl, [es:si]
        mov     cx, 8
.w_bit_loop:
        xor     al, al
        shr     bl, 1                   ; CF = next LSB to send
        jnc     .bit_zero
        mov     al, 0x20                ; DATA IN = 1 (bit 5)
.bit_zero:
        or      al, 0x01                ; CMD = 1 (Shift)
        out     0x20, al
        out     0x5F, al
        or      al, 0x10                ; CLK = 1 (bit 4)
        out     0x20, al
        out     0x5F, al
        and     al, 0xEF                ; CLK = 0
        out     0x20, al
        out     0x5F, al
        loop    .w_bit_loop

        dec     si
        dec     dx
        jnz     .w_byte_loop

        ; 3. Latch shifted time via Time Set (CMD=2), then Register Hold (CMD=0)
        mov     al, 0x02
        call    rtc_send_cmd
        xor     al, al
        call    rtc_send_cmd
        sti
        jmp     int1c_done

; Helper: Latch uPD4990A command AL (0..3) via STB (bit 3) pulse on port 0x20
rtc_send_cmd:
        push    ax
        out     0x20, al
        out     0x5F, al
        or      al, 0x08                ; STB = 1
        out     0x20, al
        out     0x5F, al
        and     al, 0xF7                ; STB = 0
        out     0x20, al
        out     0x5F, al
        pop     ax
        ret

; -----------------------------------------------------------------------------
; AH=02h (One-Shot) / AH=03h (Continuous): Interval Timer Setup
; Input : ES:BX = INT 07h callback address, CX = 10 ms tick count (0 = 65536)
; -----------------------------------------------------------------------------
i1c_timer_oneshot:
        cli
        mov     word [WA_TIMER_RELOAD], 0x0000
        mov     byte [WA_TIMER_FLAGS], 0x01 ; bit0=armed, bit1=one-shot, bit2=clear
        jmp     short i1c_timer_common

i1c_timer_cont:
        cli
        mov     ax, [bp + 4]            ; Caller CX (0 = 65536 ticks)
        mov     [WA_TIMER_RELOAD], ax
        mov     byte [WA_TIMER_FLAGS], 0x03 ; bit0=armed, bit1=continuous, bit2=clear

i1c_timer_common:
        ; Register ES:BX into INT 07h vector (0000:001C..001F)
        mov     ax, [bp + 2]            ; Caller BX (offset)
        mov     [0x001C], ax
        mov     ax, [bp + 10]           ; Caller ES (segment)
        mov     [0x001E], ax

        ; Store countdown tick count in 0000:058A
        mov     ax, [bp + 4]            ; Caller CX
        mov     [WA_TIMER_CNT], ax

        ; Program PIT ch0 (port 0x71/0x77) for ~10 ms periodic interrupt (Mode 3):
        ;   5/10 MHz series (2.4576 MHz): 24576 (0x6000)
        ;   8 MHz series    (1.9968 MHz): 19968 (0x4E00)
        mov     bx, 24576
        test    byte [WA_BIOS_FLAG1], 0x80
        jz      .pit_prog
        mov     bx, 19968
.pit_prog:
        mov     al, 0x36                ; ch0, LSB/MSB, Mode 3 (square wave)
        out     0x77, al
        out     0x5F, al
        mov     al, bl
        out     0x71, al
        out     0x5F, al
        mov     al, bh
        out     0x71, al
        out     0x5F, al

        ; Unmask Master PIC IRQ0 (bit 0)
        in      al, 0x02
        and     al, 0xFE
        out     0x02, al
        out     0x5F, al

        sti
        jmp     int1c_done
