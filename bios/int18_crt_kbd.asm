; =============================================================================
; QB-BIOS System ROM - CRT, Keyboard & Graphics BIOS (bios/int18_crt_kbd.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800, after LIO reservation).
;
; Clean-room implementation of INT 18h:
;   Keyboard:
;     AH=00h : Wait for key input (blocking, pops from 0000:0502 ring buffer)
;     AH=01h : Peek key buffer (non-blocking, BH=01h + AX or BH=00h)
;     AH=02h : Get shift key status (AL = 0000:053A)
;     AH=03h : Reset keyboard controller & clear buffer/bitmap/shift state
;     AH=04h : Sense key press group (AL=0..15 -> AH = [0000:052A + AL])
;     AH=05h : Sense & pop key code (non-blocking, BH=01h + AX or BH=00h)
;   Text CRT & CG-ROM:
;     AH=0Ah : Set CRT mode (20/25 lines, 40/80 cols, attr/vline, KAC dot/code)
;     AH=0Bh : Sense CRT mode (AL = MEMB_CRT_STS_FLAG at 0000:053C)
;     AH=0Ch : Text display ON  (Master GDC START 0x0D)
;     AH=0Dh : Text display OFF (Master GDC STOP  0x0C)
;     AH=0Eh : Set single display scroll area (DX = byte offset)
;     AH=0Fh : Set multiple display scroll areas (BX:CX table, DH=start, DL=cnt)
;     AH=10h : Set cursor blink mode (AL bit0: 0=blink, 1=steady)
;     AH=11h : Cursor display ON
;     AH=12h : Cursor display OFF
;     AH=13h : Set cursor position (DX = TVRAM byte offset -> Master GDC CSRW)
;     AH=14h : Read CG font glyph (DX=char code -> BX:CX buffer via 0xA1-0xA9)
;     AH=16h : Clear TVRAM (DL=char, DH=attr; strictly protects MSW A3FE0-A3FFF)
;     AH=17h : BEEP ON  (port 0x37 <- 0x06)
;     AH=18h : BEEP OFF (port 0x37 <- 0x07)
;     AH=1Ah : Define CG-RAM gaiji glyph (BX:CX buffer -> DX via 0xA1-0xA9)
;     AH=1Bh : Set KCG access mode (AL=00h code access, AL=01h dot access)
;   Graphics (Slave uPD7220 GDC / Palettes):
;     AH=40h : Graphics display ON  (Slave GDC START 0x0D)
;     AH=41h : Graphics display OFF (Slave GDC STOP  0x0C)
;     AH=42h : Set graphics display area/mode (CH)
;     AH=43h : Set digital 8-color palette (DS:BX -> 0xA8..0xAE)
;     AH=44h : Set border color (UCWTBL GBBCC at [DS:BX+01h] -> port 0x6C)
;     AH=45h : Write graphic dot pattern (CH, DS:BX UCWTBL, ES:[GBWDPA])
;     AH=46h : Read graphic dot pattern (CH, DS:BX UCWTBL, ES:[GBRBUF1..3])
;     AH=47h : Draw dot / line / rectangle / arc (CH, DS:BX -> UCWTBL via Slave GDC)
;     AH=48h : Draw circle / arc (CH, DS:BX -> UCWTBL via Slave GDC)
;     AH=49h : Draw graphic character (CH, DS:BX -> UCWTBL via Slave GDC)
;     AH=4Ah : Set GDC drawing timing mode (CH=06h flash / 16h flashless)
;
; Strictly preserves all non-return caller registers (DS, ES, SI, DI, BP, BX,
; CX, DX, and unaltered halves of AX).
; =============================================================================

; Caller register frame at SS:BP (after standard 9 pushes):
I18_AX                  equ     0
I18_BX                  equ     2
I18_CX                  equ     4
I18_DX                  equ     6
I18_BP                  equ     8
I18_ES                  equ     10
I18_DI                  equ     12
I18_SI                  equ     14
I18_DS                  equ     16
I18_FLAGS               equ     22

; -----------------------------------------------------------------------------
; INT 18h Dispatcher
; -----------------------------------------------------------------------------
int18_handler:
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

        mov     al, [bp + I18_AX + 1]   ; Caller AH

        ; --- Keyboard functions (00h..05h) ---
        cmp     al, 0x00
        je      i18_kbd_wait
        cmp     al, 0x01
        je      i18_kbd_peek
        cmp     al, 0x02
        je      i18_kbd_shift
        cmp     al, 0x03
        je      i18_kbd_init
        cmp     al, 0x04
        je      i18_kbd_sense_grp
        cmp     al, 0x05
        je      i18_kbd_poll_pop

        ; --- Text CRT & CG-ROM functions (0Ah..18h) ---
        cmp     al, 0x0A
        je      i18_crt_set_mode
        cmp     al, 0x0B
        je      i18_crt_get_mode
        cmp     al, 0x0C
        je      i18_crt_disp_on
        cmp     al, 0x0D
        je      i18_crt_disp_off
        cmp     al, 0x0E
        je      i18_crt_single_area
        cmp     al, 0x0F
        je      i18_crt_multi_area
        cmp     al, 0x10
        je      i18_crt_csr_form
        cmp     al, 0x11
        je      i18_crt_csr_on
        cmp     al, 0x12
        je      i18_crt_csr_off
        cmp     al, 0x13
        je      i18_crt_csr_pos
        cmp     al, 0x14
        je      i18_cg_read
        cmp     al, 0x16
        je      i18_tvram_init
        cmp     al, 0x17
        je      i18_beep_on
        cmp     al, 0x18
        je      i18_beep_off
        cmp     al, 0x1A
        je      i18_cg_write
        cmp     al, 0x1B
        je      i18_cg_set_mode

        ; --- Graphics functions (40h..4Ah) ---
        cmp     al, 0x40
        je      i18_gr_disp_on
        cmp     al, 0x41
        je      i18_gr_disp_off
        cmp     al, 0x42
        je      i18_gr_set_area
        cmp     al, 0x43
        je      i18_gr_set_pal
        cmp     al, 0x44
        je      i18_gr_set_border
        cmp     al, 0x45
        je      i18_gr_write_pat
        cmp     al, 0x46
        je      i18_gr_read_pat
        cmp     al, 0x47
        je      i18_gr_draw_vec
        cmp     al, 0x48
        je      i18_gr_draw_vec
        cmp     al, 0x49
        je      i18_gr_draw_gchr
        cmp     al, 0x4A
        je      i18_gr_set_timing

int18_done:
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

; =============================================================================
; Keyboard Functions (AH = 00h .. 05h)
; =============================================================================

; AH=00h: Wait for key input (blocking) -> returns AX = (scan << 8) | char
i18_kbd_wait:
.wait_loop:
        cli
        cmp     byte [WA_KB_COUNT], 0
        jne     .have_key
        sti
        hlt                             ; Sleep cleanly until next IRQ
        jmp     short .wait_loop
.have_key:
        call    i18_kb_pop              ; Returns AX = key word
        sti
        mov     [bp + I18_AX], ax
        jmp     int18_done

; AH=01h: Peek key buffer (non-blocking) -> BH=01h + AX, or BH=00h
i18_kbd_peek:
        cli
        cmp     byte [WA_KB_COUNT], 0
        je      .empty
        mov     si, [WA_KB_HEAD]
        mov     ax, [si]
        mov     [bp + I18_AX], ax
        mov     byte [bp + I18_BX + 1], 0x01
        jmp     int18_done
.empty:
        mov     byte [bp + I18_BX + 1], 0x00
        jmp     int18_done

; AH=02h: Get shift key state -> AL = [0000:053A]
i18_kbd_shift:
        mov     al, [WA_KB_SHIFT]
        mov     [bp + I18_AX], al
        jmp     int18_done

; AH=03h: Reset keyboard & clear buffer/bitmap/shift state
i18_kbd_init:
        cli
        xor     ax, ax
        mov     es, ax
        mov     di, WA_KB_BUF
        mov     cx, 16
        rep     stosw
        mov     word [WA_KB_HEAD], WA_KB_BUF
        mov     word [WA_KB_TAIL], WA_KB_BUF
        mov     byte [WA_KB_COUNT], 0
        mov     di, WA_KB_BITMAP
        mov     cx, 8
        rep     stosw
        mov     byte [WA_KB_SHIFT], 0

        ; Re-initialize keyboard 8251A USART (ports 0x41/0x43)
        xor     al, al
        out     0x43, al
        out     0x5F, al
        out     0x43, al
        out     0x5F, al
        out     0x43, al
        out     0x5F, al
        mov     al, 0x40                ; Internal reset
        out     0x43, al
        out     0x5F, al
        mov     al, 0x5E                ; 1 stop, odd parity, 8-bit, 16x
        out     0x41, al
        out     0x5F, al
        mov     al, 0x16                ; ER | RXEN | DTR
        out     0x43, al
        out     0x5F, al
        jmp     int18_done

