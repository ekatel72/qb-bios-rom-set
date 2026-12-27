; =============================================================================
; QB-BIOS ITF - Hardware Initialization Module (itf/hw_init.asm)
; =============================================================================
; Initializes PC-9801 core hardware in strictly 8086-compatible assembly:
;   - NMI off (0x50), memory bank windows (0x0439 / 0x0461 / 0x0463)
;   - DMAC 8237A (0x01-0x29)
;   - PIT 8253 (0x71-0x77, detecting 5/10MHz vs 8MHz via port 0x42 bit 5)
;   - Dual PIC 8259A (Master 0x00/0x02 INT 08h-0Fh, Slave 0x08/0x0A INT 10h-17h)
;   - System Port 8255A (0x35/0x37) & Printer Port C (0x46)
;   - Keyboard 8251A (0x41/0x43)
;   - CRTC (0x70-0x7A), Master/Slave uPD7220 GDC (0x60/0x62, 0xA0/0xA2),
;     Mode FF1 (0x68), Mode FF2 (0x6A), GRCG (0x7C), VRAM banks (0xA4/0xA6),
;     Digital & Analog 16-color palettes (0xA8-0xAE)
;   - PC-9801 "PiPo" startup beep (2 kHz -> 1 kHz via PIT ch1 & VSYNC timing)
; =============================================================================

; -----------------------------------------------------------------------------
; hw_init_all: Full hardware initialization
; -----------------------------------------------------------------------------
hw_init_all:
        push    ax
        push    bx
        push    cx
        push    dx
        push    si

        ; --- 1. Disable NMI & normalize NEC system I/O ---
        xor     al, al
        out     0x50, al                ; NMI disable
        out     0x5F, al

        ; Note: Port 0x043B (15MB memory hole) is intentionally left untouched
        ; so machine/DIPSW configuration is preserved.
        mov     dx, 0x0439
        mov     al, 0xFF                ; DMA 1MB boundary enabled (default)
        out     dx, al
        mov     dx, 0x0461
        mov     al, 0x08                ; 0x80000-0x9FFFF -> base RAM
        out     dx, al
        mov     dx, 0x0463
        mov     al, 0x0A                ; 0xA0000-0xBFFFF -> VRAM
        out     dx, al

        ; --- 2. System Port C & Printer Port C ---
        mov     al, 0x07                ; Port 0x35 bit 3 = 1 (BEEP muted)
        out     0x37, al
        mov     al, 0x0F                ; Port 0x35 bit 7 = 1 (SHUT0 normal)
        out     0x37, al
        mov     al, 0x0F                ; Printer port C bit 7 = 1 (PSTB high)
        out     0x46, al

        ; --- 3. DMAC (8237A: ports 0x01-0x29) ---
        call    hw_init_dmac

        ; --- 4. PIT (8253: ports 0x71-0x77) ---
        call    hw_init_pit

        ; --- 5. Dual PIC (8259A: Master 0x00/0x02, Slave 0x08/0x0A) ---
        call    hw_init_pic

        ; --- 6. Keyboard 8251A (0x41/0x43) ---
        call    hw_init_kbd

        ; --- 7. Video: Mode FF1/FF2, GRCG, CRTC, Master/Slave GDC, Palettes ---
        call    hw_init_video

        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret

; -----------------------------------------------------------------------------
; hw_init_dmac: Initialize 8237A DMA controller (all channels masked)
; -----------------------------------------------------------------------------
hw_init_dmac:
        xor     al, al
        out     0x1B, al                ; Master Clear (masks all 4 ch, clears FF)
        out     0x5F, al

        ; Zero all 4 DMA page registers (ch0=0x27, ch1=0x21, ch2=0x23, ch3=0x25)
        out     0x27, al
        out     0x21, al
        out     0x23, al
        out     0x25, al

        ; Set 64KB boundary mode for channels 0..3
        mov     al, 0x00
        out     0x29, al
        mov     al, 0x01
        out     0x29, al
        mov     al, 0x02
        out     0x29, al
        mov     al, 0x03
        out     0x29, al

        ; Command register: DACK active high (0x40), controller enabled
        mov     al, 0x40
        out     0x11, al
        out     0x5F, al

        ; Explicitly mask all 4 channels
        mov     al, 0x0F
        out     0x1F, al
        ret

