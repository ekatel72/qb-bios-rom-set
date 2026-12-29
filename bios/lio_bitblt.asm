; =============================================================================
; QB-BIOS System ROM - GGET, GPUT1, GPUT2, GROLL & GCOPY (bios/lio_bitblt.asm)
; =============================================================================
; Assembled into Section .lio_area (CS = 0xE900).
;
; Implements:
;   INT ABh : GGET  - Read G-VRAM rectangle to caller buffer (1/3/4 planes, any X)
;   INT ACh : GPUT1 - Blit buffer to G-VRAM (PSET/PRESET/OR/AND/XOR, color_sw, clip)
;   INT ADh : GPUT2 - Blit CG-ROM ANK/Kanji glyph to G-VRAM (all 5 ops, clip)
;   INT AEh : GROLL - Arbitrary X/Y bit-level scroll of active graphics page
;   INT CEh : GCOPY - Copy display page rectangle to caller ES:DI buffer (reg ABI)
; =============================================================================

; =============================================================================
; INT ABh: GGET - Read G-VRAM Rectangle into Memory Buffer
; =============================================================================
; Parameter block at DS:BX:
;   +0  (i16): x1
;   +2  (i16): y1
;   +4  (i16): x2
;   +6  (i16): y2
;   +8  (u16): buf_off
;   +10 (u16): buf_seg
;   +12 (u16): buf_len (bytes available)
; Output buffer layout at buf_seg:buf_off:
;   +0 (u16): W = x2 - x1 + 1
;   +2 (u16): H = y2 - y1 + 1
;   +4 ..   : Plane-major packed rows (row_bytes = (W+7)>>3, H rows per plane)
;             Planes: 1 (mono), 3 (B,R,G in 8-color), or 4 (B,R,G,E in 16-color)
; =============================================================================

; Local frame below inner BP:
;   [bp-2]  = x1 (u16)
;   [bp-4]  = y1 (u16)
;   [bp-6]  = W  (u16)
;   [bp-8]  = H  (u16)
;   [bp-10] = row_bytes (u16)
;   [bp-12] = (lo: x_shift, hi: tail_mask)
;   [bp-14] = dst_off (u16)
;   [bp-16] = dst_seg (u16)
;   [bp-18] = x1_byte (u16 = x1 >> 3)
;   [bp-20] = (lo: plane_idx, hi: planes_rem)
;   [bp-22] = vram_seg (u16)
GG_LOCALS               equ     22

lio_gget:
        LIO_ENTER
        call    lio_ensure_init
        call    lio_select_draw_bank

        push    bp
        mov     si, [bp + LIO_BX]
        mov     bp, sp
        sub     sp, GG_LOCALS

        ; Load and order (x1, y1) and (x2, y2)
        mov     ax, [si + 0]
        mov     cx, [si + 4]
        cmp     ax, cx
        jle     .x_ord
        xchg    ax, cx
.x_ord:
        mov     bx, [si + 2]
        mov     dx, [si + 6]
        cmp     bx, dx
        jle     .y_ord
        xchg    bx, dx
.y_ord:
        ; Validate screen bounds: 0 <= x1 <= x2 <= 639, 0 <= y1 <= y2 <= GW_MAX_Y
        cmp     ax, 0
        jl      .err_illegal
        cmp     cx, 639
        jg      .err_illegal
        cmp     bx, 0
        jl      .err_illegal
        cmp     dx, [GW_MAX_Y]
        jg      .err_illegal

        mov     [bp - 2], ax            ; x1
        mov     [bp - 4], bx            ; y1
        sub     cx, ax
        inc     cx
        mov     [bp - 6], cx            ; W
        sub     dx, bx
        inc     dx
        mov     [bp - 8], dx            ; H

        ; row_bytes = (W + 7) >> 3
        mov     ax, cx
        add     ax, 7
        shr     ax, 1
        shr     ax, 1
        shr     ax, 1
        mov     [bp - 10], ax           ; row_bytes

        ; Check required size = 4 + row_bytes * H * n_planes <= buf_len
        mul     word [bp - 8]           ; DX:AX = row_bytes * H
        or      dx, dx
        jnz     .err_illegal
        xor     cx, cx
        mov     cl, [GW_PLANES]
        mul     cx                      ; DX:AX = row_bytes * H * n_planes
        or      dx, dx
        jnz     .err_illegal
        add     ax, 4
        jc      .err_illegal
        cmp     ax, [si + 12]           ; Compare against buf_len
        ja      .err_illegal

        ; Compute x_shift = x1 & 7, x1_byte = x1 >> 3, tail_mask
        mov     ax, [bp - 2]
        mov     bl, al
        and     bl, 0x07                ; BL = x_shift
        shr     ax, 1
        shr     ax, 1
        shr     ax, 1
        mov     [bp - 18], ax           ; x1_byte

        mov     ax, [bp - 6]            ; W
        and     ax, 0x07
        mov     bh, 0xFF
        jz      .tmask_ok
        dec     ax
        push    bx
        mov     bx, ax
        mov     al, [cs:lio_right_mask + bx]
        pop     bx
        mov     bh, al
