; =============================================================================
; QB-BIOS System ROM - RS-232C BIOS (bios/int19_rs232.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800).
;
; Phase 5 Step 5-4 minimal safe implementation of INT 19h (8251A on 0x30/0x32)
; so DOS AUX device initialization and polling never hang.
;   AH=00h : Initialize RS-232C controller
;   AH=02h : Receive character (bounded poll -> returns AH=01h timeout if none)
;   AH=03h : Transmit character (bounded poll -> writes port 0x30)
;   AH=04h : Sense receive buffer count (CX=0, AH=0)
;   AH=05h : Set command/control byte
;   AH=06h : Sense status (CH = 8251A status port 0x32, CL = modem port 0x33)
; =============================================================================

int19_handler:
        push    dx
        push    bx

        cmp     ah, 0x00
        je      .init
        cmp     ah, 0x02
        je      .recv
        cmp     ah, 0x03
        je      .send
        cmp     ah, 0x04
        je      .count
        cmp     ah, 0x05
        je      .cmd
        cmp     ah, 0x06
        je      .status

        xor     ah, ah
        jmp     short .done

.init:
        ; Reset 8251A USART on ports 0x30 (data) / 0x32 (cmd/status)
        push    ax
        xor     al, al
        out     0x32, al
        out     0x5F, al
        out     0x32, al
        out     0x5F, al
        out     0x32, al
        out     0x5F, al
        mov     al, 0x40                ; Internal reset
        out     0x32, al
        out     0x5F, al
        mov     al, 0x4E                ; 1 stop, no parity, 8-bit, 16x
        out     0x32, al
        out     0x5F, al
        mov     al, 0x37                ; RTS | ER | RXEN | DTR | TXEN
        out     0x32, al
        out     0x5F, al
        pop     ax
        xor     ah, ah
        jmp     short .done

.recv:
        ; Non-hanging bounded check for RxRDY (port 0x32 bit 1)
        in      al, 0x32
        test    al, 0x02
        jz      .recv_empty
        in      al, 0x30
        mov     cl, al
        xor     ah, ah
        jmp     short .done
.recv_empty:
        mov     ah, 0x01                ; Buffer empty / timeout
        jmp     short .done

.send:
        ; Bounded wait for TxRDY (port 0x32 bit 0)
        mov     bx, 0x1000
.tx_wait:
        in      al, 0x32
        test    al, 0x01
        jnz     .tx_ready
        dec     bx
        jnz     .tx_wait
        mov     ah, 0x03                ; Timeout
        jmp     short .done
.tx_ready:
        mov     al, cl
        out     0x30, al
        xor     ah, ah
        jmp     short .done

.count:
        xor     cx, cx
        xor     ah, ah
        jmp     short .done

.cmd:
        mov     al, cl
        out     0x32, al
        xor     ah, ah
        jmp     short .done

.status:
        in      al, 0x32
        mov     ch, al
        in      al, 0x33
        mov     cl, al
        xor     ah, ah

.done:
        pop     bx
        pop     dx
        iret
