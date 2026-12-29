; =============================================================================
; QB-BIOS System ROM - GCIRCLE & GPAINT1/2 (bios/lio_circle_paint.asm)
; =============================================================================
; Assembled into Section .lio_area (CS = 0xE900).
;
; Implements:
;   INT A8h : GCIRCLE - Circle, ellipse, arc, pie sector (center radii), and
;                       solid/tiled interior fill with viewport clipping
;   INT A9h : GPAINT1 - Scanline boundary seed fill (solid color)
;   INT AAh : GPAINT2 - Scanline boundary seed fill (tile pattern)
; =============================================================================

; =============================================================================
; INT A8h: GCIRCLE - Circle / Ellipse / Arc / Pie / Filled Circle
; =============================================================================
; Parameter block at DS:BX:
;   +0  (i16): cx
;   +2  (i16): cy
;   +4  (u16): rx
;   +6  (u16): ry
;   +8  (u8) : color (outline color; 0xFF = GW_FGCOLOR)
;   +9  (u8) : flag:
;                bit 0 (0x01): Start point (sx, sy) specified
;                bit 1 (0x02): Draw radius line (cx, cy)-(sx, sy)
;                bit 2 (0x04): End point (ex, ey) specified
;                bit 3 (0x08): Draw radius line (cx, cy)-(ex, ey)
;                bit 4 (0x10): Short arc (<= PI); 0 = reflex arc (> PI)
;                bit 5 (0x20): Fill interior
;                bit 6 (0x40): Tile fill (when bit 5 set)
;   +10 (i16): sx
;   +12 (i16): sy
;   +14 (i16): ex
;   +16 (i16): ey
;   If (flag & 0x40) == 0:
;     +18 (u8) : fill_color (0xFF = same as outline color)
;   If (flag & 0x40) != 0:
;     +18 (u8) : tile_len
;     +19 (u16): tile_off
;     +21 (u16): tile_seg
; =============================================================================

; Local variable frame below BP (lio_gcircle uses its own inner BP frame):
;   [bp-2]  = cx (i16)
;   [bp-4]  = cy (i16)
;   [bp-6]  = rx (u16)
;   [bp-8]  = ry (u16)
;   [bp-10] = (lo: color, hi: flag)
;   [bp-12] = Sx = sx - cx (i16)
;   [bp-14] = Sy = sy - cy (i16)
;   [bp-16] = Ex = ex - cx (i16)
;   [bp-18] = Ey = ey - cy (i16)
;   [bp-20] = (lo: fill_color or tile_len, hi: pass_mode: 0=outline, 1=fill)
;   [bp-22] = tile_off (u16)
;   [bp-24] = tile_seg (u16)
;   [bp-28] = rx2 (u32: lo=[bp-28], hi=[bp-26])
;   [bp-32] = ry2 (u32: lo=[bp-32], hi=[bp-30])
;   [bp-36] = two_rx2 (u32: lo=[bp-36], hi=[bp-34])
;   [bp-40] = two_ry2 (u32: lo=[bp-40], hi=[bp-38])
;   [bp-44] = px (i32: lo=[bp-44], hi=[bp-42])
;   [bp-48] = py (i32: lo=[bp-48], hi=[bp-46])
;   [bp-52] = d  (i32: lo=[bp-52], hi=[bp-50])
;   [bp-54] = cur_x (i16)
;   [bp-56] = cur_y (i16)
;   [bp-58] = sx_abs (i16)
;   [bp-60] = sy_abs (i16)
;   [bp-62] = ex_abs (i16)
;   [bp-64] = ey_abs (i16)
;   [bp-66] = last_fill_y (i16, tracks last filled y to avoid double-filling rows)
GC_LOCALS               equ     66

lio_gcircle:
        LIO_ENTER
        call    lio_ensure_init
        call    lio_select_draw_bank

        ; Preserve outer frame pointer on stack and create inner local frame
        push    bp
        mov     si, [bp + LIO_BX]       ; DS:SI -> parameter block
        mov     bp, sp
        sub     sp, GC_LOCALS

        ; Copy parameters into local frame
        mov     ax, [si + 0]
        mov     [bp - 2], ax            ; cx
        mov     bx, [si + 2]
        mov     [bp - 4], bx            ; cy
        mov     cx, [si + 4]
        mov     [bp - 6], cx            ; rx
        mov     dx, [si + 6]
        mov     [bp - 8], dx            ; ry

        mov     al, [si + 8]            ; color
        cmp     al, 0xFF
        jne     .col_ok
        mov     al, [GW_FGCOLOR]
.col_ok:
        mov     ah, [si + 9]            ; flag
        mov     [bp - 10], ax

        ; Start/End absolute coordinates & center-relative vectors S, E
        mov     ax, [si + 10]
        mov     [bp - 58], ax           ; sx_abs
        sub     ax, [bp - 2]
        mov     [bp - 12], ax           ; Sx
        mov     ax, [si + 12]
        mov     [bp - 60], ax           ; sy_abs
        sub     ax, [bp - 4]
        mov     [bp - 14], ax           ; Sy

        mov     ax, [si + 14]
        mov     [bp - 62], ax           ; ex_abs
        sub     ax, [bp - 2]
        mov     [bp - 16], ax           ; Ex
        mov     ax, [si + 16]
        mov     [bp - 64], ax           ; ey_abs
        sub     ax, [bp - 4]
        mov     [bp - 18], ax           ; Ey

        ; Fill parameters
        test    byte [bp - 9], 0x40     ; Tile fill?
        jnz     .load_tile_params
        mov     al, [si + 18]           ; fill_color
        cmp     al, 0xFF
        jne     .fc_ok
        mov     al, [bp - 10]           ; Default fill color = outline color