.tmask_ok:
        mov     [bp - 12], bx           ; lo=x_shift, hi=tail_mask

        ; Write 4-byte header [W, H] to buf_seg:buf_off
        mov     di, [si + 8]            ; buf_off
        mov     ax, [si + 10]           ; buf_seg
        mov     [bp - 16], ax
        mov     es, ax
        mov     ax, [bp - 6]            ; W
        stosw
        mov     ax, [bp - 8]            ; H
        stosw
        mov     [bp - 14], di           ; dst_off after header

        ; Setup plane loop
        mov     al, 0                   ; Start plane 0 (or GW_MONO_PLN in mono)
        mov     ah, [GW_PLANES]
        cmp     ah, 1
        jne     .pl_init_ok
        mov     al, [GW_MONO_PLN]
        and     al, 0x03
.pl_init_ok:
        mov     [bp - 20], ax           ; lo=plane_idx, hi=planes_rem

.plane_loop:
        ; Look up plane segment
        xor     bx, bx
        mov     bl, [bp - 20]
        shl     bx, 1
        mov     ax, [cs:lio_plane_segs + bx]
        mov     [bp - 22], ax           ; vram_seg

        ; Compute starting VRAM offset for row y1: (y1 + GW_YOFF) * 80 + x1_byte
        mov     ax, [bp - 4]            ; y1
        call    lio_calc_row_off        ; DI = (y1 + yoff) * 80
        add     di, [bp - 18]           ; + x1_byte
        mov     si, di                  ; SI = src_row_off in vram_seg

        mov     di, [bp - 14]           ; DI = dst_off in dst_seg
        mov     es, [bp - 16]           ; ES = dst_seg
        mov     dx, [bp - 8]            ; DX = remaining rows (H)

        ; Switch DS temporarily to vram_seg during inner row/col read!
        push    ds
        mov     ds, [bp - 22]

.row_loop:
        push    si                      ; Save row start offset in VRAM
        push    dx                      ; Save remaining row count
        mov     cx, [bp - 10]           ; CX = row_bytes
        mov     bx, [bp - 18]           ; BX = current byte column (x1_byte .. 79)

.col_loop:
        mov     ah, [si]                ; High byte from VRAM[col]
        inc     si
        inc     bx
        xor     al, al
        cmp     byte [bp - 12], 0       ; x_shift == 0?
        je      .no_shift
        cmp     bx, LIO_STRIDE          ; Next byte within 80-byte scanline?
        jae     .do_shift
        mov     al, [si]
.do_shift:
        push    cx
        mov     cl, [bp - 12]           ; x_shift (1..7)
        shl     ax, cl
        pop     cx
.no_shift:
        ; Mask trailing bits on last byte of row
        cmp     cx, 1
        jne     .store_b
        and     ah, [bp - 11]           ; tail_mask
.store_b:
        mov     al, ah
        stosb
        loop    .col_loop

        pop     dx
        pop     si
        add     si, LIO_STRIDE          ; Next scanline
        dec     dx
        jnz     .row_loop

        pop     ds                      ; Restore DS = LIO work segment
        mov     [bp - 14], di           ; Update dst_off

        inc     byte [bp - 20]          ; Next plane
        dec     byte [bp - 19]          ; planes_rem--
        jnz     .plane_loop

        mov     sp, bp
        pop     bp
        jmp     lio_ret_ok

.err_illegal:
        mov     sp, bp
        pop     bp
        jmp     lio_ret_illegal

; =============================================================================
; Shared Clipped Bit-Blit Engine (used by GPUT1 & GPUT2)
; =============================================================================
; Local frame below inner BP (GB_LOCALS = 38 bytes):
;   [bp-2]  = dst_x (i16, unclipped origin X)
;   [bp-4]  = dst_y (i16, unclipped origin Y)
;   [bp-6]  = W (u16)
;   [bp-8]  = H (u16)
;   [bp-10] = row_bytes (u16)
;   [bp-12] = src_off (u16, start of plane 0 pixel data)
;   [bp-14] = src_seg (u16)
;   [bp-16] = (lo: op_mode 0..4, hi: color_sw 0/1)
;   [bp-18] = (lo: fg, hi: bg)
;   [bp-20] = clip_x1 (i16)
;   [bp-22] = clip_x2 (i16)
;   [bp-24] = clip_y1 (i16)
;   [bp-26] = clip_y2 (i16)
;   [bp-28] = db_start (u16 = clip_x1 >> 3)
;   [bp-30] = db_end   (u16 = clip_x2 >> 3)
;   [bp-32] = (lo: left_mask, hi: right_mask)
;   [bp-34] = (lo: plane_idx, hi: planes_rem)
;   [bp-36] = vram_seg (u16)
;   [bp-38] = (lo: fg_bit [0/1], hi: bg_bit [0/1]) — for color_sw==1
GB_LOCALS               equ     38