; AH=04h: Sense key press bitmap group (AL=0..15 -> AH = [0000:052A + AL])
i18_kbd_sense_grp:
        xor     bx, bx
        mov     bl, [bp + I18_AX]
        and     bl, 0x0F
        mov     al, [WA_KB_BITMAP + bx]
        mov     [bp + I18_AX + 1], al
        jmp     int18_done

; AH=05h: Sense & pop key code (non-blocking) -> BH=01h + AX, or BH=00h
i18_kbd_poll_pop:
        cli
        cmp     byte [WA_KB_COUNT], 0
        je      .empty
        call    i18_kb_pop
        mov     [bp + I18_AX], ax
        mov     byte [bp + I18_BX + 1], 0x01
        jmp     int18_done
.empty:
        mov     byte [bp + I18_BX + 1], 0x00
        jmp     int18_done

; Helper: pop 1 word from keyboard ring buffer (caller holds CLI, count > 0)
i18_kb_pop:
        mov     si, [WA_KB_HEAD]
        mov     ax, [si]
        add     si, 2
        cmp     si, WA_KB_BUF_END
        jb      .head_ok
        mov     si, WA_KB_BUF
.head_ok:
        mov     [WA_KB_HEAD], si
        dec     byte [WA_KB_COUNT]
        ret

; =============================================================================
; Text CRT Functions (AH = 0Ah .. 13h, 16h .. 18h)
; =============================================================================

; AH=0Ah: Set CRT Mode (AL: bit0=20/25 lines, bit1=40/80 cols, bit2=attr/vline, bit3=KAC dot/code)
i18_crt_set_mode:
        mov     bl, [bp + I18_AX]       ; Caller AL

        ; Record MEMB_CRT_STS_FLAG (0000:053C) with bit 7 = 24 kHz flag
        mov     al, bl
        and     al, 0x0F
        test    byte [WA_PRXCRT], 0x40
        jz      .sts_15k
        or      al, 0x80
.sts_15k:
        mov     [0x053C], al

        ; Update Mode FF1 (port 0x68):
        ;   bit 0 (0x00/0x01): vertical line (AL bit2=0 -> 0x00) vs attr (AL bit2=1 -> 0x01)
        mov     al, 0x00
        test    bl, 0x04
        jz      .ff1_attr
        mov     al, 0x01
.ff1_attr:
        out     0x68, al

        ;   bit 2 (0x04/0x05): 80 cols (0x04) vs 40 cols (0x05)
        mov     al, 0x04
        test    bl, 0x02
        jz      .ff1_80
        mov     al, 0x05
.ff1_80:
        out     0x68, al

        ;   bit 3 (0x06/0x07): 15 kHz 8x8 ANK (0x06) vs 24 kHz 8x16 ANK (0x07)
        mov     al, 0x06
        test    byte [WA_PRXCRT], 0x40
        jz      .ff1_font
        mov     al, 0x07
.ff1_font:
        out     0x68, al

        ;   bit 5 (0x0A/0x0B): KAC code access (AL bit3=0 -> 0x0A) vs dot access (0x0B)
        mov     al, 0x0A
        test    bl, 0x08
        jz      .ff1_kac
        mov     al, 0x0B
.ff1_kac:
        out     0x68, al

        ; Update CRTC parameters (PL/BL/CL/SSL) & raster height for 20 vs 25 lines:
        ;   24 kHz 25L: PL=0,  BL=15, CL=16, LR=15 (16 scanlines/row)
        ;   24 kHz 20L: PL=30, BL=17, CL=16, LR=19 (20 scanlines/row, 2-dot margin)
        ;   15 kHz 25L: PL=0,  BL=7,  CL=8,  LR=7  ( 8 scanlines/row)
        ;   15 kHz 20L: PL=31, BL=8,  CL=8,  LR=9  (10 scanlines/row, 1-dot margin)
        test    byte [WA_PRXCRT], 0x40  ; 24 kHz?
        jnz     .crtc_24k
        mov     dl, 0                   ; PL = 0
        mov     dh, 7                   ; BL = 7
        mov     cl, 8                   ; CL = 8
        mov     ch, 7                   ; LR = 7
        test    bl, 0x01                ; 20 lines?
        jz      .prog_crtc
        mov     dl, 31                  ; PL = 31 (-1 mod 32)
        mov     dh, 8                   ; BL = 8
        mov     ch, 9                   ; LR = 9 (10 scanlines/row)
        jmp     short .prog_crtc
.crtc_24k:
        mov     dl, 0                   ; PL = 0
        mov     dh, 15                  ; BL = 15
        mov     cl, 16                  ; CL = 16
        mov     ch, 15                  ; LR = 15
        test    bl, 0x01                ; 20 lines?
        jz      .prog_crtc
        mov     dl, 30                  ; PL = 30 (-2 mod 32)
        mov     dh, 17                  ; BL = 17
        mov     ch, 19                  ; LR = 19 (20 scanlines/row)
.prog_crtc:
        mov     al, dl
        out     0x70, al                ; PL
        mov     al, dh
        out     0x72, al                ; BL
        mov     al, cl
        out     0x74, al                ; CL
        xor     al, al
        out     0x76, al                ; SSL = 0
        mov     [0x053B], ch            ; Update MEMB_CRT_RASTER
        mov     [WA_CSR_LR], ch         ; Save lines-per-row for CSRFORM

        ; Master GDC PITCH = 80 words (standard 80-col memory stride)
        call    i18_gdc_m_wait
        mov     al, 0x47
        out     0x62, al
        mov     al, 80
        out     0x60, al
        call    i18_gdc_m_wait

        call    i18_apply_csrform
        jmp     int18_done

; AH=0Bh: Sense CRT Mode -> AL = MEMB_CRT_STS_FLAG (0000:053C)
;   bit 7 (0x80): 1 = 24 kHz high-res CRT
;   bit 3 (0x08): 0 = KAC code access, 1 = dot access
;   bit 2 (0x04): 1 = attribute mode, 0 = vertical line mode
;   bit 1 (0x02): 0 = 80 cols, 1 = 40 cols
;   bit 0 (0x01): 0 = 25 lines, 1 = 20 lines
i18_crt_get_mode:
        mov     al, [0x053C]
        mov     [bp + I18_AX], al
        jmp     int18_done

; AH=0Ch: Text display ON
i18_crt_disp_on:
        call    i18_gdc_m_wait
        mov     al, 0x0D                ; Master GDC START
        out     0x62, al
        call    i18_gdc_m_wait
        jmp     int18_done

; AH=0Dh: Text display OFF
i18_crt_disp_off:
        call    i18_gdc_m_wait
        mov     al, 0x0C                ; Master GDC STOP
        out     0x62, al
        call    i18_gdc_m_wait
        jmp     int18_done

; AH=0Eh: Set single display area (DX = TVRAM byte offset)
i18_crt_single_area:
        call    i18_gdc_m_wait
        mov     al, 0x70                ; SCROLL partition 0
        out     0x62, al
        mov     ax, [bp + I18_DX]
        shr     ax, 1                   ; Word offset
        out     0x60, al                ; SAD1 low
        mov     al, ah
        out     0x60, al                ; SAD1 high
        test    byte [WA_PRXCRT], 0x40  ; 24 kHz (400L) vs 15 kHz (200L)?
        jz      .single_15k
        mov     al, 0x00                ; SL1 = 400 (0x190 << 4 = 0x1900)
        out     0x60, al
        mov     al, 0x19
        out     0x60, al
        jmp     short .single_done
.single_15k:
        mov     al, 0x80                ; SL1 = 200 (0x0C8 << 4 = 0x0C80)
        out     0x60, al
        mov     al, 0x0C
        out     0x60, al
.single_done:
        call    i18_gdc_m_wait
        jmp     int18_done

; AH=0Fh: Set multiple display areas
; Input : BX:CX -> 4-byte records [start_byte_offset:u16, char_lines:u16]
;         DH    = starting partition index (0..3)
;         DL    = number of partitions to update (1..4)
i18_crt_multi_area:
        ; Ignored in 20-line mode (matches PC-9801 BIOS behavior)
        test    byte [0x053C], 0x01
        jnz     int18_done

        mov     dx, [bp + I18_DX]       ; DH = start index, DL = count
        cmp     dh, 4
        jae     int18_done
        or      dl, dl
        jz      int18_done
        mov     al, 4
        sub     al, dh                  ; Max remaining partitions (1..4)
        cmp     dl, al
        jbe     .cnt_ok
        mov     dl, al
.cnt_ok:
        ; Compute uPD7220 SCROLL opcode = 0x70 + (DH * 4)
        mov     al, dh
        shl     al, 1
        shl     al, 1
        add     al, 0x70

        call    i18_gdc_m_wait
        out     0x62, al                ; SCROLL starting at partition DH

        ; Shift count for converting character rows to GDC SL field (scanlines << 4):
        ;   24 kHz (16 scanlines/row): (rows * 16) << 4 = rows << 8
        ;   15 kHz ( 8 scanlines/row): (rows *  8) << 4 = rows << 7
        mov     bl, 7
        test    byte [WA_PRXCRT], 0x40
        jz      .shift_ok
        mov     bl, 8