.fc_ok:
        mov     [bp - 20], al
        mov     word [bp - 22], 0
        mov     word [bp - 24], 0
        jmp     short .params_done

.load_tile_params:
        mov     al, [si + 18]           ; tile_len
        mov     [bp - 20], al
        mov     ax, [si + 19]           ; tile_off
        mov     [bp - 22], ax
        mov     ax, [si + 21]           ; tile_seg
        mov     [bp - 24], ax

.params_done:
        ; Handle degenerate radii (rx == 0 or ry == 0)
        mov     ax, [bp - 6]            ; rx
        mov     bx, [bp - 8]            ; ry
        or      ax, ax
        jnz     .chk_ry0
        or      bx, bx
        jnz     .deg_vert
        ; rx == 0 && ry == 0: plot single center pixel
        mov     ax, [bp - 2]
        mov     bx, [bp - 4]
        mov     dl, [bp - 10]
        call    lio_plot_pixel_clipped
        jmp     .circle_exit

.deg_vert:
        ; rx == 0, ry > 0: vertical line (cx, cy - ry) .. (cx, cy + ry)
        mov     ax, [bp - 2]
        mov     bx, [bp - 4]
        sub     bx, [bp - 8]
        mov     cx, [bp - 4]
        add     cx, [bp - 8]
        mov     dl, [bp - 10]
        call    lio_vline_solid
        jmp     .circle_exit

.chk_ry0:
        or      bx, bx
        jnz     .non_deg
        ; ry == 0, rx > 0: horizontal line (cx - rx) .. (cx + rx) at cy
        mov     ax, [bp - 2]
        sub     ax, [bp - 6]
        mov     cx, [bp - 2]
        add     cx, [bp - 6]
        mov     bx, [bp - 4]
        mov     dl, [bp - 10]
        call    lio_hline_solid
        jmp     .circle_exit

.non_deg:
        ; Clamp huge radii to 1024 to prevent 32-bit signed overflow in 2*rx^2*ry
        cmp     word [bp - 6], 1024
        jbe     .rx_ok
        mov     word [bp - 6], 1024
.rx_ok:
        cmp     word [bp - 8], 1024
        jbe     .ry_ok
        mov     word [bp - 8], 1024
.ry_ok:

        ; Precompute rx2 = rx*rx, ry2 = ry*ry, two_rx2, two_ry2 (32-bit)
        mov     ax, [bp - 6]
        mul     ax                      ; DX:AX = rx^2
        mov     [bp - 28], ax
        mov     [bp - 26], dx
        shl     ax, 1
        rcl     dx, 1
        mov     [bp - 36], ax           ; two_rx2 lo
        mov     [bp - 34], dx           ; two_rx2 hi

        mov     ax, [bp - 8]
        mul     ax                      ; DX:AX = ry^2
        mov     [bp - 32], ax
        mov     [bp - 30], dx
        shl     ax, 1
        rcl     dx, 1
        mov     [bp - 40], ax           ; two_ry2 lo
        mov     [bp - 38], dx           ; two_ry2 hi

        ; Pass 1: Interior fill if (flag & 0x20) != 0
        test    byte [bp - 9], 0x20
        jz      .skip_fill
        mov     byte [bp - 19], 1       ; pass_mode = 1 (fill)
        mov     word [bp - 66], 0x7FFF  ; last_fill_y = sentinel
        call    gc_run_midpoint
.skip_fill:

        ; Pass 2: Outline arc/ellipse in outline color
        mov     byte [bp - 19], 0       ; pass_mode = 0 (outline)
        call    gc_run_midpoint

        ; Optional pie radius lines:
        ;   bit 1 (0x02): line (cx, cy) -> (sx_abs, sy_abs)
        ;   bit 3 (0x08): line (cx, cy) -> (ex_abs, ey_abs)
        mov     dl, [bp - 10]           ; outline color
        mov     di, 0xFFFF              ; solid style
        test    byte [bp - 9], 0x02
        jz      .no_rad_s
        push    word [bp - 60]          ; sy_abs
        push    word [bp - 58]          ; sx_abs
        push    word [bp - 4]           ; cy
        push    word [bp - 2]           ; cx
        call    lio_draw_line_styled
        add     sp, 8
.no_rad_s:
        test    byte [bp - 9], 0x08
        jz      .circle_exit
        push    word [bp - 64]          ; ey_abs
        push    word [bp - 62]          ; ex_abs
        push    word [bp - 4]           ; cy
        push    word [bp - 2]           ; cx
        call    lio_draw_line_styled
        add     sp, 8

.circle_exit:
        mov     sp, bp
        pop     bp                      ; Restore outer LIO_ENTER BP
        jmp     lio_ret_ok