; -----------------------------------------------------------------------------
; hw_init_pit: Initialize 8253 PIT (auto-detecting 5/10MHz vs 8MHz base clock)
; -----------------------------------------------------------------------------
hw_init_pit:
        ; Channel 0: Mode 0 (interrupt on terminal count), reload 0x0000 (65536)
        mov     al, 0x30
        out     0x77, al
        out     0x5F, al
        xor     al, al
        out     0x71, al
        out     0x5F, al
        out     0x71, al
        out     0x5F, al

        ; Channel 1 (BEEP): Mode 3 (square wave), ~2 kHz reload
        ;   port 0x42 bit 5: 0 => 5/10MHz series (2.4576 MHz / 1229 = 2000 Hz)
        ;                    1 => 8MHz series    (1.9968 MHz /  998 = 2001 Hz)
        call    hw_get_beep_2khz_reload ; BX = 1229 (0x04CD) or 998 (0x03E6)
        mov     al, 0x76
        out     0x77, al
        out     0x5F, al
        mov     al, bl
        out     0x73, al
        out     0x5F, al
        mov     al, bh
        out     0x73, al
        out     0x5F, al

        ; Channel 2 (RS-232C): Mode 3 (square wave), left inactive until BIOS
        mov     al, 0xB6
        out     0x77, al
        out     0x5F, al
        ret

; Helper: returns BX = PIT ch1 2kHz reload count (1229 or 998)
hw_get_beep_2khz_reload:
        mov     bx, 1229                ; 0x04CD (5/10MHz series: 2.4576 MHz)
        in      al, 0x42
        test    al, 0x20
        jz      .done
        mov     bx, 998                 ; 0x03E6 (8MHz series: 1.9968 MHz)
.done:
        ret

; -----------------------------------------------------------------------------
; hw_init_pic: Initialize dual 8259A PICs (all IRQs masked during POST)
; -----------------------------------------------------------------------------
hw_init_pic:
        ; Master PIC (0x00 / 0x02): INT 08h-0Fh, Slave on IRQ7, SFNM buffered
        mov     al, 0x11                ; ICW1: edge, cascade, ICW4
        out     0x00, al
        out     0x5F, al
        mov     al, 0x08                ; ICW2: vector base INT 08h
        out     0x02, al
        out     0x5F, al
        mov     al, 0x80                ; ICW3: slave on IR7
        out     0x02, al
        out     0x5F, al
        mov     al, 0x1D                ; ICW4: 8086, buffered master, SFNM
        out     0x02, al
        out     0x5F, al
        mov     al, 0xFF                ; OCW1: mask all master IRQs
        out     0x02, al
        out     0x5F, al

        ; Slave PIC (0x08 / 0x0A): INT 10h-17h, cascade ID 7, buffered slave
        mov     al, 0x11                ; ICW1: edge, cascade, ICW4
        out     0x08, al
        out     0x5F, al
        mov     al, 0x10                ; ICW2: vector base INT 10h
        out     0x0A, al
        out     0x5F, al
        mov     al, 0x07                ; ICW3: slave ID = 7
        out     0x0A, al
        out     0x5F, al
        mov     al, 0x09                ; ICW4: 8086, buffered slave
        out     0x0A, al
        out     0x5F, al
        mov     al, 0xFF                ; OCW1: mask all slave IRQs
        out     0x0A, al
        out     0x5F, al
        ret