.shift_ok:
        mov     es, [bp + I18_BX]
        mov     si, [bp + I18_CX]
        xor     cx, cx
        mov     cl, dl                  ; Loop count = partitions to write
.area_loop:
        push    cx
        mov     ax, [es:si]             ; Start TVRAM byte offset
        shr     ax, 1                   ; Word address
        out     0x60, al
        mov     al, ah
        out     0x60, al
        mov     ax, [es:si + 2]         ; Character row count
        mov     cl, bl                  ; 8 (24kHz) or 7 (15kHz)
        shl     ax, cl                  ; Encode (rows * dots_per_row) << 4
        out     0x60, al
        mov     al, ah
        out     0x60, al
        add     si, 4
        pop     cx
        loop    .area_loop
        call    i18_gdc_m_wait
        jmp     int18_done

; AH=10h: Set cursor blink mode (AL bit0: 0=blink, 1=steady)
i18_crt_csr_form:
        mov     al, [bp + I18_AX]       ; AL bit 0: 0=blink, 1=steady
        and     al, 0x01
        mov     [WA_CSR_BLINK], al
        mov     byte [WA_CSR_SHAPE], 0  ; Full block cursor (BL is not a parameter)
        call    i18_apply_csrform
        jmp     int18_done

; AH=11h: Cursor display ON
i18_crt_csr_on:
        mov     byte [WA_CSR_DISP], 0x80
        call    i18_apply_csrform
        jmp     int18_done

; AH=12h: Cursor display OFF
i18_crt_csr_off:
        mov     byte [WA_CSR_DISP], 0x00
        call    i18_apply_csrform
        jmp     int18_done

; Helper: Program Master GDC CSRFORM (0x4B) from saved cursor state
i18_apply_csrform:
        push    ax
        push    bx
        call    i18_gdc_m_wait
        mov     al, 0x4B                ; CSRFORM
        out     0x62, al

        ; Byte 0: bit 7 = cursor display ON/OFF, bits 4..0 = LR (lines-1)
        mov     bl, [WA_CSR_LR]
        or      bl, bl
        jnz     .lr_ok
        mov     bl, 15                  ; Default 16-dot character height
        test    byte [WA_PRXCRT], 0x40
        jnz     .lr_ok
        mov     bl, 7
.lr_ok:
        mov     al, bl
        and     al, 0x1F
        or      al, [WA_CSR_DISP]
        out     0x60, al

        ; Byte 1: bits 4..0 = top line (CTOP), bit 5 = non-blink (SC)
        ;   WA_CSR_SHAPE == 0 => full block (top=0); non-zero => underline near bottom
        xor     al, al
        cmp     byte [WA_CSR_SHAPE], 0
        je      .top_ok
        mov     al, bl
        cmp     al, 2
        jb      .top_ok
        sub     al, 2                   ; Underline cursor (last 2 scanlines)
.top_ok:
        cmp     byte [WA_CSR_BLINK], 0
        je      .blink_on
        or      al, 0x20                ; Steady cursor
.blink_on:
        out     0x60, al

        ; Byte 2: bits 7..3 = bottom line (CBOT = LR), bits 2..0 = blink rate
        mov     al, bl
        shl     al, 1
        shl     al, 1
        shl     al, 1
        or      al, 0x03                ; Standard blink rate
        out     0x60, al
        call    i18_gdc_m_wait

        pop     bx
        pop     ax
        ret

; AH=13h: Set cursor position (DX = TVRAM byte offset -> Master GDC CSRW)
i18_crt_csr_pos:
        call    i18_gdc_m_wait
        mov     al, 0x49                ; CSRW
        out     0x62, al
        mov     ax, [bp + I18_DX]
        shr     ax, 1                   ; TVRAM word address
        out     0x60, al
        mov     al, ah
        out     0x60, al
        xor     al, al
        out     0x60, al
        call    i18_gdc_m_wait
        jmp     int18_done

; AH=14h: Read CG font glyph via hardware CG-ROM ports (0xA1, 0xA3, 0xA5, 0xA9)
; Input : BX:CX = destination buffer, DX = character code:
;           DH == 0x00: ANK 8x8  -> header [1, 1] + 8 bytes
;           DH == 0x80: ANK 8x16 -> header [1, 2] + 16 bytes
;           else      : JIS 16x16 -> header [2, 2] + 32 bytes (L0,R0..L15,R15)
; Hardware CG port convention on PC-9801:
;   - Mode FF1 bit 5 = 1 (`OUT 0x68, 0x0B`) enables dot-access to port 0xA9;
;     restore code-access (`OUT 0x68, 0x0A`) on exit.
;   - ANK  : port 0xA1 = 0x00, port 0xA3 = ANK code (DL)
;   - Kanji: port 0xA1 = JIS2 (DL), port 0xA3 = JIS1 - 0x20 (DH - 0x20)
i18_cg_read:
        mov     es, [bp + I18_BX]
        mov     di, [bp + I18_CX]
        mov     dx, [bp + I18_DX]

        ; Enable CG dot-access mode (Mode FF1 bit 5 = 1)
        mov     al, 0x0B
        out     0x68, al

        or      dh, dh
        jz      .read_ank_8x8
        cmp     dh, 0x80
        je      .read_ank_8x16
        jmp     short .read_kanji

.read_ank_8x8:
        ; --- ANK 8x8 glyph (DH == 0x00, DL = 0x00..0xFF) ---
        mov     byte [es:di + 0], 1     ; Width = 1 (8 dots)
        mov     byte [es:di + 1], 1     ; Height = 1 (8 dots)
        add     di, 2

        xor     al, al
        out     0xA1, al                ; High = 0x00 (ANK)
        mov     al, dl
        out     0xA3, al                ; ANK code -> port 0xA3
        mov     al, 0x06                ; Select 8x8 ANK (Mode FF1 bit 3 = 0)
        out     0x68, al

        xor     cl, cl                  ; Line 0..7
.ank8_loop:
        mov     al, cl
        out     0xA5, al
        in      al, 0xA9
        stosb
        inc     cl
        cmp     cl, 8
        jb      .ank8_loop
        mov     al, 0x06                ; Restore ANK height from CRT mode
        test    byte [WA_PRXCRT], 0x40
        jz      .ank8_restore_ok
        mov     al, 0x07                ; 24 kHz: restore 8x16 ANK
.ank8_restore_ok:
        out     0x68, al
        jmp     short .cg_read_done

.read_ank_8x16:
        ; --- ANK 8x16 glyph (DH == 0x80, DL = 0x00..0xFF) ---
        mov     byte [es:di + 0], 1     ; Width = 1 (8 dots)
        mov     byte [es:di + 1], 2     ; Height = 2 (16 dots)
        add     di, 2

        xor     al, al
        out     0xA1, al                ; High = 0x00 (ANK)
        mov     al, dl
        out     0xA3, al                ; ANK code -> port 0xA3
        mov     al, 0x07                ; Select 8x16 ANK (Mode FF1 bit 3 = 1)
        out     0x68, al

        xor     cl, cl                  ; Line 0..15
.ank16_loop:
        mov     al, cl
        out     0xA5, al
        in      al, 0xA9
        stosb
        inc     cl
        cmp     cl, 16
        jb      .ank16_loop
        mov     al, 0x06                ; Restore ANK height from CRT mode
        test    byte [WA_PRXCRT], 0x40
        jz      .ank16_restore_ok
        mov     al, 0x07
.ank16_restore_ok:
        out     0x68, al
        jmp     short .cg_read_done

.read_kanji:
        ; --- JIS Kanji 16x16 glyph (DH = JIS1, DL = JIS2) ---
        mov     byte [es:di + 0], 2     ; Width = 2 (16 dots)
        mov     byte [es:di + 1], 2     ; Height = 2 (16 dots)
        add     di, 2

        mov     al, dl                  ; JIS2 -> port 0xA1
        out     0xA1, al
        mov     al, dh
        sub     al, 0x20                ; JIS1 - 0x20 -> port 0xA3
        out     0xA3, al

        xor     cl, cl                  ; Line 0..15
.kanji_loop:
        mov     al, cl
        or      al, 0x20                ; bit 5 = 1: Left half (8 dots)
        out     0xA5, al
        in      al, 0xA9
        stosb
        mov     al, cl                  ; bit 5 = 0: Right half (8 dots)
        out     0xA5, al
        in      al, 0xA9
        stosb
        inc     cl
        cmp     cl, 16
        jb      .kanji_loop

.cg_read_done:
        ; Restore KAC mode (Mode FF1 bit 5) from MEMB_CRT_STS_FLAG (0000:053C bit 3)
        mov     al, 0x0A                ; KAC code-access (bit 5 = 0)
        test    byte [0x053C], 0x08
        jz      .cg_read_kac_ok
        mov     al, 0x0B                ; KAC dot-access (bit 5 = 1)