; -----------------------------------------------------------------------------
; gc_run_midpoint: Execute integer 32-bit midpoint ellipse for Pass 0 (outline)
;                  or Pass 1 (fill), using BP local frame of lio_gcircle.
; -----------------------------------------------------------------------------
gc_run_midpoint:
        ; Initialize x = 0, y = ry
        mov     word [bp - 54], 0       ; cur_x = 0
        mov     ax, [bp - 8]
        mov     [bp - 56], ax           ; cur_y = ry

        ; px = 0
        mov     word [bp - 44], 0
        mov     word [bp - 42], 0

        ; py = two_rx2 * ry (32-bit unsigned = (two_rx2_lo * ry) + ((two_rx2_hi * ry) << 16))
        mov     ax, [bp - 36]
        mul     word [bp - 8]           ; DX:AX = two_rx2_lo * ry
        mov     cx, ax
        mov     bx, dx
        mov     ax, [bp - 34]
        mul     word [bp - 8]           ; AX = low word of two_rx2_hi * ry
        add     bx, ax
        mov     [bp - 48], cx           ; py lo
        mov     [bp - 46], bx           ; py hi

        ; d1 = ry2 - (py >> 1) + (rx2 >> 2)
        ; Note: rx2 * ry == py >> 1!
        mov     ax, [bp - 48]
        mov     dx, [bp - 46]
        shr     dx, 1
        rcr     ax, 1                   ; DX:AX = rx2 * ry
        mov     cx, [bp - 32]
        mov     bx, [bp - 30]           ; BX:CX = ry2
        sub     cx, ax
        sbb     bx, dx                  ; BX:CX = ry2 - rx2*ry
        mov     ax, [bp - 28]
        mov     dx, [bp - 26]           ; DX:AX = rx2
        shr     dx, 1
        rcr     ax, 1
        shr     dx, 1
        rcr     ax, 1                   ; DX:AX = rx2 >> 2
        add     cx, ax
        adc     bx, dx
        mov     [bp - 52], cx           ; d lo
        mov     [bp - 50], bx           ; d hi

        ; --- Region 1: while (px < py) ---
.reg1_loop:
        ; Compare signed/unsigned 32-bit px vs py
        mov     ax, [bp - 42]
        cmp     ax, [bp - 46]
        ja      .to_reg2
        jb      .reg1_step
        mov     ax, [bp - 44]
        cmp     ax, [bp - 48]
        jae     .to_reg2

.reg1_step:
        call    gc_emit_step

        ; x++, px += two_ry2
        inc     word [bp - 54]
        mov     ax, [bp - 40]
        mov     dx, [bp - 38]
        add     [bp - 44], ax
        adc     [bp - 42], dx

        ; Test if d < 0
        test    byte [bp - 49], 0x80    ; Sign bit of d hi
        jnz     .reg1_d_neg

        ; d >= 0: y--, py -= two_rx2, d += ry2 + px - py
        dec     word [bp - 56]
        mov     ax, [bp - 36]
        mov     dx, [bp - 34]
        sub     [bp - 48], ax
        sbb     [bp - 46], dx

        mov     ax, [bp - 32]
        mov     dx, [bp - 30]
        add     ax, [bp - 44]
        adc     dx, [bp - 42]
        sub     ax, [bp - 48]
        sbb     dx, [bp - 46]
        add     [bp - 52], ax
        adc     [bp - 50], dx
        jmp     short .reg1_loop

.reg1_d_neg:
        ; d < 0: d += ry2 + px
        mov     ax, [bp - 32]
        mov     dx, [bp - 30]
        add     ax, [bp - 44]
        adc     dx, [bp - 42]
        add     [bp - 52], ax
        adc     [bp - 50], dx
        jmp     short .reg1_loop

.to_reg2:
        ; Exact transition: d2 = d1 - ((px + py) >> 1) + (((rx2 - ry2) * 3) >> 2)
        ; Compute (px + py) >> 1
        mov     ax, [bp - 44]
        mov     dx, [bp - 42]
        add     ax, [bp - 48]
        adc     dx, [bp - 46]
        shr     dx, 1
        rcr     ax, 1
        sub     [bp - 52], ax
        sbb     [bp - 50], dx

        ; Compute ((rx2 - ry2) * 3) >> 2 = (rx2 - ry2) - ((rx2 - ry2) >> 2)
        mov     ax, [bp - 28]
        mov     dx, [bp - 26]
        sub     ax, [bp - 32]
        sbb     dx, [bp - 30]           ; DX:AX = rx2 - ry2 (signed)
        mov     cx, ax
        mov     bx, dx
        sar     bx, 1
        rcr     cx, 1
        sar     bx, 1
        rcr     cx, 1                   ; BX:CX = (rx2 - ry2) / 4
        sub     ax, cx
        sbb     dx, bx                  ; DX:AX = 3/4 * (rx2 - ry2)
        add     [bp - 52], ax
        adc     [bp - 50], dx

        ; --- Region 2: while (cur_y >= 0) ---
.reg2_loop:
        cmp     word [bp - 56], 0
        jl      .done

        call    gc_emit_step

        ; y--, py -= two_rx2
        dec     word [bp - 56]
        mov     ax, [bp - 36]
        mov     dx, [bp - 34]
        sub     [bp - 48], ax
        sbb     [bp - 46], dx

        ; Test if d > 0 (not negative and not zero)
        test    byte [bp - 49], 0x80
        jnz     .reg2_d_le0
        mov     ax, [bp - 52]
        or      ax, [bp - 50]
        jz      .reg2_d_le0

        ; d > 0: d += rx2 - py
        mov     ax, [bp - 28]
        mov     dx, [bp - 26]
        sub     ax, [bp - 48]
        sbb     dx, [bp - 46]
        add     [bp - 52], ax
        adc     [bp - 50], dx
        jmp     short .reg2_loop

.reg2_d_le0:
        ; d <= 0: x++, px += two_ry2, d += rx2 - py + px
        inc     word [bp - 54]
        mov     ax, [bp - 40]
        mov     dx, [bp - 38]
        add     [bp - 44], ax
        adc     [bp - 42], dx

        mov     ax, [bp - 28]
        mov     dx, [bp - 26]
        sub     ax, [bp - 48]
        sbb     dx, [bp - 46]
        add     ax, [bp - 44]
        adc     dx, [bp - 42]
        add     [bp - 52], ax
        adc     [bp - 50], dx
        jmp     short .reg2_loop