; -----------------------------------------------------------------------------
; hw_init_kbd: Initialize keyboard 8251A USART (0x41/0x43)
; -----------------------------------------------------------------------------
hw_init_kbd:
        xor     al, al
        out     0x43, al                ; Ensure command state (TXEN=0)
        out     0x5F, al
        out     0x43, al
        out     0x5F, al
        out     0x43, al
        out     0x5F, al
        mov     al, 0x40                ; 8251A internal reset
        out     0x43, al
        out     0x5F, al
        mov     al, 0x5E                ; Mode: 1 stop, odd parity, 8-bit, 16x
        out     0x41, al
        out     0x5F, al
        mov     al, 0x16                ; Cmd: ER | RXEN | DTR
        out     0x43, al
        out     0x5F, al
        ret

; -----------------------------------------------------------------------------
; hw_init_video: Initialize Mode FF1/FF2, GRCG, CRTC, GDC, and Palettes
; -----------------------------------------------------------------------------
hw_init_video:
        ; Check DIPSW1-1 via port 0x33 bit 3 (inverted DIPSW1-1):
        ;   bit 3 == 1 => 24.83 kHz (640x400 high-res mode)
        ;   bit 3 == 0 => 15.98 kHz (640x200 normal mode)
        in      al, 0x33
        test    al, 0x08
        jnz     .mode_24khz

        ; --- 15 kHz mode setup ---
        mov     al, 0x01                ; CRT 15 kHz
        out     0x6E, al
        mov     al, 0x00                ; FF1 bit 0 = 0 (vertical line)
        out     0x68, al
        mov     al, 0x04                ; FF1 bit 2 = 0 (80 cols)
        out     0x68, al
        mov     al, 0x06                ; FF1 bit 3 = 0 (8x8 ANK)
        out     0x68, al
        mov     al, 0x08                ; FF1 bit 4 = 0
        out     0x68, al
        mov     al, 0x0A                ; FF1 bit 5 = 0 (KAC code access)
        out     0x68, al
        mov     al, 0x0C                ; FF1 bit 6 = 0 (MSW write-protected)
        out     0x68, al
        mov     al, 0x0F                ; FF1 bit 7 = 1 (display enable)
        out     0x68, al

        ; CRTC 15 kHz (PL=0, BL=7, CL=8, SSL=0, SUR=0, SDR=0)
        xor     al, al
        out     0x70, al
        mov     al, 0x07
        out     0x72, al
        mov     al, 0x08
        out     0x74, al
        xor     al, al
        out     0x76, al
        out     0x78, al
        out     0x7A, al

        ; Master GDC 15 kHz
        mov     si, gdc_sync_m15
        call    hw_gdc_master_init
        mov     al, 0x4B                ; CSRFORM
        out     0x62, al
        mov     al, 0x07
        out     0x60, al
        mov     al, 0x00
        out     0x60, al
        mov     al, 0x3B
        out     0x60, al

        ; Slave GDC 15 kHz (LR = 0: 1 scanline/row for 200 physical lines)
        mov     si, gdc_sync_s15
        xor     bl, bl
        call    hw_gdc_slave_init
        jmp     short .video_common

.mode_24khz:
        ; --- 24 kHz mode setup (PC-9801VX/UX standard) ---
        xor     al, al                  ; CRT 24 kHz
        out     0x6E, al
        mov     al, 0x01                ; FF1 bit 0 = 1 (semi-graph / PC-98 std)
        out     0x68, al
        mov     al, 0x04                ; FF1 bit 2 = 0 (80 cols)
        out     0x68, al
        mov     al, 0x07                ; FF1 bit 3 = 1 (8x16 ANK)
        out     0x68, al
        mov     al, 0x09                ; FF1 bit 4 = 1 (non-interleaved)
        out     0x68, al
        mov     al, 0x0A                ; FF1 bit 5 = 0 (KAC code access)
        out     0x68, al
        mov     al, 0x0C                ; FF1 bit 6 = 0 (MSW write-protected)
        out     0x68, al
        mov     al, 0x0F                ; FF1 bit 7 = 1 (display enable)
        out     0x68, al

        ; CRTC 24 kHz (PL=0, BL=15, CL=16, SSL=0, SUR=0, SDR=0)
        xor     al, al
        out     0x70, al
        mov     al, 0x0F
        out     0x72, al
        mov     al, 0x10
        out     0x74, al
        xor     al, al
        out     0x76, al
        out     0x78, al
        out     0x7A, al

        ; Master GDC 24 kHz
        mov     si, gdc_sync_m24
        call    hw_gdc_master_init
        mov     al, 0x4B                ; CSRFORM (cursor off during POST)
        out     0x62, al
        mov     al, 0x0F
        out     0x60, al
        mov     al, 0x00
        out     0x60, al
        mov     al, 0x7B
        out     0x60, al

        ; Slave GDC 24 kHz (LR = 1: 2 scanlines/row default 200-line mode)
        mov     si, gdc_sync_s24
        mov     bl, 0x01
        call    hw_gdc_slave_init