.cg_read_kac_ok:
        out     0x68, al
        jmp     int18_done

; AH=1Ah: Define CG-RAM gaiji glyph via hardware ports (0xA1, 0xA3, 0xA5, 0xA9)
; Input : BX:CX = source buffer ([width, height, 32B]), DX = JIS gaiji code
i18_cg_write:
        mov     es, [bp + I18_BX]
        mov     si, [bp + I18_CX]
        mov     dx, [bp + I18_DX]

        mov     al, 0x0B                ; Enable CG dot-access mode (bit 5 = 1)
        out     0x68, al

        mov     al, dl                  ; JIS2 -> port 0xA1
        out     0xA1, al
        mov     al, dh
        sub     al, 0x20                ; JIS1 - 0x20 -> port 0xA3
        out     0xA3, al

        add     si, 2                   ; Skip [width, height] header
        xor     cl, cl
.gaiji_loop:
        mov     al, cl
        or      al, 0x20                ; Left half
        out     0xA5, al
        mov     al, [es:si]
        inc     si
        out     0xA9, al

        mov     al, cl                  ; Right half
        out     0xA5, al
        mov     al, [es:si]
        inc     si
        out     0xA9, al

        inc     cl
        cmp     cl, 16
        jb      .gaiji_loop

        ; Restore KAC mode (Mode FF1 bit 5) from MEMB_CRT_STS_FLAG (0000:053C bit 3)
        mov     al, 0x0A
        test    byte [0x053C], 0x08
        jz      .cg_write_kac_ok
        mov     al, 0x0B
.cg_write_kac_ok:
        out     0x68, al
        jmp     int18_done

; AH=1Bh: Set KCG access mode (AL=00h code access, AL=01h dot access)
i18_cg_set_mode:
        mov     al, [bp + I18_AX]       ; Caller AL
        cmp     al, 0x00
        je      .kac_code
        cmp     al, 0x01
        je      .kac_dot
        jmp     int18_done              ; Ignore unsupported values safely
.kac_code:
        and     byte [0x053C], 0xF7     ; MEMB_CRT_STS_FLAG bit 3 = 0 (code)
        mov     al, 0x0A                ; Mode FF1 bit 5 = 0 (KAC code access)
        out     0x68, al
        jmp     int18_done
.kac_dot:
        or      byte [0x053C], 0x08     ; MEMB_CRT_STS_FLAG bit 3 = 1 (dot)
        mov     al, 0x0B                ; Mode FF1 bit 5 = 1 (KAC dot access)
        out     0x68, al
        jmp     int18_done

; AH=16h: Initialize Text VRAM (DL = char, DH = attr; protects MSW A3FE0-A3FFF!)
i18_tvram_init:
        mov     ax, SEG_TVRAM
        mov     es, ax

        ; Fill text character plane (A000:0000..1FFF = 4096 words)
        xor     di, di
        xor     ah, ah
        mov     al, [bp + I18_DX]       ; DL = char
        mov     cx, 0x1000
        rep     stosw

        ; Fill text attribute plane (A000:2000..3FDF = 4080 words, stopping at 3FE0h!)
        mov     di, 0x2000
        xor     ah, ah
        mov     al, [bp + I18_DX + 1]   ; DH = attr
        mov     cx, 0x0FF0
        rep     stosw
        jmp     int18_done

; AH=17h: BEEP ON
i18_beep_on:
        mov     al, 0x06                ; System Port C bit 3 = 0 (unmute)
        out     0x37, al
        jmp     int18_done

; AH=18h: BEEP OFF
i18_beep_off:
        mov     al, 0x07                ; System Port C bit 3 = 1 (mute)
        out     0x37, al
        jmp     int18_done

; =============================================================================
; Graphics Functions (AH = 40h .. 44h)
; =============================================================================

; AH=40h: Graphics display ON
i18_gr_disp_on:
        or      byte [WA_PRXCRT], 0x80  ; PRXCRT bit 7 = graphics display ON
        call    i18_gdc_s_wait
        mov     al, 0x0D                ; Slave GDC START
        out     0xA2, al
        call    i18_gdc_s_wait
        jmp     int18_done

; AH=41h: Graphics display OFF
i18_gr_disp_off:
        and     byte [WA_PRXCRT], 0x7F  ; PRXCRT bit 7 = graphics display OFF
        call    i18_gdc_s_wait
        mov     al, 0x0C                ; Slave GDC STOP
        out     0xA2, al
        call    i18_gdc_s_wait
        jmp     int18_done

; AH=42h: Set graphics display area/mode (CH)
;   CH bits 7..6: 00=200L lower, 01=200L lower, 10=200L upper, 11=400L all
;   CH bit 5    : 0=color, 1=mono
;   CH bit 4    : 0=bank 0, 1=bank 1
i18_gr_set_area:
        mov     bl, [bp + I18_CX + 1]   ; Caller CH

        ; Display bank select (port 0xA4): bit 4 of CH -> bit 0 of port 0xA4
        xor     al, al
        test    bl, 0x10
        jz      .bank0
        mov     al, 0x01
.bank0:
        out     0xA4, al

        ; Color (0x02) vs Monochrome (0x03) on Mode FF1 (port 0x68 bit 1)
        mov     al, 0x02                ; Color
        test    bl, 0x20
        jz      .color_ok
        mov     al, 0x03                ; Monochrome
.color_ok:
        out     0x68, al

        ; 24 kHz vs 15 kHz Mode FF1 bit 4 & Slave GDC CSRFORM LR:
        ;   15 kHz: Mode FF1 bit 4 = 0 (0x08), SL1 = 200 lines (0x0C80)
        ;   24 kHz + 400L (CH bits 7..6 == 11):
        ;           Mode FF1 bit 4 = 0 (0x08), Slave CSRFORM LR = 0 (1 scanline/row), SL1 = 400 lines (0x1900)
        ;   24 kHz + 200L (CH bits 7..6 != 11):
        ;           Mode FF1 bit 4 = 1 (0x09), Slave CSRFORM LR = 1 (2 scanlines/row), SL1 = 400 lines (0x1900)
        test    byte [WA_PRXCRT], 0x40  ; 24 kHz monitor?
        jz      .mode_15k

        mov     al, bl
        and     al, 0xC0
        cmp     al, 0xC0
        je      .mode_24k_400

        ; 24 kHz, 200-line vertically doubled mode
        mov     al, 0x09                ; Mode FF1 bit 4 = 1 (200L double)
        out     0x68, al
        mov     cl, 0x01                ; Slave GDC CSRFORM LR = 1 (2 lines/row)
        jmp     short .set_slave_csrform

.mode_24k_400:
        ; 24 kHz, 400-line full resolution mode
        mov     al, 0x08                ; Mode FF1 bit 4 = 0 (400L normal)
        out     0x68, al
        xor     cl, cl                  ; Slave GDC CSRFORM LR = 0 (1 line/row)

.set_slave_csrform:
        call    i18_gdc_s_wait
        mov     al, 0x4B                ; Slave GDC CSRFORM
        out     0xA2, al
        mov     al, cl
        out     0xA0, al                ; LR (0=400L, 1=200L)
        call    i18_gdc_s_wait
        mov     cx, 0x1900              ; SL1 = 400 lines (0x190 << 4)
        jmp     short .set_slave_scroll

.mode_15k:
        mov     al, 0x08                ; Mode FF1 bit 4 = 0
        out     0x68, al
        mov     cx, 0x0C80              ; SL1 = 200 lines (0x0C8 << 4)

.set_slave_scroll:
        ; Update Slave GDC SCROLL SAD1 + SL1:
        ;   CH bit 7 == 0 (00/01 = 200L lower half): SAD1 = 200 * 40 = 0x1F40
        ;   CH bit 7 == 1 (10/11 = 200L upper/400L): SAD1 = 0x0000
        xor     dx, dx
        test    bl, 0x80
        jnz     .sad_ok
        mov     dx, 200 * 40            ; 0x1F40 word offset
.sad_ok:
        call    i18_gdc_s_wait
        mov     al, 0x70                ; Slave GDC SCROLL
        out     0xA2, al
        mov     al, dl
        out     0xA0, al                ; SAD1 low
        mov     al, dh
        out     0xA0, al                ; SAD1 high
        mov     al, cl
        out     0xA0, al                ; SL1 low nibble << 4
        mov     al, ch
        out     0xA0, al                ; SL1 high bits
        call    i18_gdc_s_wait
        jmp     int18_done