.done:
        ret

; -----------------------------------------------------------------------------
; gc_emit_step: Emit current (cur_x, cur_y) for either Pass 0 (4 outline pts)
;               or Pass 1 (2 horizontal fill spans at cy - y and cy + y).
; -----------------------------------------------------------------------------
gc_emit_step:
        cmp     byte [bp - 19], 0
        jne     .do_fill

        ; --- Pass 0: Plot up to 4 symmetric outline points ---
        ;   (+x, +y), (-x, +y), (+x, -y), (-x, -y)
        mov     ax, [bp - 54]           ; +x
        mov     bx, [bp - 56]           ; +y
        call    gc_plot_rel

        cmp     word [bp - 54], 0
        je      .skip_neg_x1
        mov     ax, [bp - 54]
        neg     ax                      ; -x
        mov     bx, [bp - 56]           ; +y
        call    gc_plot_rel
.skip_neg_x1:

        cmp     word [bp - 56], 0
        je      .done
        mov     ax, [bp - 54]           ; +x
        mov     bx, [bp - 56]
        neg     bx                      ; -y
        call    gc_plot_rel

        cmp     word [bp - 54], 0
        je      .done
        mov     ax, [bp - 54]
        neg     ax                      ; -x
        mov     bx, [bp - 56]
        neg     bx                      ; -y
        call    gc_plot_rel
.done:
        ret

.do_fill:
        ; --- Pass 1: Fill horizontal rows at cy - cur_y and cy + cur_y ---
        ; Wait: in Region 1 multiple x steps share the same cur_y; as x increases
        ; monotonically, we can fill on every step or fill whenever y changes.
        ; Filling on every step for full ellipse is idempotent and ensures even
        ; the widest x on each y is covered! For arc fill, only fill when
        ; cur_y != last_fill_y (or fill widest x: since Region 1 increases x at
        ; same y, wait — we want the MAXIMUM x for each y!).
        ; Actually, checking on y-change would miss the max x in Region 1 unless
        ; we fill at every step; filling at every step is 100% exact for BOTH
        ; solid & tile (tile is screen-aligned, so overwriting a shorter span
        ; with a wider span is identical!).
        mov     bx, [bp - 56]           ; +cur_y
        call    gc_fill_row_rel
        cmp     word [bp - 56], 0
        je      .done
        mov     bx, [bp - 56]
        neg     bx                      ; -cur_y
        call    gc_fill_row_rel
        ret

; -----------------------------------------------------------------------------
; gc_in_arc: Test if center-relative point (AX=px, BX=py) lies within the arc
;            defined by S=[bp-12,-14], E=[bp-16,-18], flag=[bp-9].
; Output: CF = 0 if inside arc (or full circle), CF = 1 if outside
; Preserves: AX, BX, SI, DI, ES, DS, BP
; -----------------------------------------------------------------------------
gc_in_arc:
        test    byte [bp - 9], 0x05     ; Any arc start/end bit set?
        jz      .in_ok

        push    ax
        push    bx
        push    cx
        push    dx

        ; c1 = cross(S, P) = Sx * py - Sy * px  (<= 0 means CCW from S)
        push    ax                      ; Save px
        mov     ax, [bp - 12]           ; Sx
        imul    bx                      ; DX:AX = Sx * py
        mov     cx, ax
        mov     si, dx                  ; SI:CX = Sx * py
        pop     ax                      ; AX = px
        push    ax
        imul    word [bp - 14]          ; DX:AX = Sy * px
        sub     cx, ax
        sbb     si, dx                  ; SI:CX = c1
        ; Set BL bit0 = 1 if c1 <= 0 (i.e. SI < 0 OR (SI==0 && CX==0))
        xor     di, di                  ; DI = flags (bit0: c1<=0, bit1: c2<=0)
        test    si, 0x8000
        jnz     .c1_ok
        or      si, cx
        jnz     .c1_done
.c1_ok:
        or      di, 0x01
.c1_done:

        ; c2 = cross(P, E) = px * Ey - py * Ex  (<= 0 means CCW to E)
        pop     ax                      ; AX = px
        imul    word [bp - 18]          ; DX:AX = px * Ey
        mov     cx, ax
        mov     si, dx                  ; SI:CX = px * Ey
        mov     ax, bx                  ; AX = py
        imul    word [bp - 16]          ; DX:AX = py * Ex
        sub     cx, ax
        sbb     si, dx                  ; SI:CX = c2
        test    si, 0x8000
        jnz     .c2_ok
        or      si, cx
        jnz     .c2_done
.c2_ok:
        or      di, 0x02
.c2_done:

        ; Combine according to short-arc flag (bit 4 = 0x10):
        ;   short arc (bit4==1): inside iff (c1<=0 AND c2<=0) -> DI == 3
        ;   reflex arc (bit4==0): inside iff (c1<=0 OR c2<=0) -> DI != 0
        test    byte [bp - 9], 0x10
        jz      .reflex
        cmp     di, 0x03
        je      .pop_in
        jmp     short .pop_out
.reflex:
        or      di, di
        jnz     .pop_in
.pop_out:
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        stc
        ret
.pop_in:
        pop     dx
        pop     cx
        pop     bx
        pop     ax
.in_ok:
        clc
        ret

; -----------------------------------------------------------------------------
; gc_plot_rel: Plot center-relative outline point (AX=px, BX=py) if in arc
; -----------------------------------------------------------------------------
gc_plot_rel:
        push    si
        push    di
        call    gc_in_arc
        jc      .skip
        add     ax, [bp - 2]            ; abs_x = cx + px
        add     bx, [bp - 4]            ; abs_y = cy + py
        mov     dl, [bp - 10]           ; outline color
        call    lio_plot_pixel_clipped