; =============================================================================
; INT ACh: GPUT1 - Blit Memory Buffer to G-VRAM
; =============================================================================
; Parameter block at DS:BX:
;   +0  (i16): X
;   +2  (i16): Y
;   +4  (u16): buf_off
;   +6  (u16): buf_seg
;   +8  (u16): buf_len
;   +10 (u8) : mode (0=PSET, 1=PRESET, 2=OR, 3=AND, 4=XOR)
;   +11 (u8) : color_sw (0=multi-plane buffer, 1=1-plane buffer with fg/bg)
;   +12 (u8) : fg (used when color_sw != 0)
;   +13 (u8) : bg (used when color_sw != 0)
; =============================================================================
lio_gput1:
        LIO_ENTER
        call    lio_ensure_init
        call    lio_select_draw_bank

        push    bp
        mov     si, [bp + LIO_BX]
        mov     bp, sp
        sub     sp, GB_LOCALS

        mov     ax, [si + 0]
        mov     [bp - 2], ax            ; dst_x
        mov     ax, [si + 2]
        mov     [bp - 4], ax            ; dst_y

        mov     ax, [si + 10]           ; lo=mode, hi=color_sw
        cmp     al, 4
        ja      .err_illegal
        mov     [bp - 16], ax

        mov     ax, [si + 12]           ; lo=fg, hi=bg
        mov     [bp - 18], ax

        ; Read [W, H] header from buf_seg:buf_off
        mov     di, [si + 4]            ; buf_off
        mov     ax, [si + 6]            ; buf_seg
        mov     [bp - 14], ax           ; src_seg
        mov     es, ax
        mov     ax, [es:di + 0]         ; W
        mov     bx, [es:di + 2]         ; H
        or      ax, ax
        jz      .err_illegal
        cmp     ax, 640
        ja      .err_illegal
        or      bx, bx
        jz      .err_illegal
        cmp     bx, 400
        ja      .err_illegal
        mov     [bp - 6], ax            ; W
        mov     [bp - 8], bx            ; H

        add     di, 4
        mov     [bp - 12], di           ; src_off (past header)

        ; row_bytes = (W + 7) >> 3
        add     ax, 7
        shr     ax, 1
        shr     ax, 1
        shr     ax, 1
        mov     [bp - 10], ax           ; row_bytes

        ; Verify buf_len >= 4 + row_bytes * H * src_planes
        mul     bx                      ; DX:AX = row_bytes * H
        or      dx, dx
        jnz     .err_illegal
        mov     cx, 1
        cmp     byte [bp - 15], 0       ; color_sw != 0 => 1-plane source
        jne     .sp_ok
        mov     cl, [GW_PLANES]
.sp_ok:
        mul     cx
        or      dx, dx
        jnz     .err_illegal
        add     ax, 4
        jc      .err_illegal
        cmp     ax, [si + 8]            ; buf_len
        ja      .err_illegal

        call    gb_execute_blit
        mov     sp, bp
        pop     bp
        jmp     lio_ret_ok

.err_illegal:
        mov     sp, bp
        pop     bp
        jmp     lio_ret_illegal

; =============================================================================
; INT ADh: GPUT2 - Blit CG-ROM ANK/Kanji Character Glyph to G-VRAM
; =============================================================================
; Parameter block at DS:BX:
;   +0 (i16): X
;   +2 (i16): Y
;   +4 (u16): chr_code (DH=0x00 -> ANK 8x8, DH=0x80 -> ANK 8x16, else JIS 16x16)
;   +6 (u8) : mode (0=PSET, 1=PRESET, 2=OR, 3=AND, 4=XOR)
;   +7 (u8) : color_sw (0=use GW_FGCOLOR/GW_BGCOLOR, 1=use +8/+9)
;   +8 (u8) : fg
;   +9 (u8) : bg
; =============================================================================
lio_gput2:
        LIO_ENTER
        call    lio_ensure_init
        call    lio_select_draw_bank

        push    bp
        mov     si, [bp + LIO_BX]
        mov     bp, sp
        ; Allocate GB_LOCALS + 36 bytes for CG-ROM glyph buffer ([w, h, 32B])
        sub     sp, GB_LOCALS + 36

        mov     ax, [si + 0]
        mov     [bp - 2], ax            ; dst_x
        mov     ax, [si + 2]
        mov     [bp - 4], ax            ; dst_y

        mov     al, [si + 6]            ; mode
        cmp     al, 4
        ja      .err_illegal
        mov     ah, 1                   ; Always 1-plane colored blit!
        mov     [bp - 16], ax

        ; Resolve fg/bg colors
        cmp     byte [si + 7], 0        ; color_sw
        jne     .use_explicit_col
        mov     al, [GW_FGCOLOR]
        mov     ah, [GW_BGCOLOR]
        jmp     short .col_ready
.use_explicit_col:
        mov     al, [si + 8]            ; fg
        mov     ah, [si + 9]            ; bg
.col_ready:
        mov     [bp - 18], ax

        ; Read glyph via INT 18h AH=14h into SS:(BP - GB_LOCALS - 36)
        mov     dx, [si + 4]            ; chr_code
        mov     bx, ss
        lea     cx, [bp - GB_LOCALS - 36]
        mov     ah, 0x14
        int     0x18

        ; Parse header [w_bytes (1 or 2), h_blocks (1 or 2)] from SS:CX
        mov     di, cx
        xor     ax, ax
        mov     al, [ss:di + 0]         ; w_bytes (1 or 2)
        mov     [bp - 10], ax           ; row_bytes
        shl     ax, 1
        shl     ax, 1
        shl     ax, 1                   ; W = w_bytes * 8 (8 or 16)
        mov     [bp - 6], ax

        xor     ax, ax
        mov     al, [ss:di + 1]         ; h_blocks (1 or 2)
        shl     ax, 1
        shl     ax, 1
        shl     ax, 1                   ; H = h_blocks * 8 (8 or 16)
        mov     [bp - 8], ax

        add     di, 2                   ; Skip 2-byte CG header -> bitmap data
        mov     [bp - 12], di           ; src_off
        mov     [bp - 14], ss           ; src_seg = SS

        call    gb_execute_blit
        mov     sp, bp
        pop     bp
        jmp     lio_ret_ok

.err_illegal:
        mov     sp, bp
        pop     bp
        jmp     lio_ret_illegal