.video_common:
        ; Mode FF2: digital 8-color, EGC disabled
        mov     al, 0x00                ; bit 0 = 0 (8-color)
        out     0x6A, al
        mov     al, 0x07                ; unlock EGC bit
        out     0x6A, al
        mov     al, 0x04                ; EGC off
        out     0x6A, al
        mov     al, 0x06                ; lock EGC bit
        out     0x6A, al

        ; GRCG off, Graphics VRAM display/access bank 0
        xor     al, al
        out     0x7C, al
        out     0xA4, al
        out     0xA6, al

        ; Load default digital 8-color palette (mode_ff2 bit 0 == 0)
        mov     al, 0x37
        out     0xA8, al                ; degpal[3]
        mov     al, 0x15
        out     0xAA, al                ; degpal[1]
        mov     al, 0x26
        out     0xAC, al                ; degpal[2]
        mov     al, 0x04
        out     0xAE, al                ; degpal[0]

        ; Load default analog 16-color palette (temporarily enable FF2 bit 0)
        mov     al, 0x01
        out     0x6A, al
        mov     si, anapal_default_grb
        xor     bx, bx                  ; index 0..15
.anapal_loop:
        mov     al, bl
        out     0xA8, al
        mov     al, [cs:si]             ; G
        out     0xAA, al
        mov     al, [cs:si + 1]         ; R
        out     0xAC, al
        mov     al, [cs:si + 2]         ; B
        out     0xAE, al
        add     si, 3
        inc     bx
        cmp     bx, 16
        jb      .anapal_loop
        mov     al, 0x00                ; restore digital 8-color mode
        out     0x6A, al

        ; Drain Master GDC FIFO & enable text display
        call    hw_gdc_master_wait_empty
        mov     al, 0x49                ; CSRW = 0
        out     0x62, al
        xor     al, al
        out     0x60, al
        out     0x60, al
        out     0x60, al
        call    hw_gdc_master_wait_empty
        mov     al, 0x0D                ; START (display ON)
        out     0x62, al
        call    hw_gdc_master_wait_empty

        ; Keep Slave GDC graphics display OFF
        mov     al, 0x0C                ; STOP
        out     0xA2, al
        call    hw_gdc_slave_wait_empty
        ret

; Helper: send RESET + SYNC (8 bytes at CS:SI) + PITCH(80) + SCROLL to Master GDC
hw_gdc_master_init:
        xor     al, al                  ; RESET (0x00)
        out     0x62, al
        call    hw_gdc_master_wait_empty

        mov     al, 0x0E                ; SYNC (display off)
        out     0x62, al
        mov     cx, 8
.sync_loop:
        mov     al, [cs:si]
        inc     si
        out     0x60, al
        loop    .sync_loop
        call    hw_gdc_master_wait_empty

        mov     al, 0x47                ; PITCH = 80 words
        out     0x62, al
        mov     al, 80
        out     0x60, al
        call    hw_gdc_master_wait_empty

        mov     al, 0x70                ; SCROLL (16 bytes -> fills 16B FIFO!)
        out     0x62, al
        mov     si, gdc_scroll_default
        mov     cx, 16
.scroll_loop:
        mov     al, [cs:si]
        inc     si
        out     0x60, al
        loop    .scroll_loop
        call    hw_gdc_master_wait_empty
        ret