.skip:
        pop     di
        pop     si
        ret

; -----------------------------------------------------------------------------
; gc_fill_row_rel: Fill horizontal row at relative Y = BX across [-cur_x..+cur_x]
; -----------------------------------------------------------------------------
gc_fill_row_rel:
        ; Compute abs_y = cy + BX and viewport-clip Y
        mov     ax, [bp - 4]
        add     ax, bx                  ; AX = abs_y
        cmp     ax, [GW_VIEWY1]
        jl      .done
        cmp     ax, [GW_VIEWY2]
        jg      .done

        ; Check if arc clipping is active
        test    byte [bp - 9], 0x05
        jnz     .fill_arc_row

        ; Full ellipse row: single fast span [cx - cur_x .. cx + cur_x] at abs_y
        mov     bx, ax                  ; BX = abs_y
        mov     ax, [bp - 2]
        sub     ax, [bp - 54]           ; x1 = cx - cur_x
        mov     cx, [bp - 2]
        add     cx, [bp - 54]           ; x2 = cx + cur_x

        test    byte [bp - 9], 0x40     ; Tile fill?
        jnz     .fill_full_tile
        mov     dl, [bp - 20]           ; fill_color
        call    lio_hline_solid
        ret

.fill_full_tile:
        mov     dl, [bp - 20]           ; tile_len
        mov     si, [bp - 22]           ; tile_off
        mov     es, [bp - 24]           ; tile_seg
        call    lio_hline_tile
        ret

.fill_arc_row:
        ; Arc/pie sector fill on row abs_y (AX = abs_y, BX = py_rel)
        ; Compute viewport-clipped X range [x1 .. x2]
        push    bx                      ; Save py_rel
        mov     cx, [bp - 2]
        add     cx, [bp - 54]           ; x2 = cx + cur_x
        mov     si, [bp - 2]
        sub     si, [bp - 54]           ; x1 = cx - cur_x
        cmp     cx, [GW_VIEWX1]
        jl      .arc_pop_done
        cmp     si, [GW_VIEWX2]
        jg      .arc_pop_done
        cmp     si, [GW_VIEWX1]
        jge     .ar_x1ok
        mov     si, [GW_VIEWX1]
.ar_x1ok:
        cmp     cx, [GW_VIEWX2]
        jle     .ar_x2ok
        mov     cx, [GW_VIEWX2]
.ar_x2ok:
        ; Arm GRCG RMW once for this row (solid or tile!)
        push    ax                      ; Save abs_y
        push    cx                      ; Save x2
        push    si                      ; Save x1
        test    byte [bp - 9], 0x40
        jnz     .ar_arm_tile
        mov     al, [bp - 20]           ; solid fill_color
        mov     ah, 0xC0                ; RMW
        call    lio_grcg_set_solid
        jmp     short .ar_armed
.ar_arm_tile:
        mov     cl, [bp - 20]           ; tile_len
        mov     si, [bp - 22]
        mov     es, [bp - 24]           ; AX still holds abs_y
        call    lio_load_tile_row       ; BL=B, BH=R, DL=G, DH=E
        mov     ah, 0xC0                ; RMW
        call    lio_grcg_set_tile4
.ar_armed:
        pop     si                      ; x1
        pop     cx                      ; x2
        pop     ax                      ; abs_y
        pop     bx                      ; py_rel

        ; Compute row VRAM offset once in DI, ES = SEG_GVRAM_B
        push    ax                      ; Save abs_y (not needed after calc)
        call    lio_calc_row_off        ; DI = row_off
        pop     ax
        mov     dx, SEG_GVRAM_B
        mov     es, dx

        ; Iterate x = SI .. CX: test gc_in_arc(x - cx, py_rel) and plot via RMW
.ar_xloop:
        mov     ax, si
        sub     ax, [bp - 2]            ; px_rel = x - cx
        push    si
        push    di
        call    gc_in_arc
        pop     di
        pop     si
        jc      .ar_next
        ; Plot pixel at row DI, column SI (ES=SEG_GVRAM_B, GRCG RMW armed)
        push    bx
        mov     ax, si
        mov     bx, si
        shr     ax, 1
        shr     ax, 1
        shr     ax, 1
        and     bx, 0x07
        mov     dl, [cs:lio_bit_mask + bx]
        add     ax, di
        mov     bx, ax
        mov     [es:bx], dl
        pop     bx
.ar_next:
        inc     si
        cmp     si, cx
        jle     .ar_xloop

        xor     al, al
        out     0x7C, al                ; Disable GRCG
.done:
        ret

.arc_pop_done:
        pop     bx
        ret

; =============================================================================
; INT A9h: GPAINT1 - Scanline Boundary Seed Fill (Solid Color)
; INT AAh: GPAINT2 - Scanline Boundary Seed Fill (Tile Pattern)
; =============================================================================
; GPAINT1 parameter block at DS:BX:
;   +0 (i16): X
;   +2 (i16): Y
;   +4 (u8) : paint_color  (0xFF = GW_FGCOLOR)
;   +5 (u8) : border_color (0xFF = paint_color)
;   +6 (u16): work_end     (end offset of scratch buffer in DS)
;   +8 (u16): work_start   (start offset of scratch buffer in DS)
;
; GPAINT2 parameter block at DS:BX:
;   +0  (i16): X
;   +2  (i16): Y
;   +4  (u8) : sw (0)
;   +5  (u8) : tile_len
;   +6  (u16): tile_off
;   +8  (u16): tile_seg
;   +10 (u8) : border_color (0xFF = GW_FGCOLOR)
;   +11 (u8) : bg_tile_len  (optional background-skip tile)
;   +12 (u16): bg_tile_off
;   +14 (u16): bg_tile_seg
;   +16 (u16): work_end     (in DS)
;   +18 (u16): work_start   (in DS)
; =============================================================================