; -----------------------------------------------------------------------------
; gb_execute_blit: Common clipped destination-byte-driven bit-blit worker
;                  operating on the GB_LOCALS BP frame.
; -----------------------------------------------------------------------------
gb_execute_blit:
        ; Compute clipped destination rectangle:
        ;   clip_x1 = max(dst_x, GW_VIEWX1)
        ;   clip_x2 = min(dst_x + W - 1, GW_VIEWX2)
        ;   clip_y1 = max(dst_y, GW_VIEWY1)
        ;   clip_y2 = min(dst_y + H - 1, GW_VIEWY2)
        mov     ax, [bp - 2]            ; dst_x
        mov     cx, ax
        add     cx, [bp - 6]
        dec     cx                      ; dst_x + W - 1
        cmp     cx, [GW_VIEWX1]
        jl      .clipped_out
        cmp     ax, [GW_VIEWX2]
        jg      .clipped_out
        cmp     ax, [GW_VIEWX1]
        jge     .cx1_ok
        mov     ax, [GW_VIEWX1]
.cx1_ok:
        cmp     cx, [GW_VIEWX2]
        jle     .cx2_ok
        mov     cx, [GW_VIEWX2]
.cx2_ok:
        mov     [bp - 20], ax           ; clip_x1
        mov     [bp - 22], cx           ; clip_x2

        mov     bx, [bp - 4]            ; dst_y
        mov     dx, bx
        add     dx, [bp - 8]
        dec     dx                      ; dst_y + H - 1
        cmp     dx, [GW_VIEWY1]
        jl      .clipped_out
        cmp     bx, [GW_VIEWY2]
        jg      .clipped_out
        cmp     bx, [GW_VIEWY1]
        jge     .cy1_ok
        mov     bx, [GW_VIEWY1]
.cy1_ok:
        cmp     dx, [GW_VIEWY2]
        jle     .cy2_ok
        mov     dx, [GW_VIEWY2]
.cy2_ok:
        mov     [bp - 24], bx           ; clip_y1
        mov     [bp - 26], dx           ; clip_y2

        ; Precompute destination byte range [db_start .. db_end] and edge masks
        mov     bx, ax                  ; clip_x1
        and     bx, 0x07
        mov     dl, [cs:lio_left_mask + bx]
        shr     ax, 1
        shr     ax, 1
        shr     ax, 1
        mov     [bp - 28], ax           ; db_start

        mov     bx, cx                  ; clip_x2
        and     bx, 0x07
        mov     dh, [cs:lio_right_mask + bx]
        shr     cx, 1
        shr     cx, 1
        shr     cx, 1
        mov     [bp - 30], cx           ; db_end
        mov     [bp - 32], dx           ; lo=left_mask, hi=right_mask

        ; Setup plane loop
        mov     al, 0
        mov     ah, [GW_PLANES]
        cmp     ah, 1
        jne     .pl_ok
        mov     al, [GW_MONO_PLN]
        and     al, 0x03
.pl_ok:
        mov     [bp - 34], ax           ; lo=plane_idx, hi=planes_rem
        jmp     short .plane_loop

.clipped_out:
        ret

.plane_loop:
        ; Lookup vram_seg for current plane
        xor     bx, bx
        mov     bl, [bp - 34]
        shl     bx, 1
        mov     ax, [cs:lio_plane_segs + bx]
        mov     [bp - 36], ax

        ; If color_sw != 0, extract fg_bit and bg_bit for this plane
        cmp     byte [bp - 15], 0
        je      .fgbg_done
        mov     cl, [bp - 34]           ; plane_idx (0..3)
        cmp     byte [GW_PLANES], 1
        jne     .col_plane_bits
        ; Mono mode: non-zero fg/bg means bit=1
        xor     ax, ax
        cmp     byte [bp - 18], 0
        je      .m_bg
        mov     al, 1
.m_bg:
        cmp     byte [bp - 17], 0
        je      .store_fgbg
        mov     ah, 1
        jmp     short .store_fgbg
.col_plane_bits:
        mov     al, [bp - 18]           ; fg
        shr     al, cl
        and     al, 0x01
        mov     ah, [bp - 17]           ; bg
        shr     ah, cl
        and     ah, 0x01
.store_fgbg:
        mov     [bp - 38], ax           ; lo=fg_bit, hi=bg_bit
.fgbg_done:

        ; Compute source plane base offset:
        ;   color_sw != 0 => always src_off
        ;   color_sw == 0 => src_off + (plane_iter * row_bytes * H)
        ;   (We advance [bp-12] by row_bytes*H after each plane when color_sw==0!)
        ; Compute starting row index in source: src_row0 = clip_y1 - dst_y
        mov     ax, [bp - 24]           ; clip_y1
        sub     ax, [bp - 4]            ; src_row0
        mul     word [bp - 10]          ; AX = src_row0 * row_bytes
        add     ax, [bp - 12]           ; AX = src_row_ptr
        mov     si, ax

        ; Compute starting VRAM row offset: (clip_y1 + GW_YOFF) * 80
        mov     ax, [bp - 24]
        call    lio_calc_row_off        ; DI = vram_row_off

        ; Row count = clip_y2 - clip_y1 + 1
        mov     cx, [bp - 26]
        sub     cx, [bp - 24]
        inc     cx

        mov     es, [bp - 36]           ; ES = vram_seg
        push    ds
        mov     ds, [bp - 14]           ; DS = src_seg (note: BP still uses SS!)