; Helper: wait until Master GDC FIFO is empty (status bit 2 == 1, bounded)
hw_gdc_master_wait_empty:
        push    ax
        push    cx
        mov     cx, 256
.wait_m:
        in      al, 0x60
        test    al, 0x04
        jnz     .done_m
        loop    .wait_m
.done_m:
        pop     cx
        pop     ax
        ret

; Helper: send RESET + SYNC (8 bytes at CS:SI) + PITCH(40) + CSRFORM + SCROLL to Slave GDC
hw_gdc_slave_init:
        xor     al, al                  ; RESET (0x00)
        out     0xA2, al
        call    hw_gdc_slave_wait_empty

        mov     al, 0x0E                ; SYNC (display off)
        out     0xA2, al

        ; First byte of Slave SYNC sets bit 4 (0x10) if DIPSW1-8 is ON (port 0x42 bit 3)
        mov     al, [cs:si]
        inc     si
        push    ax
        in      al, 0x42
        test    al, 0x08
        pop     ax
        jz      .s_first_ok
        or      al, 0x10
.s_first_ok:
        out     0xA0, al
        mov     cx, 7
.s_sync_loop:
        mov     al, [cs:si]
        inc     si
        out     0xA0, al
        loop    .s_sync_loop
        call    hw_gdc_slave_wait_empty

        mov     al, 0x47                ; PITCH = 40 words
        out     0xA2, al
        mov     al, 40
        out     0xA0, al
        call    hw_gdc_slave_wait_empty

        mov     al, 0x4B                ; CSRFORM (BL = LR: 0 for 15kHz, 1 for 24kHz)
        out     0xA2, al
        mov     al, bl
        out     0xA0, al
        xor     al, al
        out     0xA0, al
        out     0xA0, al
        call    hw_gdc_slave_wait_empty

        mov     al, 0x70                ; SCROLL (16 bytes -> fills 16B FIFO!)
        out     0xA2, al
        mov     si, gdc_scroll_default
        mov     cx, 16
.s_scroll_loop:
        mov     al, [cs:si]
        inc     si
        out     0xA0, al
        loop    .s_scroll_loop
        call    hw_gdc_slave_wait_empty
        ret

; Helper: wait until Slave GDC FIFO is empty (status bit 2 == 1, bounded)
hw_gdc_slave_wait_empty:
        push    ax
        push    cx
        mov     cx, 256
.wait_s:
        in      al, 0xA0
        test    al, 0x04
        jnz     .done_s
        loop    .wait_s
.done_s:
        pop     cx
        pop     ax
        ret

; -----------------------------------------------------------------------------
; hw_play_pipo_beep: Play PC-9801 "PiPo" startup beep (2 kHz -> 1 kHz)
; -----------------------------------------------------------------------------
; Respects software DIPSW beep volume (port 0x871E bits 2-3 == 0 => muted).
; Uses Master GDC VSYNC (port 0x60 bit 5) for clock-independent ~100ms tones,
; then mutes beep and restores PIT ch1 to the standard 2 kHz reload.
; -----------------------------------------------------------------------------
hw_play_pipo_beep:
        push    ax
        push    bx
        push    cx
        push    dx

        call    hw_get_beep_2khz_reload ; BX = 1229 (10MHz) or 998 (8MHz)

        ; Check soft-DIPSW beep volume (port 0x871E bits 2-3):
        ; If port is unimplemented it reads 0xFF (non-zero -> beep enabled).
        mov     dx, 0x871E
        in      al, dx
        test    al, 0x0C
        jz      .restore_2khz

        ; Program PIT ch1 = 2 kHz ("Pi")
        mov     al, 0x76
        out     0x77, al
        out     0x5F, al
        mov     al, bl
        out     0x73, al
        out     0x5F, al
        mov     al, bh
        out     0x73, al
        out     0x5F, al

        ; Unmute BEEP (port 0x35 bit 3 = 0)
        mov     al, 0x06
        out     0x37, al

        ; Hold 2 kHz tone for ~6 VSYNC frames (~106 ms @ 56.4 Hz)
        mov     cx, 6
        call    hw_wait_vsync_frames

        ; Program PIT ch1 = 1 kHz ("Po" = 2 * reload)
        shl     bx, 1
        mov     al, bl
        out     0x73, al
        out     0x5F, al
        mov     al, bh
        out     0x73, al
        out     0x5F, al

        ; Hold 1 kHz tone for ~6 VSYNC frames (~106 ms)
        mov     cx, 6
        call    hw_wait_vsync_frames

        ; Mute BEEP (port 0x35 bit 3 = 1)
        mov     al, 0x07
        out     0x37, al
        shr     bx, 1