; Local variable frame below inner BP for shared scanline paint engine:
;   [bp-2]  = work_start (u16)
;   [bp-4]  = work_end   (u16)
;   [bp-6]  = stack_ptr  (u16, current top in DS)
;   [bp-8]  = (lo: paint_color, hi: border_color)
;   [bp-10] = (lo: is_tile [0/1], hi: tile_len)
;   [bp-12] = tile_off (u16)
;   [bp-14] = tile_seg (u16)
;   [bp-16] = cur_pxL (i16)
;   [bp-18] = cur_pxR (i16)
;   [bp-20] = cur_ny  (i16)
;   [bp-22] = cur_dir (i16: +1 or -1)
;   [bp-24] = span_xL (i16)
;   [bp-26] = span_xR (i16)
;   [bp-28] = tile_row_br (lo: B, hi: R)
;   [bp-30] = tile_row_ge (lo: G, hi: E)
GP_LOCALS               equ     30

lio_gpaint1:
        LIO_ENTER
        call    lio_ensure_init
        call    lio_select_draw_bank

        push    bp
        mov     si, [bp + LIO_BX]
        mov     bp, sp
        sub     sp, GP_LOCALS

        mov     ax, [si + 8]            ; work_start
        mov     bx, [si + 6]            ; work_end
        mov     [bp - 2], ax
        mov     [bp - 4], bx
        mov     [bp - 6], ax            ; stack_ptr = work_start

        mov     al, [si + 4]            ; paint_color
        cmp     al, 0xFF
        jne     .p1_col_ok
        mov     al, [GW_FGCOLOR]
.p1_col_ok:
        mov     ah, [si + 5]            ; border_color
        cmp     ah, 0xFF
        jne     .p1_bd_ok
        mov     ah, al                  ; Default border = paint_color
.p1_bd_ok:
        ; Mask colors to active plane range (0..7 in 8c, 0..15 in 16c, 0..1 in mono)
        call    gp_mask_color_pair
        mov     [bp - 8], ax
        mov     word [bp - 10], 0       ; is_tile = 0, tile_len = 0
        mov     word [bp - 12], 0
        mov     word [bp - 14], 0

        mov     ax, [si + 0]            ; seed X
        mov     bx, [si + 2]            ; seed Y
        jmp     short gp_engine_start

lio_gpaint2:
        LIO_ENTER
        call    lio_ensure_init
        call    lio_select_draw_bank

        push    bp
        mov     si, [bp + LIO_BX]
        mov     bp, sp
        sub     sp, GP_LOCALS

        mov     ax, [si + 18]           ; work_start
        mov     bx, [si + 16]           ; work_end
        mov     [bp - 2], ax
        mov     [bp - 4], bx
        mov     [bp - 6], ax            ; stack_ptr = work_start

        mov     ah, [si + 10]           ; border_color
        cmp     ah, 0xFF
        jne     .p2_bd_ok
        mov     ah, [GW_FGCOLOR]
.p2_bd_ok:
        xor     al, al                  ; paint_color unused in tile mode
        call    gp_mask_color_pair
        mov     [bp - 8], ax

        mov     al, 1                   ; is_tile = 1
        mov     ah, [si + 5]            ; tile_len
        mov     [bp - 10], ax
        mov     ax, [si + 6]
        mov     [bp - 12], ax           ; tile_off
        mov     ax, [si + 8]
        mov     [bp - 14], ax           ; tile_seg

        mov     ax, [si + 0]            ; seed X
        mov     bx, [si + 2]            ; seed Y

; Shared scanline flood-fill engine (AX = seed_x, BX = seed_y)
gp_engine_start:
        ; Validate work buffer: work_end >= work_start + 12 (at least 2 spans)
        mov     cx, [bp - 4]
        sub     cx, [bp - 2]
        jc      .oom_exit
        cmp     cx, 12
        jb      .oom_exit

        ; Check if seed (AX, BX) is inside viewport
        call    lio_clip_point
        jc      .ok_exit

        ; Check if seed pixel is fillable
        mov     [bp - 20], bx           ; cur_ny = seed_y
        call    gp_prepare_row_tile
        call    gp_is_fillable          ; CF=0 if fillable
        jc      .ok_exit

        ; Expand initial seed span [span_xL .. span_xR] on seed_y
        call    gp_expand_left          ; AX = span_xL
        mov     [bp - 24], ax
        mov     ax, [bp - 24]
        ; Start right scan from original seed_x? Even better: expand right from span_xL
        call    gp_expand_right         ; AX = span_xR
        mov     [bp - 26], ax

        ; Fill initial span [span_xL .. span_xR] at cur_ny
        call    gp_fill_span

        ; Push initial upward (-1) and downward (+1) exploration spans
        mov     ax, [bp - 24]
        mov     cx, [bp - 26]
        mov     bx, [bp - 20]
        mov     dx, 1
        call    gp_push_span
        jc      .oom_exit

        mov     ax, [bp - 24]
        mov     cx, [bp - 26]
        mov     bx, [bp - 20]
        mov     dx, -1
        call    gp_push_span
        jc      .oom_exit

        ; --- Main Span Stack Loop ---