; AH=43h: Set digital 8-color palette from UCWTBL at DS:BX (GBCPC at +4..+7)
;   GBCPC[0] (+4): hi=color6, lo=color7   GBCPC[1] (+5): hi=color4, lo=color5
;   GBCPC[2] (+6): hi=color2, lo=color3   GBCPC[3] (+7): hi=color0, lo=color1
;   Hardware ports: 0xA8=(c3<<4)|c7, 0xAA=(c1<<4)|c5, 0xAC=(c2<<4)|c6, 0xAE=(c0<<4)|c4
i18_gr_set_pal:
        mov     es, [bp + I18_DS]       ; Caller DS
        mov     si, [bp + I18_BX]       ; Caller BX (UCWTBL)
        mov     cl, 4

        ; Port 0xA8 (degpal[3]): (c3 << 4) | c7
        mov     al, [es:si + 6]         ; GBCPC[2] lo = c3
        shl     al, cl
        mov     ah, [es:si + 4]         ; GBCPC[0] lo = c7
        and     ah, 0x0F
        or      al, ah
        out     0xA8, al

        ; Port 0xAA (degpal[1]): (c1 << 4) | c5
        mov     al, [es:si + 7]         ; GBCPC[3] lo = c1
        shl     al, cl
        mov     ah, [es:si + 5]         ; GBCPC[1] lo = c5
        and     ah, 0x0F
        or      al, ah
        out     0xAA, al

        ; Port 0xAC (degpal[2]): (c2 << 4) | c6
        mov     al, [es:si + 6]         ; GBCPC[2] hi = c2
        and     al, 0xF0
        mov     ah, [es:si + 4]         ; GBCPC[0] hi = c6
        shr     ah, cl
        or      al, ah
        out     0xAC, al

        ; Port 0xAE (degpal[0]): (c0 << 4) | c4
        mov     al, [es:si + 7]         ; GBCPC[3] hi = c0
        and     al, 0xF0
        mov     ah, [es:si + 5]         ; GBCPC[1] hi = c4
        shr     ah, cl
        or      al, ah
        out     0xAE, al
        jmp     int18_done

; AH=44h: Set border color from UCWTBL GBBCC ([DS:BX + 01h] -> port 0x6C)
i18_gr_set_border:
        mov     es, [bp + I18_DS]       ; Caller DS
        mov     si, [bp + I18_BX]       ; Caller BX (UCWTBL)
        mov     al, [es:si + 0x01]      ; GBBCC
        out     0x6C, al
        jmp     int18_done

; AH=4Ah: Set Slave GDC drawing timing mode
; Input : CH = 06h (flash drawing) / 16h (flashless drawing); bit 4 = F bit
i18_gr_set_timing:
        mov     al, [bp + I18_CX + 1]   ; Caller CH
        and     al, 0x10                ; Bit 4: 0=flash, 1=flashless
        and     byte [WA_PRXDUPD], 0xEF
        or      [WA_PRXDUPD], al
        or      al, 0x06                ; Slave GDC SYNC P0: graphics + refresh + F
        mov     bl, al
        mov     bh, 0x0E                ; SYNC (display OFF)
        test    byte [WA_PRXCRT], 0x80
        jz      .timing_sync
        mov     bh, 0x0F                ; SYNC (display ON)
.timing_sync:
        call    i18_gdc_s_wait
        mov     al, bh
        out     0xA2, al
        mov     al, bl
        out     0xA0, al
        call    i18_gdc_s_wait
        jmp     int18_done

; Plane segment lookup table for AH=45h / AH=46h (B, R, G, E)
i18_plane_segs:
        dw      0xA800, 0xB000, 0xB800, 0xE000

; AH=45h: Write graphic dot pattern from ES:[GBWDPA] to G-VRAM
; Input : CH    = screen/plane spec (same as AH=47h/48h/49h)
;         DS:BX = UCWTBL (+00h GBON_PTN, +02h GBDOTU, +08h GBSX1, +0Ah GBSY1,
;                         +0Ch GBLNG1, +0Eh GBWDPA)
;         ES    = segment of source pattern buffer (MSB-first packed bitstream)
i18_gr_write_pat:
        xor     al, al
        out     0x7C, al                ; Disable GRCG before direct VRAM access
        call    i18_gdc_s_wait_draw

        mov     es, [bp + I18_DS]       ; Caller DS (UCWTBL)
        mov     si, [bp + I18_BX]       ; Caller BX

        mov     cx, [es:si + 0x0C]      ; GBLNG1 = horizontal dot count
        or      cx, cx
        jz      .wp_done

        mov     dx, [es:si + 0x08]      ; GBSX1
        cmp     dx, 640
        jae     .wp_done
        mov     ax, 640
        sub     ax, dx                  ; Max remaining dots on row
        cmp     cx, ax
        jbe     .wp_cnt_ok
        mov     cx, ax
.wp_cnt_ok:
        mov     ax, [es:si + 0x0A]      ; GBSY1
        test    byte [bp + I18_CX + 1], 0x40
        jz      .wp_y_ok
        add     ax, 200
.wp_y_ok:
        cmp     ax, 400
        jae     .wp_done
        mov     bx, 80
        push    dx
        mul     bx                      ; AX = y * 80
        pop     dx
        mov     di, ax                  ; DI = row byte offset

        mov     al, [bp + I18_CX + 1]   ; Caller CH
        mov     bl, al
        and     bl, 0x30
        cmp     bl, 0x30
        je      .wp_multi_or_p3

        ; Single plane 0/1/2 (B/R/G)
        shr     bl, 1
        shr     bl, 1
        shr     bl, 1                   ; BL = plane_idx * 2 (0, 2, 4)
        xor     bh, bh
        mov     ax, [cs:i18_plane_segs + bx]
        mov     bh, [es:si + 0x02]      ; GBDOTU
        and     bh, 0x03
        and     byte [WA_PRXDUPD], 0xFC
        or      [WA_PRXDUPD], bh
        call    i18_pat_write_plane
        jmp     short .wp_done

.wp_multi_or_p3:
        test    al, 0x01
        jz      .wp_multi_3p
        test    al, 0x08
        jnz     .wp_multi_4p

        ; Single Plane 3 (E = 0xE000)
        mov     ax, 0xE000
        mov     bh, [es:si + 0x02]      ; GBDOTU
        and     bh, 0x03
        and     byte [WA_PRXDUPD], 0xFC
        or      [WA_PRXDUPD], bh
        call    i18_pat_write_plane
        jmp     short .wp_done

.wp_multi_3p:
        mov     ah, 3
        jmp     short .wp_multi_go
.wp_multi_4p:
        mov     ah, 4
.wp_multi_go:
        mov     bl, [es:si + 0x00]      ; GBON_PTN
        xor     bp, bp                  ; BP = plane index * 2 (0, 2, 4, 6)
.wp_plane_loop:
        mov     bh, 2                   ; Reset (0)
        shr     bl, 1
        jnc     .wp_m_ok
        mov     bh, 3                   ; Set (1)
.wp_m_ok:
        push    ax
        push    bx
        push    cx
        push    dx
        push    di
        push    bp
        mov     ax, [cs:i18_plane_segs + bp]
        mov     bp, sp
        add     bp, 12                  ; Restore original BP frame pointer!
        call    i18_pat_write_plane
        pop     bp
        pop     di
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        add     bp, 2
        dec     ah
        jnz     .wp_plane_loop
        ; Restore BP frame pointer from SP (Wait: BP was clobbered by loop!)
        mov     bp, sp
        ; Multi-plane completion: align WA_PRXDUPD low 2 bits to Set(3)
        and     byte [WA_PRXDUPD], 0xFC
        or      byte [WA_PRXDUPD], 0x03

.wp_done:
        jmp     int18_done

; Helper: Write CX horizontal pattern dots to one G-VRAM plane
; Input : AX    = G-VRAM plane segment (A800/B000/B800/E000)
;         BH    = WDAT mode (0=Replace, 1=XOR, 2=Reset, 3=Set)
;         CX    = clamped dot count (>= 1)
;         DX    = GBSX1 (0..639)
;         DI    = y * 80
;         ES:SI = UCWTBL (source buffer offset at [es:si + 0x0E])
;         BP    = INT 18h frame pointer (caller ES at [bp + I18_ES])
; Preserves: DS, ES, SI, BP
i18_pat_write_plane:
        push    ds
        push    es
        push    si

        mov     si, [es:si + 0x0E]      ; GBWDPA offset in caller ES
        mov     es, ax                  ; ES = G-VRAM plane segment
        mov     ds, [ss:bp + I18_ES]    ; DS = caller ES (source pattern seg)

        ; Compute starting G-VRAM byte DI = y*80 + (DX >> 3) and bit mask AH = 0x80 >> (DX & 7)
        mov     ax, dx
        shr     ax, 1
        shr     ax, 1
        shr     ax, 1
        add     di, ax
        push    cx
        mov     cl, dl
        and     cl, 0x07
        mov     ah, 0x80
        shr     ah, cl                  ; AH = destination bit mask
        pop     cx

        mov     dh, 0                   ; DH = remaining bits in current source byte BL
.wp_dot_loop:
        or      dh, dh
        jnz     .wp_have_bits
        lodsb                           ; AL = [DS:SI++]
        mov     bl, al
        mov     dh, 8
