; =============================================================================
; QB-BIOS System ROM - RS-232C BIOS (bios/int19_rs232.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800).
;
; Minimal non-blocking implementation of PC-9801 INT 19h (8251A on 0x30/0x32)
; so DOS AUX device initialization and polling never hang.
;   AH=00h : Initialize RS-232C controller (single mode) -> AH=00h
;   AH=01h : Initialize RS-232C controller (XON/XOFF)    -> AH=00h
;   AH=02h : Sense receive buffer data length            -> CX=0, AH=00h
;   AH=03h : Transmit 1 byte CL (bounded TxRDY poll)     -> AH=00h / 03h timeout
;   AH=04h : Receive 1 byte (non-blocking RxRDY check)   -> CH=data, CL=stat,
;            AH=00h if available, else AH=03h timeout
;   AH=05h : Output 8251A command byte CL                -> AH=00h
;   AH=06h : Sense status (CH = 8251A port 0x32, CL = modem port 0x33) -> AH=00h
; =============================================================================

int19_handler:
        push    dx
        push    bx
        mov     dl, al                  ; Preserve caller AL across I/O reads

        cmp     ah, 0x00
        je      .init
        cmp     ah, 0x01
        je      .init
        cmp     ah, 0x02
        je      .count
        cmp     ah, 0x03
        je      .send
        cmp     ah, 0x04
        je      .recv
        cmp     ah, 0x05
        je      .cmd
        cmp     ah, 0x06
        je      .status

        xor     ah, ah
        jmp     short .done

.init:
        ; Reset 8251A USART on ports 0x30 (data) / 0x32 (cmd/status)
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
        xor     ah, ah
        jmp     short .done

.count:
        ; AH=02h: Sense receive buffer data length (no IRQ4 ring buffer -> 0)
        xor     cx, cx
        xor     ah, ah
        jmp     short .done

.send:
        ; AH=03h: Bounded wait for TxRDY (port 0x32 bit 0), then send CL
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

.recv:
        ; AH=04h: Non-hanging check for RxRDY (port 0x32 bit 1)
        ; Guard against unmapped/floating bus (0xFF) so polling never returns
        ; phantom bytes.
        in      al, 0x32
        cmp     al, 0xFF
        je      .recv_empty
        test    al, 0x02
        jz      .recv_empty
        mov     cl, al                  ; CL = 8251A status
        in      al, 0x30
        mov     ch, al                  ; CH = received byte
        xor     ah, ah
        jmp     short .done
.recv_empty:
        mov     ah, 0x03                ; Timeout / no data available
        jmp     short .done

.cmd:
        ; AH=05h: Output 8251A command byte in CL
        mov     al, cl
        out     0x32, al
        xor     ah, ah
        jmp     short .done

.status:
        ; AH=06h: CH = 8251A status (0x32), CL = system/modem port (0x33)
        in      al, 0x32
        mov     ch, al
        in      al, 0x33
        mov     cl, al
        xor     ah, ah

.done:
        mov     al, dl                  ; Restore caller AL
        pop     bx
        pop     dx
        iret