.pop_loop:
        mov     si, [bp - 6]            ; stack_ptr
        cmp     si, [bp - 2]            ; Empty?
        jbe     .ok_exit

        ; Pop 6-byte entry: [xL, xR, y_dir]
        sub     si, 6
        mov     [bp - 6], si
        mov     ax, [si + 0]
        mov     [bp - 16], ax           ; cur_pxL
        mov     ax, [si + 2]
        mov     [bp - 18], ax           ; cur_pxR
        mov     ax, [si + 4]            ; y | (dir_bit << 15)
        mov     dx, 1
        test    ax, 0x8000
        jz      .dir_ok
        mov     dx, -1
        and     ax, 0x7FFF
.dir_ok:
        mov     [bp - 22], dx           ; cur_dir
        add     ax, dx                  ; ny = y + dir
        cmp     ax, [GW_VIEWY1]
        jl      .pop_loop
        cmp     ax, [GW_VIEWY2]
        jg      .pop_loop
        mov     [bp - 20], ax           ; cur_ny = ny
        call    gp_prepare_row_tile

        ; Scan x across [cur_pxL .. cur_pxR] for fillable runs on cur_ny
        mov     ax, [bp - 16]           ; x = cur_pxL
.scan_x:
        cmp     ax, [bp - 18]
        jg      .pop_loop

        mov     bx, [bp - 20]           ; y = cur_ny
        call    gp_is_fillable
        jnc     .found_run
        inc     ax
        jmp     short .scan_x

.found_run:
        ; If x == cur_pxL, also expand left past cur_pxL!
        cmp     ax, [bp - 16]
        jne     .no_exp_left
        call    gp_expand_left
.no_exp_left:
        mov     [bp - 24], ax           ; span_xL
        call    gp_expand_right
        mov     [bp - 26], ax           ; span_xR

        ; In tile mode, check if the entire span already matches the target tile
        ; (prevents infinite loops around islands/holes in GPAINT2!)
        cmp     byte [bp - 10], 0
        je      .do_fill_push
        call    gp_span_matches_tile
        jc      .skip_filled_span       ; CF=1 => already matches tile completely

.do_fill_push:
        ; Fill span [span_xL .. span_xR] at cur_ny
        call    gp_fill_span

        ; Push continuation in same direction: (span_xL, span_xR, cur_ny, cur_dir)
        mov     ax, [bp - 24]
        mov     cx, [bp - 26]
        mov     bx, [bp - 20]
        mov     dx, [bp - 22]
        call    gp_push_span
        jc      .oom_exit

        ; Left overhang turnaround: if span_xL < cur_pxL, push (span_xL, cur_pxL-1, cur_ny, -cur_dir)
        mov     ax, [bp - 24]
        mov     cx, [bp - 16]
        cmp     ax, cx
        jge     .no_left_over
        dec     cx
        mov     bx, [bp - 20]
        mov     dx, [bp - 22]
        neg     dx
        call    gp_push_span
        jc      .oom_exit
.no_left_over:

        ; Right overhang turnaround: if span_xR > cur_pxR, push (cur_pxR+1, span_xR, cur_ny, -cur_dir)
        mov     ax, [bp - 18]
        mov     cx, [bp - 26]
        cmp     cx, ax
        jle     .skip_filled_span
        inc     ax
        mov     bx, [bp - 20]
        mov     dx, [bp - 22]
        neg     dx
        call    gp_push_span
        jc      .oom_exit

.skip_filled_span:
        ; Advance x past this span (span_xR + 2; span_xR + 1 was already non-fillable)
        mov     ax, [bp - 26]
        add     ax, 2
        jmp     short .scan_x

.ok_exit:
        mov     sp, bp
        pop     bp
        jmp     lio_ret_ok

.oom_exit:
        mov     sp, bp
        pop     bp
        jmp     lio_ret_oom

; -----------------------------------------------------------------------------
; gp_mask_color_pair: Mask AL (paint) and AH (border) to active plane color mask
; -----------------------------------------------------------------------------
gp_mask_color_pair:
        mov     dl, 0x07
        cmp     byte [GW_PLANES], 4
        jne     .chk_m
        mov     dl, 0x0F
        jmp     short .apply
.chk_m:
        cmp     byte [GW_PLANES], 1
        jne     .apply
        mov     dl, 0x01
.apply:
        and     al, dl
        and     ah, dl
        ret

; -----------------------------------------------------------------------------
; gp_prepare_row_tile: If tile mode, load 4-plane tile bytes for cur_ny into
;                      [bp-28] (B,R) and [bp-30] (G,E).
; Preserves: AX, BX, CX, DX, SI, DI, ES
; -----------------------------------------------------------------------------
gp_prepare_row_tile:
        cmp     byte [bp - 10], 0
        je      .done
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    es
        mov     ax, [bp - 20]           ; cur_ny
        mov     cl, [bp - 9]            ; tile_len
        mov     si, [bp - 12]           ; tile_off
        mov     es, [bp - 14]           ; tile_seg
        call    lio_load_tile_row       ; BL=B, BH=R, DL=G, DH=E
        mov     [bp - 28], bx
        mov     [bp - 30], dx
        pop     es
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
.done:
        ret

; -----------------------------------------------------------------------------
; gp_is_fillable: Test if pixel (AX=x, BX=y) can be filled.
;                 GPAINT1: pixel != border_color && pixel != paint_color
;                 GPAINT2: pixel != border_color
; Output: CF = 0 if fillable, CF = 1 if boundary / already filled
; Preserves: AX, BX, CX, DX, SI, DI, ES
; -----------------------------------------------------------------------------
gp_is_fillable:
        push    ax
        call    lio_read_pixel_raw      ; AL = pixel color
        cmp     al, [bp - 7]            ; == border_color?
        je      .not_fill
        cmp     byte [bp - 10], 0       ; Tile mode?
        jne     .yes_fill
        cmp     al, [bp - 8]            ; == paint_color?
        je      .not_fill