.wp_have_bits:
        dec     dh
        shl     bl, 1                   ; CF = next pattern bit (MSB-first)
        jnc     .wp_bit_zero

        ; Pattern bit == 1
        cmp     bh, 0x01
        je      .wp_do_xor
        cmp     bh, 0x02
        je      .wp_do_clr
        ; Mode 0 (Replace) or Mode 3 (Set): set bit
        or      [es:di], ah
        jmp     short .wp_next_dot
.wp_do_xor:
        xor     [es:di], ah
        jmp     short .wp_next_dot
.wp_do_clr:
        mov     al, ah
        not     al
        and     [es:di], al
        jmp     short .wp_next_dot

.wp_bit_zero:
        ; Pattern bit == 0: only Mode 0 (Replace) clears bit; XOR/Reset/Set keep pixel
        or      bh, bh
        jnz     .wp_next_dot
        mov     al, ah
        not     al
        and     [es:di], al

.wp_next_dot:
        ror     ah, 1
        jnc     .wp_same_byte
        inc     di
.wp_same_byte:
        loop    .wp_dot_loop

        pop     si
        pop     es
        pop     ds
        ret

; AH=46h: Read graphic dot pattern from G-VRAM into ES:[GBRBUF1..3]
; Input : CH    = screen/plane spec (same as AH=45h/47h)
;         DS:BX = UCWTBL (+08h GBSX1, +0Ah GBSY1, +0Ch GBLNG1,
;                         +10h GBRBUF1, +12h GBRBUF2, +14h GBRBUF3)
;         ES    = segment of destination read buffer(s)
i18_gr_read_pat:
        xor     al, al
        out     0x7C, al                ; Disable GRCG before direct VRAM read
        call    i18_gdc_s_wait_draw

        mov     es, [bp + I18_DS]       ; Caller DS (UCWTBL)
        mov     si, [bp + I18_BX]       ; Caller BX

        mov     cx, [es:si + 0x0C]      ; GBLNG1 = horizontal dot count
        or      cx, cx
        jz      .rp_done

        mov     ax, [es:si + 0x0A]      ; GBSY1
        test    byte [bp + I18_CX + 1], 0x40
        jz      .rp_y_ok
        add     ax, 200
.rp_y_ok:
        cmp     ax, 400
        jae     .rp_done
        mov     bx, 80
        mul     bx
        mov     bx, ax                  ; BX = y * 80
        mov     dx, [es:si + 0x08]      ; DX = GBSX1

        mov     al, [bp + I18_CX + 1]   ; Caller CH
        mov     ah, al
        and     ah, 0x30
        cmp     ah, 0x30
        je      .rp_multi_or_p3

        ; Single plane 0/1/2 -> ES:[GBRBUF1]
        shr     ah, 1
        shr     ah, 1
        shr     ah, 1                   ; AH = plane_idx * 2 (0, 2, 4)
        push    bx
        xor     bx, bx
        mov     bl, ah
        mov     ax, [cs:i18_plane_segs + bx]
        pop     bx
        mov     di, [es:si + 0x10]      ; GBRBUF1
        call    i18_pat_read_plane
        jmp     short .rp_done

.rp_multi_or_p3:
        test    al, 0x01
        jz      .rp_multi_3p
        test    al, 0x08
        jnz     .rp_multi_3p            ; UCWTBL only has GBRBUF1..3 (+10h..+14h)

        ; Single Plane 3 (E = 0xE000) -> ES:[GBRBUF1]
        mov     ax, 0xE000
        mov     di, [es:si + 0x10]      ; GBRBUF1
        call    i18_pat_read_plane
        jmp     short .rp_done

.rp_multi_3p:
        ; Multi-plane: B -> GBRBUF1, R -> GBRBUF2, G -> GBRBUF3
        mov     ax, 0xA800
        mov     di, [es:si + 0x10]      ; GBRBUF1
        call    i18_pat_read_plane
        mov     ax, 0xB000
        mov     di, [es:si + 0x12]      ; GBRBUF2
        call    i18_pat_read_plane
        mov     ax, 0xB800
        mov     di, [es:si + 0x14]      ; GBRBUF3
        call    i18_pat_read_plane

.rp_done:
        jmp     int18_done

; Helper: Read CX horizontal dots from one G-VRAM plane into caller ES:DI
; Input : AX = G-VRAM plane segment
;         BX = y * 80
;         CX = dot count (>= 1)
;         DX = start X (GBSX1)
;         DI = destination offset in caller ES
;         BP = INT 18h frame pointer (caller ES at [bp + I18_ES])
; Preserves: BX, CX, DX, SI, DS, ES, BP
i18_pat_read_plane:
        push    ds
        push    es
        push    bx
        push    cx
        push    dx
        push    si

        mov     ds, ax                  ; DS = G-VRAM plane segment
        mov     es, [ss:bp + I18_ES]    ; ES = caller ES (dest buffer)

        ; Starting source byte SI = y*80 + (DX >> 3), bit mask AH = 0x80 >> (DX & 7)
        mov     si, dx
        shr     si, 1
        shr     si, 1
        shr     si, 1
        add     si, bx
        push    cx
        mov     cl, dl
        and     cl, 0x07
        mov     ah, 0x80
        shr     ah, cl
        pop     cx

        xor     bl, bl                  ; BL = packed output byte accumulator
        xor     bh, bh                  ; BH = bits accumulated in BL (0..7)
.rp_dot_loop:
        shl     bl, 1
        cmp     dx, 640
        jae     .rp_oob
        test    [ds:si], ah
        jz      .rp_bit_ok
        or      bl, 0x01
.rp_bit_ok:
        ror     ah, 1
        jnc     .rp_oob
        inc     si
.rp_oob:
        inc     dx
        inc     bh
        cmp     bh, 8
        jb      .rp_next
        mov     al, bl
        stosb
        xor     bl, bl
        xor     bh, bh
.rp_next:
        loop    .rp_dot_loop

        ; Flush trailing partial byte (MSB-aligned, remaining low bits = 0)
        or      bh, bh
        jz      .rp_ret
        mov     cl, 8
        sub     cl, bh
        shl     bl, cl
        mov     al, bl
        stosb

.rp_ret:
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     es
        pop     ds
        ret

; AH=47h/48h: Draw dot / line / rectangle / arc via Slave uPD7220 GDC
; AH=49h    : Draw graphic character via Slave uPD7220 GDC (TEXTW + VECTW + TEXTE)
; Input : CH    = bit6    : 0=upper/400L, 1=lower 200L (+200 lines)
;                 bits5..4: 00=B, 01=R, 10=G, 11=multi-plane or Plane 3(E)
;                 When bits5..4 == 11:
;                   bit0 == 0            -> 3-plane color (B, R, G via GBON_PTN)
;                   bit0 == 1, bit3 == 0 -> single Plane 3 (E, GBDOTU)
;                   bit0 == 1, bit3 == 1 -> 4-plane 16-color (B, R, G, E via GBON_PTN)
;         DS:BX = UCWTBL:
;                 +00h GBON_PTN (u8)  : color plane bits (B=bit0, R=bit1, G=bit2, E=bit3)
;                 +02h GBDOTU   (u8)  : single-plane WDAT mode (0=Rep,1=XOR,2=Res,3=Set)
;                 +03h GBDSP    (u8)  : drawing direction 0..7 (+ bit7=slant for AH=49h)
;                 +08h GBSX1    (u16) : start X
;                 +0Ah GBSY1    (u16) : start Y
;                 +0Ch GBLNG1   (u16) : arc dot count DC (AH=48h) / 1st dir dots (AH=49h)
;                 +16h GBSX2    (u16) : end X (AH=47h)
;                 +18h GBSY2    (u16) : end Y (AH=47h)
;                 +1Ah GBMDOT   (u16) : arc masking dots DM (AH=48h)
;                 +1Ch GBCIR    (u16) : circle/arc radius r (AH=48h)
;                 +1Eh GBLNG2   (u16) : 2nd dir dots (AH=49h; DC = GBLNG2 - 1)
;                 +20h GBDOT1..8      : 16-bit line style (AH=47h/48h) / 8B glyph (AH=49h)
;                 +28h GBDTYP   (u8)  : 0=dot, 1=line, 2=rectangle, >=3(4)=arc
i18_gr_draw_vec:
        mov     ax, i18_gdc_draw_vec_plane
        jmp     short i18_gr_run_planes

i18_gr_draw_gchr:
        mov     ax, i18_gdc_draw_gchr_plane

i18_gr_run_planes:
        push    ax                      ; [bp - 2] = per-plane GDC worker routine
        mov     es, [bp + I18_DS]       ; Caller DS
        mov     si, [bp + I18_BX]       ; Caller BX -> UCWTBL

        ; Ensure GRCG is disabled so per-plane Slave GDC writes aren't redirected
        xor     al, al
        out     0x7C, al

        ; Compute 14-bit word offset inside plane: ((SY1 + (CH.6 ? 200 : 0)) * 40 + (SX1 >> 4)) & 3FFFh
        mov     ax, [es:si + 0x0A]      ; GBSY1
        test    byte [bp + I18_CX + 1], 0x40
        jz      .gr_y_ok
        add     ax, 200