.restore_2khz:
        ; Restore PIT ch1 to default 2 kHz reload and ensure BEEP stays muted
        mov     al, 0x07
        out     0x37, al
        mov     al, 0x76
        out     0x77, al
        out     0x5F, al
        mov     al, bl
        out     0x73, al
        out     0x5F, al
        mov     al, bh
        out     0x73, al
        out     0x5F, al

        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret

; Helper: wait CX VSYNC rising edges (with bounded spin to prevent deadlock)
hw_wait_vsync_frames:
        push    ax
        push    dx
.frame_loop:
        ; Wait while currently in VSYNC (bit 5 == 1)
        mov     dx, 0xFFFF
.wait_active:
        in      al, 0x60
        test    al, 0x20
        jz      .wait_vblank_start
        dec     dx
        jnz     .wait_active
.wait_vblank_start:
        ; Wait until VSYNC starts (bit 5 == 1)
        mov     dx, 0xFFFF
.wait_vsync:
        in      al, 0x60
        test    al, 0x20
        jnz     .next_frame
        dec     dx
        jnz     .wait_vsync
.next_frame:
        loop    .frame_loop
        pop     dx
        pop     ax
        ret

; =============================================================================
; Standard PC-9801 Video Parameter Tables
; =============================================================================
gdc_sync_m24:   db 0x10, 0x4E, 0x07, 0x25, 0x07, 0x07, 0x90, 0x65
gdc_sync_s24:   db 0x06, 0x26, 0x03, 0x11, 0x83, 0x07, 0x90, 0x65
gdc_sync_m15:   db 0x10, 0x4E, 0x07, 0x25, 0x0D, 0x0F, 0xC8, 0x94
gdc_sync_s15:   db 0x06, 0x26, 0x03, 0x11, 0x86, 0x0F, 0xC8, 0x94

gdc_scroll_default:
        db      0x00, 0x00, 0xF0, 0x1F
        db      0x00, 0x00, 0x10, 0x00
        db      0x00, 0x00, 0x10, 0x00
        db      0x00, 0x00, 0x10, 0x00

; Standard 16-color analog palette (G, R, B nibbles 0..15)
anapal_default_grb:
        db      0x00, 0x00, 0x00        ;  0: Black
        db      0x00, 0x00, 0x07        ;  1: Dark Blue
        db      0x00, 0x07, 0x00        ;  2: Dark Red
        db      0x00, 0x07, 0x07        ;  3: Dark Magenta
        db      0x07, 0x00, 0x00        ;  4: Dark Green
        db      0x07, 0x00, 0x07        ;  5: Dark Cyan
        db      0x07, 0x07, 0x00        ;  6: Dark Yellow
        db      0x07, 0x07, 0x07        ;  7: Light Gray
        db      0x04, 0x04, 0x04        ;  8: Dark Gray
        db      0x00, 0x00, 0x0F        ;  9: Bright Blue
        db      0x00, 0x0F, 0x00        ; 10: Bright Red
        db      0x00, 0x0F, 0x0F        ; 11: Bright Magenta
        db      0x0F, 0x00, 0x00        ; 12: Bright Green
        db      0x0F, 0x00, 0x0F        ; 13: Bright Cyan
        db      0x0F, 0x0F, 0x00        ; 14: Bright Yellow
        db      0x0F, 0x0F, 0x0F        ; 15: Bright White