.yes_fill:
        pop     ax
        clc
        ret
.not_fill:
        pop     ax
        stc
        ret

; -----------------------------------------------------------------------------
; gp_expand_left: Starting at fillable (AX=x, BX=cur_ny), scan left down to
;                 GW_VIEWX1 and return leftmost fillable X in AX.
; -----------------------------------------------------------------------------
gp_expand_left:
        mov     bx, [bp - 20]
.loop:
        cmp     ax, [GW_VIEWX1]
        jle     .done
        dec     ax
        call    gp_is_fillable
        jnc     .loop
        inc     ax
.done:
        ret

; -----------------------------------------------------------------------------
; gp_expand_right: Starting at fillable (AX=x, BX=cur_ny), scan right up to
;                  GW_VIEWX2 and return rightmost fillable X in AX.
; -----------------------------------------------------------------------------
gp_expand_right:
        mov     bx, [bp - 20]
.loop:
        cmp     ax, [GW_VIEWX2]
        jge     .done
        inc     ax
        call    gp_is_fillable
        jnc     .loop
        dec     ax
.done:
        ret

; -----------------------------------------------------------------------------
; gp_span_matches_tile: Check if every pixel in [span_xL..span_xR] at cur_ny
;                       already equals the target tile pattern [bp-28,-30].
; Output: CF = 1 if ALL pixels already match tile, CF = 0 if at least 1 differs
; -----------------------------------------------------------------------------
gp_span_matches_tile:
        push    ax
        push    bx
        push    cx
        push    dx
        push    si

        mov     si, [bp - 24]           ; x = span_xL
        mov     cx, [bp - 26]           ; xR = span_xR
.loop:
        mov     ax, si
        mov     bx, [bp - 20]
        call    lio_read_pixel_raw      ; AL = actual screen pixel color
        mov     dh, al                  ; DH = actual color

        ; Compute expected tile color at X = SI (bit = lio_bit_mask[SI & 7])
        mov     bx, si
        and     bx, 0x07
        mov     dl, [cs:lio_bit_mask + bx]
        xor     al, al                  ; AL = expected tile color
        cmp     byte [GW_PLANES], 1
        je      .mono_exp
        test    [bp - 28], dl           ; Plane 0 (B)
        jz      .no_tb
        or      al, 0x01
.no_tb:
        test    [bp - 27], dl           ; Plane 1 (R)
        jz      .no_tr
        or      al, 0x02
.no_tr:
        test    [bp - 30], dl           ; Plane 2 (G)
        jz      .no_tg
        or      al, 0x04
.no_tg:
        cmp     byte [GW_PLANES], 4
        jb      .cmp_exp
        test    [bp - 29], dl           ; Plane 3 (E)
        jz      .cmp_exp
        or      al, 0x08
        jmp     short .cmp_exp
.mono_exp:
        test    [bp - 28], dl
        jz      .cmp_exp
        mov     al, 0x01
.cmp_exp:
        cmp     dh, al
        jne     .differs

        inc     si
        cmp     si, cx
        jle     .loop

        ; Every pixel matched!
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        stc
        ret

.differs:
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        clc
        ret

; -----------------------------------------------------------------------------
; gp_fill_span: Fill [span_xL .. span_xR] at cur_ny with solid color or tile
; -----------------------------------------------------------------------------
gp_fill_span:
        push    ax
        push    bx
        push    cx
        push    dx
        push    di
        push    es

        cmp     byte [bp - 10], 0
        jne     .tile_fill

        ; Solid fill via GRCG RMW
        mov     al, [bp - 8]            ; paint_color
        mov     ah, 0xC0
        call    lio_grcg_set_solid
        jmp     short .do_hline

.tile_fill:
        mov     bx, [bp - 28]           ; BL=B, BH=R
        mov     dx, [bp - 30]           ; DL=G, DH=E
        mov     ah, 0xC0
        call    lio_grcg_set_tile4

.do_hline:
        mov     ax, [bp - 24]           ; span_xL
        mov     cx, [bp - 26]           ; span_xR
        mov     bx, [bp - 20]           ; cur_ny
        call    lio_hline_grcg_rmw_unclipped

        xor     al, al
        out     0x7C, al                ; Disable GRCG (must be OFF for pixel reads!)

        pop     es
        pop     di
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret

; -----------------------------------------------------------------------------
; gp_push_span: Push (AX=xL, CX=xR, BX=y, DX=dir [+1/-1]) onto caller work stack
; Output: CF = 0 on success, CF = 1 on out-of-memory
; -----------------------------------------------------------------------------
gp_push_span:
        push    di
        mov     di, [bp - 6]            ; stack_ptr
        mov     si, di
        add     si, 6
        cmp     si, [bp - 4]            ; Exceeds work_end?
        ja      .oom
        mov     [di + 0], ax            ; xL
        mov     [di + 2], cx            ; xR
        mov     ax, bx
        and     ax, 0x7FFF
        cmp     dx, 0
        jge     .dir_pos
        or      ax, 0x8000
.dir_pos:
        mov     [di + 4], ax            ; y | dir_bit
        mov     [bp - 6], si            ; Advance stack_ptr
        pop     di
        clc
        ret
.oom:
        pop     di
        stc
        ret