.gr_y_ok:
        mov     dx, 40
        mul     dx                      ; AX = y * 40 (low 16 bits)
        mov     dx, [es:si + 0x08]      ; GBSX1
        mov     bl, dl
        mov     cl, 4
        shr     dx, cl                  ; SX1 >> 4
        add     ax, dx
        and     ax, 0x3FFF
        mov     di, ax                  ; DI = 14-bit in-plane EAD

        and     bl, 0x0F
        shl     bl, cl                  ; BL = (SX1 & 0x0F) << 4 (dAD byte)

        mov     al, [bp + I18_CX + 1]   ; Caller CH
        mov     dl, al
        and     dl, 0x30
        cmp     dl, 0x30
        je      .gr_multi_or_p3

        ; Single plane 0/1/2 (B=0x4000, R=0x8000, G=0xC000):
        ;   ((CH & 0x30) + 0x10) << 10 = (((CH & 0x30) + 0x10) << 2) << 8
        add     dl, 0x10
        shl     dl, 1
        shl     dl, 1                   ; 0x40 (B), 0x80 (R), or 0xC0 (G)
        xor     dh, dh
        xchg    dl, dh                  ; DX = 0x4000, 0x8000, or 0xC000
        or      di, dx
        mov     bh, [es:si + 0x02]      ; GBDOTU
        and     bh, 0x03
        call    word [bp - 2]
        jmp     short .gr_exit

.gr_multi_or_p3:
        ; CH bits 5..4 == 11:
        ;   bit0 == 0            -> 3-plane color (B, R, G)
        ;   bit0 == 1, bit3 == 0 -> single Plane 3 (E, EAD base 0x0000)
        ;   bit0 == 1, bit3 == 1 -> 4-plane 16-color (B, R, G, E)
        test    al, 0x01
        jz      .gr_multi_3p
        test    al, 0x08
        jnz     .gr_multi_4p

        ; Single Plane 3 (E: GDC EAD base 0x0000)
        mov     bh, [es:si + 0x02]      ; GBDOTU
        and     bh, 0x03
        call    word [bp - 2]
        jmp     short .gr_exit

.gr_multi_3p:
        mov     cx, 3
        jmp     short .gr_multi_start
.gr_multi_4p:
        mov     cx, 4
.gr_multi_start:
        ; Multi-plane color mode (B=0x4000, R=0x8000, G=0xC000[, E=0x0000])
        add     di, 0x4000              ; Start at Plane 0 (Blue: 0x4000)
        mov     dl, [es:si + 0x00]      ; GBON_PTN color bits (bit0=B,1=R,2=G,3=E)
.gr_plane_loop:
        mov     bh, 2                   ; Default: WDAT Reset (clear plane)
        shr     dl, 1
        jnc     .gr_mod_ok
        mov     bh, 3                   ; Bit set: WDAT Set (draw plane)
.gr_mod_ok:
        push    cx
        push    dx
        call    word [bp - 2]
        pop     dx
        pop     cx
        add     di, 0x4000              ; Next plane (4000 -> 8000 -> C000 -> 0000)
        loop    .gr_plane_loop

        ; Align WA_PRXDUPD low 2 bits & Slave GDC WDAT mode to Set(3) after
        ; multi-plane drawing, matching real PC-9801 BIOS behavior even when
        ; the final plane used Reset(2).
        mov     al, [WA_PRXDUPD]
        and     al, 0x03
        cmp     al, 0x03
        je      .gr_exit
        or      byte [WA_PRXDUPD], 0x03
        call    i18_gdc_s_wait
        mov     al, 0x23                ; WDAT Set(3)
        out     0xA2, al
        call    i18_gdc_s_wait

.gr_exit:
        pop     ax                      ; Discard saved worker pointer
        jmp     int18_done

; Helper: Issue TEXTW + WDAT(mod) + CSRW + VECTW + VECTE for one plane (AH=47h/48h)
; Input : DI    = full 16-bit Slave GDC EAD (plane_base | offset)
;         BL    = dAD byte ((SX1 & 0x0F) << 4)
;         BH    = WDAT MOD (0=Replace, 1=XOR, 2=Reset, 3=Set)
;         ES:SI = UCWTBL
;         DS    = 0x0000
; Clobbers: AX, CX, DX
i18_gdc_draw_vec_plane:
        call    i18_gdc_s_wait_draw

        ; Reload 16-bit line style pattern (TEXTW 0x78) for each plane.
        ; UCWTBL GBDOT1 is MSB-first (bit 15 -> bit 0), while uPD7220 TEXTW shifts
        ; out LSB-first (P0 bit 0..7, P1 bit 0..7), so bit-reverse the 16-bit word.
        mov     ax, [es:si + 0x20]      ; GBDOT1
        xor     dx, dx
        mov     cx, 16
.rev_pat:
        shl     ax, 1
        rcr     dx, 1
        loop    .rev_pat
        mov     al, 0x78
        out     0xA2, al
        mov     al, dl                  ; TEXTW P0
        out     0xA0, al
        mov     al, dh                  ; TEXTW P1
        out     0xA0, al

        ; Set WDAT drawing mode (0x20 | mod) & record in PRXDUPD low 2 bits
        mov     al, bh
        and     al, 0x03
        and     byte [WA_PRXDUPD], 0xFC
        or      [WA_PRXDUPD], al
        or      al, 0x20
        out     0xA2, al

        ; Set Slave GDC start cursor (CSRW 0x49)
        mov     al, 0x49
        out     0xA2, al
        mov     ax, di
        out     0xA0, al                ; EAD low
        mov     al, ah
        out     0xA0, al                ; EAD high
        mov     al, bl                  ; dAD << 4
        out     0xA0, al

        ; Drain FIFO before VECTW + VECTE (keeps bursts within 16-byte uPD7220 FIFO)
        call    i18_gdc_s_wait

        ; Dispatch on GBDTYP (0=dot, 1=line, 2=rectangle, >=3(4)=arc)
        mov     al, [es:si + 0x28]
        cmp     al, 0x01
        je      .draw_line
        cmp     al, 0x02
        je      .draw_rect
        cmp     al, 0x03
        jae     .draw_arc

        ; --- GBDTYP == 0: Dot (1-pixel vector via VECTW line DC=0) ---
        mov     al, 0x4C                ; VECTW
        out     0xA2, al
        mov     al, 0x08                ; Line, dir=0
        out     0xA0, al
        xor     al, al
        mov     cx, 8                   ; DC=0, D=0, D2=0, D1=0
.dot_zero:
        out     0xA0, al
        loop    .dot_zero
        jmp     .exec_vecte

.draw_arc:
        ; --- GBDTYP >= 3 (canonically 4): Circle / Arc ---
        ; VECTW: P0 = 0x20 | (GBDSP & 0x07), DC = GBLNG1,
        ;        D = GBCIR - 1, D2 = 2 * (GBCIR - 1), D1 = -1, DM = GBMDOT
        mov     al, 0x4C                ; VECTW
        out     0xA2, al
        mov     al, [es:si + 0x03]      ; GBDSP (octant direction 0..7)
        and     al, 0x07
        or      al, 0x20                ; Arc figure type | dir
        out     0xA0, al                ; P0

        mov     ax, [es:si + 0x0C]      ; GBLNG1 (DC)
        and     ax, 0x3FFF
        out     0xA0, al
        mov     al, ah
        out     0xA0, al

        mov     ax, [es:si + 0x1C]      ; GBCIR (radius)
        dec     ax                      ; r - 1
        mov     dx, ax
        and     ax, 0x3FFF              ; D = (r - 1) & 0x3FFF
        out     0xA0, al
        mov     al, ah
        out     0xA0, al

        shl     dx, 1                   ; D2 = (2 * (r - 1)) & 0x3FFF
        and     dx, 0x3FFF
        mov     al, dl
        out     0xA0, al
        mov     al, dh
        out     0xA0, al

        mov     al, 0xFF                ; D1 = -1 (0x3FFF)
        out     0xA0, al
        mov     al, 0x3F
        out     0xA0, al

        mov     ax, [es:si + 0x1A]      ; GBMDOT (DM)
        and     ax, 0x3FFF
        out     0xA0, al
        mov     al, ah
        out     0xA0, al
        jmp     .exec_vecte

.draw_rect:
        ; --- GBDTYP == 2: Rectangle ---
        ; DX = |SY2 - SY1| (height), CX = |SX2 - SX1| (width)
        mov     dx, [es:si + 0x18]
        sub     dx, [es:si + 0x0A]
        jns     .rect_dy_ok
        neg     dx