.row_loop:
        push    cx                      ; Save remaining rows
        push    si                      ; Save src_row_ptr
        push    di                      ; Save vram_row_off

        mov     bx, [bp - 28]           ; BX = db (current dest byte col)
.col_loop:
        ; Compute write mask for destination byte BX
        mov     dl, 0xFF
        cmp     bx, [bp - 28]
        jne     .no_lm
        and     dl, [bp - 32]           ; left_mask
.no_lm:
        cmp     bx, [bp - 30]
        jne     .no_rm
        and     dl, [bp - 31]           ; right_mask
.no_rm:
        ; Compute signed source bit index sb = (db * 8) - dst_x
        mov     ax, bx
        shl     ax, 1
        shl     ax, 1
        shl     ax, 1
        sub     ax, [bp - 2]            ; AX = sb (signed)
        mov     cl, al
        and     cl, 0x07                ; CL = s_bit (0..7)
        ; Arithmetic shift right 3 to get floor(sb / 8)
        sar     ax, 1
        sar     ax, 1
        sar     ax, 1                   ; AX = s_byte (signed)

        ; Read hi = (0 <= s_byte < row_bytes) ? src_row[s_byte] : 0
        ;      lo = (0 <= s_byte+1 < row_bytes) ? src_row[s_byte+1] : 0
        push    bx                      ; Save db
        push    dx                      ; Save mask in DL
        xor     dx, dx                  ; DH = hi, DL = lo
        cmp     ax, 0
        jl      .chk_lo
        cmp     ax, [bp - 10]
        jae     .chk_lo
        mov     bx, si
        add     bx, ax
        mov     dh, [bx]
.chk_lo:
        inc     ax
        cmp     ax, 0
        jl      .shift_src
        cmp     ax, [bp - 10]
        jae     .shift_src
        mov     bx, si
        add     bx, ax
        mov     dl, [bx]
.shift_src:
        mov     ax, dx                  ; AH = hi, AL = lo
        shl     ax, cl                  ; AH = 8 aligned source bits!
        pop     dx                      ; DL = mask
        pop     bx                      ; BX = db

        ; Map through fg_bit / bg_bit if color_sw != 0
        cmp     byte [bp - 15], 0
        je      .apply_op
        mov     cx, [bp - 38]           ; CL = fg_bit, CH = bg_bit
        cmp     cl, ch
        je      .const_plane
        or      cl, cl
        jnz     .apply_op               ; fg=1, bg=0 -> AH unchanged
        not     ah                      ; fg=0, bg=1 -> ~AH
        jmp     short .apply_op
.const_plane:
        mov     ah, 0x00
        or      cl, cl
        jz      .apply_op
        mov     ah, 0xFF                ; fg=1, bg=1 -> 0xFF

.apply_op:
        ; Read existing VRAM byte at ES:[DI + BX] into DH
        push    di
        add     di, bx
        mov     dh, [es:di]             ; DH = dst_byte
        mov     al, [bp - 16]           ; op_mode (0=PSET,1=PRESET,2=OR,3=AND,4=XOR)
        cmp     al, 0
        je      .op_pset
        cmp     al, 1
        je      .op_preset
        cmp     al, 2
        je      .op_or
        cmp     al, 3
        je      .op_and
        ; Default 4: XOR
        mov     al, dh
        xor     al, ah
        jmp     short .merge_mask
.op_pset:
        mov     al, ah
        jmp     short .merge_mask
.op_preset:
        mov     al, ah
        not     al
        jmp     short .merge_mask
.op_or:
        mov     al, dh
        or      al, ah
        jmp     short .merge_mask
.op_and:
        mov     al, dh
        and     al, ah

.merge_mask:
        ; Masked merge: result = (al & dl) | (dh & ~dl)
        and     al, dl
        not     dl
        and     dh, dl
        or      al, dh
        mov     [es:di], al
        pop     di

        inc     bx
        cmp     bx, [bp - 30]
        ja      .col_done
        jmp     .col_loop
.col_done:

        pop     di
        pop     si
        pop     cx
        add     si, [bp - 10]           ; Next source row
        add     di, LIO_STRIDE          ; Next VRAM row
        dec     cx
        jz      .rows_done
        jmp     .row_loop
.rows_done:

        pop     ds                      ; Restore DS = LIO work segment

        ; Advance src_off to next plane if multi-plane (color_sw == 0)
        cmp     byte [bp - 15], 0
        jne     .next_plane
        mov     ax, [bp - 10]
        mul     word [bp - 8]           ; AX = row_bytes * H
        add     [bp - 12], ax

.next_plane:
        inc     byte [bp - 34]
        dec     byte [bp - 33]
        jz      .done
        jmp     .plane_loop
.done:
        ret

; =============================================================================
; INT AEh: GROLL - Scroll Active Graphics Page by Arbitrary (dY, dX)
; =============================================================================
; Parameter block at DS:BX:
;   +0 (i16): dY (+Y = scroll UP, -Y = scroll DOWN)
;   +2 (i16): dX (+X = scroll LEFT, -X = scroll RIGHT)
;   +4 (u8) : flag (0 = clear vacated area with palette 0,
;                   1 = clear vacated area with GW_BGCOLOR)
; =============================================================================

; Local frame below inner BP:
;   [bp-2]  = dY (i16)
;   [bp-4]  = dX (i16)
;   [bp-6]  = (lo: fill_color, hi: plane_idx)
;   [bp-8]  = (lo: planes_rem, hi: fill_byte)
;   [bp-10] = height (u16: 200 or 400)
;   [bp-12] = base_off (u16: GW_YOFF * 80)
;   [bp-14] = vram_seg (u16)
;   [bp-16] = bshift (u16 = |dX| >> 3)
;   [bp-18] = bit_shift (u16 = |dX| & 7)
GR_LOCALS               equ     18

lio_groll:
        LIO_ENTER
        call    lio_ensure_init
        call    lio_select_draw_bank

        push    bp
        mov     si, [bp + LIO_BX]
        mov     bp, sp
        sub     sp, GR_LOCALS

        mov     ax, [si + 0]            ; dY
        mov     [bp - 2], ax
        mov     bx, [si + 2]            ; dX
        mov     [bp - 4], bx

        ; Fill color: 0 if flag == 0, else GW_BGCOLOR
        xor     al, al
        cmp     byte [si + 4], 0
        je      .fc_ok
        mov     al, [GW_BGCOLOR]
.fc_ok:
        mov     [bp - 6], al            ; fill_color

        mov     ax, [GW_MAX_Y]
        inc     ax
        mov     [bp - 10], ax           ; height (200 or 400)

        xor     ax, ax
        call    lio_calc_row_off        ; DI = GW_YOFF * 80
        mov     [bp - 12], di           ; base_off

        ; Quick check: if |dY| >= height or |dX| >= 640, fill entire page with fill_color
        mov     ax, [bp - 2]
        or      ax, ax
        jns     .abs_dy
        neg     ax
.abs_dy:
        cmp     ax, [bp - 10]
        jae     .clear_all

        mov     ax, [bp - 4]
        or      ax, ax
        jns     .abs_dx
        neg     ax
.abs_dx:
        cmp     ax, 640
        jae     .clear_all

        ; Check if no-op (dY == 0 && dX == 0)
        mov     ax, [bp - 2]
        or      ax, [bp - 4]
        jz      .done

        ; Precompute bshift = |dX| >> 3 and bit_shift = |dX| & 7
        mov     ax, [bp - 4]
        or      ax, ax
        jns     .dx_pos
        neg     ax
.dx_pos:
        mov     cx, ax
        and     cx, 0x07
        mov     [bp - 18], cx           ; bit_shift
        shr     ax, 1
        shr     ax, 1
        shr     ax, 1
        mov     [bp - 16], ax           ; bshift

        ; Setup plane loop
        mov     al, 0
        mov     ah, [GW_PLANES]
        cmp     ah, 1
        jne     .pl_ok
        mov     al, [GW_MONO_PLN]
        and     al, 0x03
.pl_ok:
        mov     [bp - 5], al            ; plane_idx
        mov     [bp - 8], ah            ; planes_rem

.plane_loop:
        ; Lookup vram_seg
        xor     bx, bx
        mov     bl, [bp - 5]
        shl     bx, 1
        mov     ax, [cs:lio_plane_segs + bx]
        mov     [bp - 14], ax

        ; Compute fill_byte (0x00 or 0xFF) for this plane
        mov     al, [bp - 6]            ; fill_color
        cmp     byte [GW_PLANES], 1
        je      .mono_fb
        mov     cl, [bp - 5]
        shr     al, cl
        and     al, 0x01
.mono_fb:
        mov     ah, 0x00
        or      al, al
        jz      .fb_ok
        mov     ah, 0xFF
.fb_ok:
        mov     [bp - 7], ah            ; fill_byte

        ; --- Phase A: Vertical scroll by dY (in-place inside vram_seg) ---
        mov     ax, [bp - 2]            ; dY
        or      ax, ax
        jz      .phase_b_horiz
        js      .vert_down

        ; dY > 0: scroll UP (copy row [dY .. height-1] -> [0 .. height-1-dY])
        mov     bx, [bp - 10]
        sub     bx, ax                  ; BX = rows to copy (preserved across MUL!)
        push    ax                      ; Save dY
        ; src_off = base_off + dY * 80
        mov     cx, LIO_STRIDE
        mul     cx
        mov     si, [bp - 12]
        add     si, ax                  ; SI = src
        mov     di, [bp - 12]           ; DI = dst
        mov     ax, bx
        mov     cx, LIO_STRIDE / 2      ; 40 words/row
        mul     cx
        mov     cx, ax                  ; CX = total words to move
        push    ds
        mov     ax, [bp - 14]
        mov     ds, ax
        mov     es, ax
        cld
        rep     movsw
        ; Fill remaining dY rows at ES:DI with fill_byte
        pop     ds
        pop     ax                      ; AX = dY
        mov     cx, LIO_STRIDE / 2
        mul     cx
        mov     cx, ax
        mov     al, [bp - 7]
        mov     ah, al
        rep     stosw
        jmp     short .phase_b_horiz