.rect_dy_ok:
        and     dx, 0x3FFF
        mov     cx, [es:si + 0x16]
        sub     cx, [es:si + 0x08]
        jns     .rect_dx_ok
        neg     cx
.rect_dx_ok:
        and     cx, 0x3FFF

        mov     al, 0x4C                ; VECTW
        out     0xA2, al
        mov     al, 0x40                ; Rectangle, dir=0
        out     0xA0, al
        mov     al, 0x03                ; DC = 3 (4 sides)
        out     0xA0, al
        xor     al, al
        out     0xA0, al
        mov     al, dl                  ; D = height
        out     0xA0, al
        mov     al, dh
        out     0xA0, al
        mov     al, cl                  ; D2 = width
        out     0xA0, al
        mov     al, ch
        out     0xA0, al
        mov     al, 0xFF                ; D1 = -1 (0x3FFF)
        out     0xA0, al
        mov     al, 0x3F
        out     0xA0, al
        mov     al, dl                  ; DM = height
        out     0xA0, al
        mov     al, dh
        out     0xA0, al
        jmp     .exec_vecte

.draw_line:
        ; --- GBDTYP == 1: Line (8-octant uPD7220 Bresenham) ---
        mov     cx, [es:si + 0x16]
        sub     cx, [es:si + 0x08]      ; CX = dx = SX2 - SX1
        mov     dx, [es:si + 0x18]
        sub     dx, [es:si + 0x0A]      ; DX = dy = SY2 - SY1

        xor     ah, ah                  ; Octant table index bits: (dx<0)<<2 | (dy<0)<<1 | (adx>ady)
        or      cx, cx
        jns     .line_dx_ok
        neg     cx
        or      ah, 0x02
.line_dx_ok:
        or      dx, dx
        jns     .line_dy_ok
        neg     dx
        or      ah, 0x01
.line_dy_ok:
        shl     ah, 1
        cmp     cx, dx
        jbe     .line_ady_major
        xchg    cx, dx                  ; DX = major (adx), CX = minor (ady)
        or      ah, 0x01
.line_ady_major:
        ; Look up uPD7220 octant dir (0..7)
        push    bx
        xor     bh, bh
        mov     bl, ah
        mov     al, [cs:i18_octant_tbl + bx]
        pop     bx
        or      al, 0x08                ; Line figure type | dir

        ; Send VECTW: P0=(0x08|dir), DC=major, D=2*minor-major, D2=2*(minor-major), D1=2*minor
        push    ax
        mov     al, 0x4C
        out     0xA2, al
        pop     ax
        out     0xA0, al                ; P0

        and     dx, 0x3FFF              ; DX = major (DC)
        mov     al, dl
        out     0xA0, al                ; DC low
        mov     al, dh
        out     0xA0, al                ; DC high

        shl     cx, 1                   ; CX = 2 * minor (D1)
        mov     ax, cx
        sub     ax, dx                  ; AX = 2 * minor - major (D)
        push    ax
        and     ax, 0x3FFF
        out     0xA0, al                ; D low
        mov     al, ah
        out     0xA0, al                ; D high
        pop     ax

        sub     ax, dx                  ; AX = 2 * (minor - major) (D2)
        and     ax, 0x3FFF
        out     0xA0, al                ; D2 low
        mov     al, ah
        out     0xA0, al                ; D2 high

        mov     ax, cx
        and     ax, 0x3FFF              ; AX = 2 * minor (D1)
        out     0xA0, al                ; D1 low
        mov     al, ah
        out     0xA0, al                ; D1 high

.exec_vecte:
        mov     al, 0x6C                ; VECTE (execute vector draw)
        out     0xA2, al
        call    i18_gdc_s_wait_draw
        ret

; Helper: Issue TEXTW (8B) + WDAT(mod) + CSRW + VECTW(char) + TEXTE for one plane (AH=49h)
; Input : DI    = full 16-bit Slave GDC EAD (plane_base | offset)
;         BL    = dAD byte ((SX1 & 0x0F) << 4)
;         BH    = WDAT MOD (0=Replace, 1=XOR, 2=Reset, 3=Set)
;         ES:SI = UCWTBL
;         DS    = 0x0000
; Clobbers: AX, CX, DX
i18_gdc_draw_gchr_plane:
        call    i18_gdc_s_wait_draw

        ; Load 8-byte graphic character pattern (GBDOT1..GBDOT8 at +20h..+27h) into
        ; Slave GDC PRAM via TEXTW (0x78). Each byte in UCWTBL is MSB-first while
        ; uPD7220 GCHRD shifts out LSB-first, so bit-reverse each byte individually.
        mov     al, 0x78                ; TEXTW starting at PRAM[8]
        out     0xA2, al
        push    si
        add     si, 0x20                ; ES:SI -> GBDOT1..GBDOT8
        mov     dh, 8
.gchr_pat_byte:
        mov     al, [es:si]
        inc     si
        xor     dl, dl
        mov     cx, 8
.gchr_rev_bit:
        shl     al, 1
        rcr     dl, 1
        loop    .gchr_rev_bit
        mov     al, dl
        out     0xA0, al
        dec     dh
        jnz     .gchr_pat_byte
        pop     si

        ; Set WDAT drawing mode (0x20 | mod) & record in PRXDUPD low 2 bits
        mov     al, bh
        and     al, 0x03
        and     byte [WA_PRXDUPD], 0xFC
        or      [WA_PRXDUPD], al
        or      al, 0x20
        out     0xA2, al

        ; Set Slave GDC start cursor (CSRW 0x49)
        mov     al, 0x49
        out     0xA2, al
        mov     ax, di
        out     0xA0, al                ; EAD low
        mov     al, ah
        out     0xA0, al                ; EAD high
        mov     al, bl                  ; dAD << 4
        out     0xA0, al

        ; Drain FIFO before VECTW + TEXTE (keeps bursts within 16-byte uPD7220 FIFO)
        call    i18_gdc_s_wait

        ; Send VECTW (0x4C) for Graphics Character:
        ;   P0 = 0x10 | (GBDSP & 0x87)  (bit 7 = slant, bits 2..0 = dir 0..7)
        ;   DC = (GBLNG2 - 1) & 0x3FFF  (2nd direction dot count - 1)
        ;   D  = (GBLNG1 ? GBLNG1 : 8) & 0x3FFF  (1st direction dot count)
        ;   D2 = D
        ;   D1 = 0x3FFF (-1)
        mov     al, 0x4C
        out     0xA2, al
        mov     al, [es:si + 0x03]      ; GBDSP
        and     al, 0x87                ; Keep SL (bit 7) and DIR (bits 2..0)
        or      al, 0x10                ; Graphics Character figure type
        out     0xA0, al                ; P0

        mov     ax, [es:si + 0x1E]      ; GBLNG2
        dec     ax                      ; DC = GBLNG2 - 1
        and     ax, 0x3FFF
        out     0xA0, al
        mov     al, ah
        out     0xA0, al

        mov     ax, [es:si + 0x0C]      ; GBLNG1
        and     ax, 0x3FFF
        jnz     .gchr_d_ok
        mov     ax, 8                   ; GBLNG1 == 0 defaults to 8 dots (GDC FIGS default)
.gchr_d_ok:
        out     0xA0, al                ; D low
        mov     dl, al
        mov     al, ah
        out     0xA0, al                ; D high
        mov     al, dl
        out     0xA0, al                ; D2 low
        mov     al, ah
        out     0xA0, al                ; D2 high

        mov     al, 0xFF                ; D1 = -1 (0x3FFF)
        out     0xA0, al
        mov     al, 0x3F
        out     0xA0, al

        ; Execute Graphics Character Draw (TEXTE / GCHRD = 0x68)
        mov     al, 0x68
        out     0xA2, al
        call    i18_gdc_s_wait_draw
        ret

; uPD7220 octant direction table indexed by (dx<0)<<2 | (dy<0)<<1 | (adx>ady)
i18_octant_tbl:
        db      0, 1, 3, 2, 7, 6, 4, 5

; =============================================================================
; GDC FIFO Wait Helpers (Bounded to prevent deadlock)
; =============================================================================
i18_gdc_m_wait:
        push    ax
        push    cx
        mov     cx, 256
.loop:
        in      al, 0x60
        test    al, 0x04                ; FIFO empty
        jnz     .done
        loop    .loop
.done:
        pop     cx
        pop     ax
        ret

i18_gdc_s_wait:
        push    ax
        push    cx
        mov     cx, 256
.loop:
        in      al, 0xA0
        test    al, 0x04                ; FIFO empty
        jnz     .done
        loop    .loop
.done:
        pop     cx
        pop     ax
        ret

i18_gdc_s_wait_draw:
        push    ax
        push    cx
        mov     cx, 4096
.loop:
        in      al, 0xA0
        and     al, 0x0C                ; bit 3 = drawing busy, bit 2 = FIFO empty
        cmp     al, 0x04                ; FIFO empty & drawing idle
        je      .done
        loop    .loop
.done:
        pop     cx
        pop     ax
        ret