.vert_down:
        ; dY < 0: scroll DOWN (abs_y = -dY; copy [0 .. height-1-abs_y] -> [abs_y .. height-1] backwards!)
        neg     ax                      ; AX = abs_y
        mov     dx, [bp - 10]
        sub     dx, ax                  ; DX = rows to copy
        push    ax                      ; Save abs_y
        ; Total words to copy = DX * 40
        mov     ax, dx
        mov     cx, LIO_STRIDE / 2
        mul     cx
        mov     cx, ax                  ; CX = words
        ; End word offset of full page = base_off + height * 80 - 2
        mov     ax, [bp - 10]
        mov     bx, LIO_STRIDE
        mul     bx
        add     ax, [bp - 12]
        sub     ax, 2
        mov     di, ax                  ; DI = last word of destination
        ; Source end word = DI - abs_y * 80
        pop     ax                      ; AX = abs_y
        push    ax
        mov     bx, LIO_STRIDE
        mul     bx
        mov     si, di
        sub     si, ax                  ; SI = last word of source
        push    ds
        mov     ax, [bp - 14]
        mov     ds, ax
        mov     es, ax
        std                             ; Backward copy!
        rep     movsw
        cld
        pop     ds
        ; Fill top abs_y rows starting at base_off
        pop     ax                      ; AX = abs_y
        mov     cx, LIO_STRIDE / 2
        mul     cx
        mov     cx, ax
        mov     di, [bp - 12]
        mov     al, [bp - 7]
        mov     ah, al
        rep     stosw

.phase_b_horiz:
        ; --- Phase B: Horizontal bit-level scroll by dX (in-place per row) ---
        mov     ax, [bp - 4]            ; dX
        or      ax, ax
        jz      .next_plane

        mov     di, [bp - 12]           ; DI = row start offset
        mov     dx, [bp - 10]           ; DX = row count
        mov     cl, [bp - 18]           ; CL = bit_shift (0..7)
        mov     ch, [bp - 7]            ; CH = fill_byte

        push    ds
        mov     ds, [bp - 14]           ; DS = vram_seg

        cmp     word [bp - 4], 0
        jl      .h_right_rows

        ; dX > 0: scroll LEFT in-place (col = 0 .. 79)
.hl_row:
        xor     bx, bx                  ; BX = col (0..79)
.hl_col:
        mov     si, bx
        add     si, [bp - 16]           ; s = col + bshift
        mov     ah, ch                  ; default fill_byte
        cmp     si, LIO_STRIDE
        jae     .hl_lo
        add     si, di
        mov     ah, [si]
        sub     si, di
.hl_lo:
        inc     si
        mov     al, ch
        cmp     si, LIO_STRIDE
        jae     .hl_sh
        add     si, di
        mov     al, [si]
.hl_sh:
        or      cl, cl
        jz      .hl_wr
        shl     ax, cl
.hl_wr:
        mov     [bx + di], ah
        inc     bx
        cmp     bx, LIO_STRIDE
        jb      .hl_col

        add     di, LIO_STRIDE
        dec     dx
        jnz     .hl_row
        jmp     short .h_done

        ; dX < 0: scroll RIGHT in-place (col = 79 down to 0)
.h_right_rows:
.hr_row:
        mov     bx, LIO_STRIDE - 1      ; BX = 79
.hr_col:
        mov     si, bx
        sub     si, [bp - 16]           ; s = col - bshift (signed)
        mov     al, ch                  ; lo = row[s] or fill_byte
        cmp     si, 0
        jl      .hr_hi
        add     si, di
        mov     al, [si]
        sub     si, di
.hr_hi:
        dec     si
        mov     ah, ch                  ; hi = row[s - 1] or fill_byte
        cmp     si, 0
        jl      .hr_sh
        add     si, di
        mov     ah, [si]
.hr_sh:
        or      cl, cl
        jz      .hr_wr
        shr     ax, cl
.hr_wr:
        mov     [bx + di], al
        dec     bx
        jns     .hr_col

        add     di, LIO_STRIDE
        dec     dx
        jnz     .hr_row

.h_done:
        pop     ds

.next_plane:
        inc     byte [bp - 5]
        dec     byte [bp - 8]
        jz      .done
        jmp     .plane_loop

.clear_all:
        ; Fill entire screen (0,0)-(639,GW_MAX_Y) with fill_color regardless of viewport
        push    word [GW_VIEWX1]
        push    word [GW_VIEWY1]
        push    word [GW_VIEWX2]
        push    word [GW_VIEWY2]
        mov     word [GW_VIEWX1], 0
        mov     word [GW_VIEWY1], 0
        mov     word [GW_VIEWX2], 639
        mov     ax, [GW_MAX_Y]
        mov     [GW_VIEWY2], ax
        xor     ax, ax
        xor     bx, bx
        mov     cx, 639
        mov     si, [GW_MAX_Y]
        mov     dl, [bp - 6]
        call    lio_fill_rect_solid
        pop     word [GW_VIEWY2]
        pop     word [GW_VIEWX2]
        pop     word [GW_VIEWY1]
        pop     word [GW_VIEWX1]

.done:
        mov     sp, bp
        pop     bp
        jmp     lio_ret_ok

; =============================================================================
; INT CEh: GCOPY - Copy Display Page Rectangle to Caller ES:DI Buffer
; =============================================================================
; Register arguments (PC-9801 Technical Databook ABI):
;   AX    = left X (0..639)
;   BX    = top Y  (0..GW_MAX_Y)
;   CL    = width dX in dots (1..255; 0 treated as 256)
;   CH    = height dY in dots (1..255; 0 treated as 256)
;   ES:DI = destination buffer
; Copies plane-major bitplane data from the currently DISPLAYED graphics bank
; (GW_DISP_BANK) into ES:DI, preserving the active draw bank (port 0xA6).
; =============================================================================
lio_gcopy:
        LIO_ENTER
        call    lio_ensure_init

        ; Validate AX (X) and BX (Y)
        mov     ax, [bp + LIO_AX]       ; X
        mov     bx, [bp + LIO_BX]       ; Y
        cmp     ax, 639
        ja      .err_illegal
        cmp     bx, [GW_MAX_Y]
        ja      .err_illegal

        ; Decode dX (CL; 0->256) and dY (CH; 0->256)
        mov     dx, [bp + LIO_CX]
        xor     cx, cx
        mov     cl, dl
        or      cx, cx
        jnz     .dx_ok
        mov     cx, 256
.dx_ok:
        ; Clamp dX so X + dX <= 640
        mov     si, 640
        sub     si, ax
        cmp     cx, si
        jbe     .dx_clamped
        mov     cx, si
.dx_clamped:
        ; row_bytes = (dX + 7) >> 3
        push    cx                      ; Save clamped dX (for tail mask if needed)
        add     cx, 7
        shr     cx, 1
        shr     cx, 1
        shr     cx, 1                   ; CX = row_bytes
        pop     si                      ; SI = clamped dX

        xor     di, di
        mov     di, dx
        mov     dl, dh
        xor     dh, dh                  ; DX = dY
        or      dx, dx
        jnz     .dy_ok
        mov     dx, 256
.dy_ok:
        ; Clamp dY so Y + dY <= GW_MAX_Y + 1
        mov     di, [GW_MAX_Y]
        inc     di
        sub     di, bx
        cmp     dx, di
        jbe     .dy_clamped
        mov     dx, di
.dy_clamped:
        ; Switch CPU VRAM bank (port 0xA6) to display bank (GW_DISP_BANK)
        push    ax
        mov     al, [GW_DISP_BANK]
        and     al, 0x01
        out     0xA6, al
        pop     ax

        ; Local frame on stack:
        ;   [bp-2]  = x_byte (X >> 3)
        ;   [bp-4]  = x_shift (X & 7)
        ;   [bp-6]  = row_bytes
        ;   [bp-8]  = dY
        ;   [bp-10] = start_row_off ((Y + disp_yoff) * 80 + x_byte)
        ;   [bp-12] = dst_off (updated per plane)
        ;   [bp-14] = (lo: plane_idx, hi: planes_rem)
        ;   [bp-16] = tail_mask (in low byte)
        push    bp
        mov     di, [bp + LIO_DI]       ; Caller DI
        mov     es, [bp + LIO_ES]       ; Caller ES
        mov     bp, sp
        sub     sp, 16

        mov     [bp - 6], cx            ; row_bytes
        mov     [bp - 8], dx            ; dY
        mov     [bp - 12], di           ; dst_off

        ; Compute tail_mask from clamped dX (SI)
        and     si, 0x07
        mov     byte [bp - 16], 0xFF
        jz      .tm_ok
        dec     si
        mov     dl, [cs:lio_right_mask + si]
        mov     [bp - 16], dl
.tm_ok:
        mov     dx, ax
        and     dx, 0x07
        mov     [bp - 4], dx            ; x_shift
        shr     ax, 1
        shr     ax, 1
        shr     ax, 1
        mov     [bp - 2], ax            ; x_byte

        ; Compute start_row_off for Y using display half (GW_DISP_FLAGS bit 1)
        mov     ax, bx
        test    byte [GW_DISP_FLAGS], 0x02
        jz      .gc_y_ok
        add     ax, 200
.gc_y_ok:
        shl     ax, 1
        shl     ax, 1
        shl     ax, 1
        shl     ax, 1                   ; y * 16
        mov     di, ax
        shl     ax, 1
        shl     ax, 1                   ; y * 64
        add     di, ax                  ; DI = y * 80
        add     di, [bp - 2]            ; + x_byte
        mov     [bp - 10], di

        ; Setup plane loop
        mov     al, 0
        mov     ah, [GW_PLANES]
        cmp     ah, 1
        jne     .pl_ok
        mov     al, [GW_MONO_PLN]
        and     al, 0x03
.pl_ok:
        mov     [bp - 14], ax

.plane_loop:
        xor     bx, bx
        mov     bl, [bp - 14]
        shl     bx, 1
        mov     ax, [cs:lio_plane_segs + bx]
        mov     si, [bp - 10]           ; VRAM start offset
        mov     di, [bp - 12]           ; Caller ES:DI
        mov     dx, [bp - 8]            ; dY

        push    ds
        mov     ds, ax                  ; DS = vram_seg

.row_loop:
        push    si
        push    dx
        mov     cx, [bp - 6]            ; row_bytes
        mov     bx, [bp - 2]            ; cur byte col
.col_loop:
        mov     ah, [si]
        inc     si
        inc     bx
        xor     al, al
        cmp     byte [bp - 4], 0        ; x_shift == 0?
        je      .no_sh
        cmp     bx, LIO_STRIDE
        jae     .do_sh
        mov     al, [si]
.do_sh:
        push    cx
        mov     cl, [bp - 4]
        shl     ax, cl
        pop     cx
.no_sh:
        cmp     cx, 1
        jne     .wr_b
        and     ah, [bp - 16]
.wr_b:
        mov     al, ah
        stosb
        loop    .col_loop

        pop     dx
        pop     si
        add     si, LIO_STRIDE
        dec     dx
        jnz     .row_loop

        pop     ds
        mov     [bp - 12], di

        inc     byte [bp - 14]
        dec     byte [bp - 13]
        jnz     .plane_loop

        ; Restore active draw bank (port 0xA6)
        call    lio_select_draw_bank

        mov     sp, bp
        pop     bp
        jmp     lio_ret_ok

.err_illegal:
        jmp     lio_ret_illegal
