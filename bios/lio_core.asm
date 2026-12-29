; =============================================================================
; QB-BIOS System ROM - Core Graphics LIO Handlers (bios/lio_core.asm)
; =============================================================================
; Assembled into Section .lio_area (CS = 0xE900).
;
; Implements:
;   INT A0h : GINIT   - Initialize LIO work area, palettes, and graphics state
;   INT A1h : GSCREEN - Set graphics screen mode, active/display pages & ON/OFF
;   INT A2h : GVIEW   - Set viewport bounds, optional interior fill & border
;   INT A3h : GCOLOR1 - Set bg/border/fg colors & digital/analog color mode
;   INT A4h : GCOLOR2 - Set digital 8-color or analog 4096-color palette entry
;   INT A5h : GCLS    - Clear active viewport to background color
;   INT A6h : GPSET   - Plot single clipped pixel
;   INT A7h : GLINE   - Draw clipped line (with 16-bit style), box (B), or
;                       filled box (BF: solid / outline+fill / tile pattern)
;   INT AFh : GPOINT2 - Read pixel color at (X, Y) (-1 if out of bounds)
; =============================================================================

; =============================================================================
; INT A0h: GINIT - Initialize Graphics LIO
; =============================================================================
lio_ginit:
        LIO_ENTER

        ; Ensure GRCG is disabled
        xor     al, al
        out     0x7C, al

        ; Query BIOS 24 kHz flag from 0000:054C (WA_PRXCRT bit 6)
        xor     ax, ax
        mov     es, ax
        mov     al, [es:WA_PRXCRT]
        test    al, 0x40
        jnz     .init_400

        ; 15 kHz monitor -> default 640x200 color
        mov     byte [GW_SCRNMODE], 0
        mov     word [GW_MAX_Y], 199
        mov     ch, 0x80                ; 200L upper, color, bank 0
        jmp     short .init_common

.init_400:
        ; 24 kHz monitor -> default 640x400 color
        mov     byte [GW_SCRNMODE], 3
        mov     word [GW_MAX_Y], 399
        mov     ch, 0xC0                ; 400L all, color, bank 0

.init_common:
        mov     byte [GW_DISP_SW], 0
        mov     byte [GW_ACT_PAGE], 0
        mov     byte [GW_FGCOLOR], 7
        mov     byte [GW_BGCOLOR], 0
        mov     byte [GW_DISP_PAGE], 1
        mov     byte [GW_PALMODE], 0    ; Digital 8-color mode
        mov     byte [GW_BORDER], 0
        mov     byte [GW_BANK], 0
        mov     byte [GW_YOFF], 0
        mov     byte [GW_PLANES], 3
        mov     byte [GW_MONO_PLN], 0
        mov     word [GW_VIEWX1], 0
        mov     word [GW_VIEWY1], 0
        mov     word [GW_VIEWX2], 639
        mov     ax, [GW_MAX_Y]
        mov     [GW_VIEWY2], ax
        mov     byte [GW_DISP_BANK], 0
        mov     byte [GW_DISP_FLAGS], 1

        ; Initialize digital palette shadow [0, 1, 2, 3, 4, 5, 6, 7]
        xor     bx, bx
.pal_init_loop:
        mov     [GW_DIGPAL + bx], bl
        inc     bx
        cmp     bx, 8
        jb      .pal_init_loop

        ; Hardware setup: digital 8-color, bank 0 draw/display, border 0
        xor     al, al
        out     0x6A, al                ; Digital 8-color mode (Mode FF2 bit0=0)
        out     0xA4, al                ; Display bank 0
        out     0xA6, al                ; Draw bank 0
        out     0x6C, al                ; Border color 0
        call    lio_program_digital_palette

        ; Program Slave GDC display area & enable graphics via INT 18h
        mov     ah, 0x42                ; CH already set above
        int     0x18
        mov     ah, 0x40                ; Graphics display ON
        int     0x18

        jmp     lio_ret_ok

; =============================================================================
; INT A1h: GSCREEN - Set Graphics Screen Mode & Active/Display Pages
; =============================================================================
; Parameter block at DS:BX:
;   +0 (u8): scrnmode (0=200L col, 1=200L mono, 2=400L mono, 3=400L col, FF=keep)
;   +1 (u8): disp_sw  (0/1/3=ON, 2=OFF, FF=keep)
;   +2 (u8): act_page (active drawing page, FF=keep)
;   +3 (u8): disp_page(display page mask/number, FF=keep)
; =============================================================================
lio_gscreen:
        LIO_ENTER
        call    lio_ensure_init
        mov     si, [bp + LIO_BX]

        ; Track whether screen mode changes (if so, reset viewport)
        mov     dl, [GW_SCRNMODE]       ; DL = old scrnmode
        mov     al, [si + 0]            ; Requested scrnmode
        cmp     al, 0xFF
        je      .mode_keep
        cmp     al, 3
        ja      .err_illegal
        mov     [GW_SCRNMODE], al
.mode_keep:
        mov     al, [si + 1]            ; disp_sw
        cmp     al, 0xFF
        je      .sw_keep
        mov     [GW_DISP_SW], al
.sw_keep:
        mov     al, [si + 2]            ; act_page
        cmp     al, 0xFF
        je      .act_keep
        mov     [GW_ACT_PAGE], al
.act_keep:
        mov     al, [si + 3]            ; disp_page
        cmp     al, 0xFF
        je      .disp_keep
        mov     [GW_DISP_PAGE], al
.disp_keep:

        ; Derive GW_MAX_Y, GW_PLANES, GW_BANK, GW_YOFF, GW_MONO_PLN from mode & act_page
        mov     al, [GW_SCRNMODE]
        mov     ah, [GW_ACT_PAGE]

        cmp     al, 0
        je      .cfg_200_col
        cmp     al, 1
        je      .cfg_200_mono
        cmp     al, 2
        je      .cfg_400_mono
        ; Fall through: mode 3 = 640x400 color
.cfg_400_col:
        mov     word [GW_MAX_Y], 399
        mov     byte [GW_YOFF], 0
        mov     bl, ah
        and     bl, 0x01                ; Page 0 -> bank 0, Page 1 -> bank 1
        mov     [GW_BANK], bl
        mov     byte [GW_MONO_PLN], 0
        mov     bl, 3
        cmp     byte [GW_PALMODE], 2
        jne     .c400_set
        mov     bl, 4
.c400_set:
        jmp     .set_planes

.cfg_200_col:
        mov     word [GW_MAX_Y], 199
        ; Page 0: bank0 upper, 1: bank0 lower, 2: bank1 upper, 3: bank1 lower
        mov     bl, ah
        shr     bl, 1
        and     bl, 0x01
        mov     [GW_BANK], bl
        xor     bl, bl
        test    ah, 0x01
        jz      .c200_yok
        mov     bl, 200
.c200_yok:
        mov     [GW_YOFF], bl
        mov     byte [GW_MONO_PLN], 0
        mov     bl, 3
        cmp     byte [GW_PALMODE], 2
        jne     .c200_set
        mov     bl, 4
.c200_set:
        jmp     .set_planes

.cfg_400_mono:
        mov     word [GW_MAX_Y], 399
        mov     byte [GW_YOFF], 0
        ; 3 planes/bank (8c) or 4 planes/bank (16c)
        mov     cl, 3
        cmp     byte [GW_PALMODE], 2
        jne     .m400_div
        mov     cl, 4
.m400_div:
        xor     bx, bx
        mov     bl, ah                  ; act_page
        mov     ax, bx
        div     cl                      ; AL = bank (0/1), AH = plane (0..3)
        and     al, 0x01
        mov     [GW_BANK], al
        mov     [GW_MONO_PLN], ah
        mov     bl, 1
        jmp     short .set_planes

.cfg_200_mono:
        mov     word [GW_MAX_Y], 199
        ; Pages 0..5 (or 0..7): bit0 selects upper/lower, quotient selects plane/bank
        mov     bl, ah
        and     bl, 0x01
        mov     byte [GW_YOFF], 0
        jz      .m200_yok
        mov     byte [GW_YOFF], 200
.m200_yok:
        mov     al, ah
        shr     al, 1                   ; plane index across banks
        mov     cl, 3
        cmp     byte [GW_PALMODE], 2
        jne     .m200_div
        mov     cl, 4
.m200_div:
        xor     ah, ah
        div     cl                      ; AL = bank, AH = plane
        and     al, 0x01
        mov     [GW_BANK], al
        mov     [GW_MONO_PLN], ah
        mov     bl, 1

.set_planes:
        mov     [GW_PLANES], bl

        ; Reset viewport if screen mode changed or current viewport exceeds max_y
        mov     ax, [GW_MAX_Y]
        cmp     dl, [GW_SCRNMODE]
        jne     .reset_view
        cmp     [GW_VIEWY2], ax
        jle     .view_ok
.reset_view:
        mov     word [GW_VIEWX1], 0
        mov     word [GW_VIEWY1], 0
        mov     word [GW_VIEWX2], 639
        mov     [GW_VIEWY2], ax
.view_ok:

        ; Select draw bank (port 0xA6)
        call    lio_select_draw_bank

        ; Compute INT 18h AH=42h CH byte from scrnmode & disp_page
        mov     al, [GW_SCRNMODE]
        mov     bl, [GW_DISP_PAGE]
        xor     ch, ch                  ; Build CH
        cmp     al, 2
        jae     .disp_400

        ; 200-line mode:
        ;   disp_page bitmask: bit0(1)=b0 upper, bit1(2)=b0 lower, bit2(4)=b1 upper, bit3(8)=b1 lower
        mov     ch, 0x80                ; Default: 200L upper, bank 0
        mov     byte [GW_DISP_BANK], 0
        cmp     al, 1
        jne     .d200_col
        or      ch, 0x20                ; Monochrome bit
        ; In mono 200L: odd bits (2,8,32) -> lower; high bits (>=8 or >=0x10) -> bank 1
        test    bl, 0x2A                ; Any lower-half page bit?
        jz      .d200_m_bank
        test    bl, 0x15                ; Any upper-half page bit?
        jnz     .d200_m_bank
        and     ch, 0x7F                ; Select lower 200L
.d200_m_bank:
        test    bl, 0x07
        jnz     .apply_gdc
        test    bl, 0x38
        jz      .apply_gdc
        or      ch, 0x10
        mov     byte [GW_DISP_BANK], 1
        jmp     short .apply_gdc

.d200_col:
        test    bl, 0x03                ; Bank 0 (page 0 or 1)?
        jnz     .d200_c_b0
        test    bl, 0x0C                ; Bank 1 (page 2 or 3)?
        jz      .apply_gdc
        or      ch, 0x10                ; Bank 1
        mov     byte [GW_DISP_BANK], 1
        test    bl, 0x04                ; Page 2 (upper)?
        jnz     .apply_gdc
        and     ch, 0x7F                ; Page 3 (lower)
        jmp     short .apply_gdc
.d200_c_b0:
        test    bl, 0x01                ; Page 0 (upper)?
        jnz     .apply_gdc
        and     ch, 0x7F                ; Page 1 (lower)
        jmp     short .apply_gdc

.disp_400:
        mov     ch, 0xC0                ; 400L all, bank 0
        mov     byte [GW_DISP_BANK], 0
        cmp     al, 2
        jne     .d400_col
        or      ch, 0x20                ; Monochrome
        test    bl, 0x07                ; Bank 0 planes?
        jnz     .apply_gdc
        test    bl, 0x38                ; Bank 1 planes?
        jz      .apply_gdc
        or      ch, 0x10
        mov     byte [GW_DISP_BANK], 1
        jmp     short .apply_gdc
.d400_col:
        test    bl, 0x01                ; Page 0 (bank 0)?
        jnz     .apply_gdc
        test    bl, 0x02                ; Page 1 (bank 1)?
        jz      .apply_gdc
        or      ch, 0x10
        mov     byte [GW_DISP_BANK], 1

.apply_gdc:
        ; Record display 200L lower-half indicator in GW_DISP_FLAGS bit 1 for GCOPY
        and     byte [GW_DISP_FLAGS], 0xFD
        test    ch, 0x80                ; bit7==0 => 200L lower half
        jnz     .disp_yoff_ok
        or      byte [GW_DISP_FLAGS], 0x02
.disp_yoff_ok:
        mov     ah, 0x42                ; Set Slave GDC display area/bank/mode
        int     0x18

        ; Graphics display ON/OFF:
        ;   OFF if disp_sw == 2 OR disp_page == 0; otherwise ON
        cmp     byte [GW_DISP_SW], 2
        je      .disp_off
        cmp     byte [GW_DISP_PAGE], 0
        je      .disp_off
        or      byte [GW_DISP_FLAGS], 0x01
        mov     ah, 0x40
        int     0x18
        jmp     lio_ret_ok

.disp_off:
        and     byte [GW_DISP_FLAGS], 0xFE
        mov     ah, 0x41
        int     0x18
        jmp     lio_ret_ok

.err_illegal:
        jmp     lio_ret_illegal

; =============================================================================
; INT A2h: GVIEW - Set Viewport & Optional Interior Fill / Border Frame
; =============================================================================
; Parameter block at DS:BX:
;   +0 (i16): x1
;   +2 (i16): y1
;   +4 (i16): x2
;   +6 (i16): y2
;   +8 (u8) : fill_color   (0xFF = no fill)
;   +9 (u8) : border_color (0xFF = no border)
; =============================================================================
lio_gview:
        LIO_ENTER
        call    lio_ensure_init
        mov     si, [bp + LIO_BX]

        mov     ax, [si + 0]            ; x1
        mov     cx, [si + 4]            ; x2
        cmp     ax, cx
        jle     .x_ord
        xchg    ax, cx
.x_ord:
        mov     bx, [si + 2]            ; y1
        mov     dx, [si + 6]            ; y2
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

        ; Save new viewport in GWORK (DS:062E..0635)
        mov     [GW_VIEWX1], ax
        mov     [GW_VIEWY1], bx
        mov     [GW_VIEWX2], cx
        mov     [GW_VIEWY2], dx

        call    lio_select_draw_bank

        ; Optional interior fill (+8 != 0xFF)
        mov     al, [si + 8]
        cmp     al, 0xFF
        je      .no_fill
        push    si
        mov     dl, al                  ; DL = fill color
        mov     ax, [GW_VIEWX1]
        mov     cx, [GW_VIEWX2]
        mov     bx, [GW_VIEWY1]
        mov     si, [GW_VIEWY2]
        call    lio_fill_rect_solid
        pop     si
.no_fill:

        ; Optional 1-px outer border (+9 != 0xFF) drawn 1 dot outside viewport
        ; (clipped to screen bounds 0..639 x 0..GW_MAX_Y)
        mov     al, [si + 9]
        cmp     al, 0xFF
        je      .done

        ; Temporarily widen viewport to full screen so outer border isn't clipped by viewport
        push    word [GW_VIEWX1]
        push    word [GW_VIEWY1]
        push    word [GW_VIEWX2]
        push    word [GW_VIEWY2]

        mov     word [GW_VIEWX1], 0
        mov     word [GW_VIEWY1], 0
        mov     word [GW_VIEWX2], 639
        mov     dx, [GW_MAX_Y]
        mov     [GW_VIEWY2], dx

        ; Retrieve original x1, y1, x2, y2 from stack (reload SI=SP each time):
        ;   [si+6]=x1, [si+4]=y1, [si+2]=x2, [si+0]=y2
        mov     dl, al                  ; DL = border color

        ; Top edge: y = y1 - 1, x = (x1 - 1) .. (x2 + 1)
        mov     si, sp
        mov     bx, [ss:si + 4]
        dec     bx
        mov     ax, [ss:si + 6]
        dec     ax
        mov     cx, [ss:si + 2]
        inc     cx
        push    dx
        call    lio_hline_solid
        pop     dx

        ; Bottom edge: y = y2 + 1, x = (x1 - 1) .. (x2 + 1)
        mov     si, sp
        mov     bx, [ss:si + 0]
        inc     bx
        mov     ax, [ss:si + 6]
        dec     ax
        mov     cx, [ss:si + 2]
        inc     cx
        push    dx
        call    lio_hline_solid
        pop     dx

        ; Left edge: x = x1 - 1, y = (y1 - 1) .. (y2 + 1)
        mov     si, sp
        mov     ax, [ss:si + 6]
        dec     ax
        mov     bx, [ss:si + 4]
        dec     bx
        mov     cx, [ss:si + 0]
        inc     cx
        push    dx
        call    lio_vline_solid
        pop     dx

        ; Right edge: x = x2 + 1, y = (y1 - 1) .. (y2 + 1)
        mov     si, sp
        mov     ax, [ss:si + 2]
        inc     ax
        mov     bx, [ss:si + 4]
        dec     bx
        mov     cx, [ss:si + 0]
        inc     cx
        call    lio_vline_solid

        ; Restore viewport
        pop     word [GW_VIEWY2]
        pop     word [GW_VIEWX2]
        pop     word [GW_VIEWY1]
        pop     word [GW_VIEWX1]

.done:
        jmp     lio_ret_ok

.err_illegal:
        jmp     lio_ret_illegal

; =============================================================================
; INT A3h: GCOLOR1 - Set Graphics Colors & Color/Palette Mode
; =============================================================================
; Parameter block at DS:BX:
;   +0 (u8): (reserved / display mode)
;   +1 (u8): bgcolor (0xFF = keep)
;   +2 (u8): border  (0xFF = keep -> port 0x6C)
;   +3 (u8): fgcolor (0xFF = keep)
;   +4 (u8): palmode (0=digital 8c, 1=analog 8c, 2=analog 16c, 0xFF=keep)
; =============================================================================
lio_gcolor1:
        LIO_ENTER
        call    lio_ensure_init
        mov     si, [bp + LIO_BX]

        mov     al, [si + 1]            ; bgcolor
        cmp     al, 0xFF
        je      .bg_keep
        mov     [GW_BGCOLOR], al
.bg_keep:
        mov     al, [si + 2]            ; border
        cmp     al, 0xFF
        je      .bd_keep
        mov     [GW_BORDER], al
        out     0x6C, al
.bd_keep:
        mov     al, [si + 3]            ; fgcolor
        cmp     al, 0xFF
        je      .fg_keep
        mov     [GW_FGCOLOR], al
.fg_keep:
        mov     al, [si + 4]            ; palmode
        cmp     al, 0xFF
        je      .pm_done
        cmp     al, 2
        ja      .err_illegal
        mov     [GW_PALMODE], al

        or      al, al
        jnz     .set_analog

        ; palmode == 0: Digital 8-color (Mode FF2 bit0 = 0)
        xor     al, al
        out     0x6A, al
        xor     bx, bx
.rst_dig:
        mov     [GW_DIGPAL + bx], bl
        inc     bx
        cmp     bx, 8
        jb      .rst_dig
        call    lio_program_digital_palette
        cmp     byte [GW_PLANES], 1
        je      .pm_done
        mov     byte [GW_PLANES], 3
        jmp     short .pm_done

.set_analog:
        ; palmode == 1 (analog 8-color) or 2 (analog 16-color): Mode FF2 bit0 = 1
        mov     bl, al                  ; BL = 1 or 2
        mov     al, 0x01
        out     0x6A, al
        call    lio_program_default_analog_palette
        cmp     byte [GW_PLANES], 1
        je      .pm_done
        mov     byte [GW_PLANES], 3
        cmp     bl, 2
        jne     .pm_done
        mov     byte [GW_PLANES], 4

.pm_done:
        jmp     lio_ret_ok

.err_illegal:
        jmp     lio_ret_illegal

; =============================================================================
; INT A4h: GCOLOR2 - Set Individual Palette Entry
; =============================================================================
; Parameter block at DS:BX:
;   +0 (u8) : palette index (0..7 in digital/analog 8c; 0..15 in analog 16c)
;   +1 (u8) : digital GRB color 0..7 (when GW_PALMODE == 0)
;   +1 (u16): analog 12-bit 0x0GRB color (when GW_PALMODE == 1 or 2)
; =============================================================================
lio_gcolor2:
        LIO_ENTER
        call    lio_ensure_init
        mov     si, [bp + LIO_BX]

        xor     bx, bx
        mov     bl, [si + 0]            ; Palette index
        mov     al, [GW_PALMODE]
        or      al, al
        jnz     .analog_pal

        ; --- Digital 8-color palette (index 0..7, color 0..7) ---
        cmp     bl, 7
        ja      .err_illegal
        mov     al, [si + 1]
        cmp     al, 7
        ja      .err_illegal
        mov     [GW_DIGPAL + bx], al
        call    lio_program_digital_palette
        jmp     lio_ret_ok

.analog_pal:
        ; --- Analog 4096-color palette (index 0..7 or 0..15, word 0x0GRB) ---
        mov     dl, 7
        cmp     al, 2
        jne     .chk_idx
        mov     dl, 15
.chk_idx:
        cmp     bl, dl
        ja      .err_illegal

        mov     dx, [si + 1]            ; DX = 0x0GRB (G=bits11..8, R=bits7..4, B=bits3..0)
        mov     al, bl
        out     0xA8, al                ; Palette index
        mov     al, dh
        and     al, 0x0F
        out     0xAA, al                ; Green (0..15)
        mov     al, dl
        mov     cl, 4
        shr     al, cl
        out     0xAC, al                ; Red (0..15)
        mov     al, dl
        and     al, 0x0F
        out     0xAE, al                ; Blue (0..15)
        jmp     lio_ret_ok

.err_illegal:
        jmp     lio_ret_illegal

; =============================================================================
; INT A5h: GCLS - Clear Active Viewport to Background Color
; =============================================================================
lio_gcls:
        LIO_ENTER
        call    lio_ensure_init
        call    lio_select_draw_bank

        mov     ax, [GW_VIEWX1]
        mov     bx, [GW_VIEWY1]
        mov     cx, [GW_VIEWX2]
        mov     si, [GW_VIEWY2]
        mov     dl, [GW_BGCOLOR]
        call    lio_fill_rect_solid
        jmp     lio_ret_ok

; =============================================================================
; INT A6h: GPSET - Plot Single Clipped Pixel
; =============================================================================
; Parameter block at DS:BX:
;   +0 (i16): X
;   +2 (i16): Y
;   +4 (u8) : color (0xFF = GW_FGCOLOR)
; =============================================================================
lio_gpset:
        LIO_ENTER
        call    lio_ensure_init
        call    lio_select_draw_bank
        mov     si, [bp + LIO_BX]

        mov     ax, [si + 0]            ; X
        mov     bx, [si + 2]            ; Y
        mov     dl, [si + 4]            ; Color
        cmp     dl, 0xFF
        jne     .col_ok
        mov     dl, [GW_FGCOLOR]
.col_ok:
        call    lio_plot_pixel_clipped
        jmp     lio_ret_ok

; =============================================================================
; INT A7h: GLINE - Draw Line / Box (B) / Filled Box (BF: Solid or Tile)
; =============================================================================
; Parameter block at DS:BX:
;   +0  (i16): x1
;   +2  (i16): y1
;   +4  (i16): x2
;   +6  (i16): y2
;   +8  (u8) : color (0xFF = GW_FGCOLOR)
;   +9  (u8) : box_mode (0=line, 1=B, 2=BF)
;   +10 (u8) : sw (0=normal, 1=style[+11..+12] or BF fill color[+11], 2=BF tile)
;   +11 (u16): style (line/B with sw=1) or +11 (u8): fill_color (BF with sw=1)
;   +13 (u8) : tile_len (BF with sw=2)
;   +14 (u16): tile_off
;   +16 (u16): tile_seg
; =============================================================================
lio_gline:
        LIO_ENTER
        call    lio_ensure_init
        call    lio_select_draw_bank
        mov     si, [bp + LIO_BX]

        ; Resolve primary color
        mov     dl, [si + 8]
        cmp     dl, 0xFF
        jne     .col_ok
        mov     dl, [GW_FGCOLOR]
.col_ok:
        mov     al, [si + 9]            ; box_mode
        cmp     al, 1
        je      .mode_box
        cmp     al, 2
        je      .mode_bf

        ; --- box_mode == 0: Single Line (optional 16-bit style) ---
        mov     di, 0xFFFF              ; Default solid style
        cmp     byte [si + 10], 1
        jne     .line_go
        mov     di, [si + 11]           ; Caller 16-bit style
.line_go:
        push    word [si + 6]           ; y2
        push    word [si + 4]           ; x2
        push    word [si + 2]           ; y1
        push    word [si + 0]           ; x1
        call    lio_draw_line_styled    ; DL=color, DI=style, stack args
        add     sp, 8
        jmp     lio_ret_ok

.mode_box:
        ; --- box_mode == 1: Box Outline (B) with optional 16-bit style ---
        mov     di, 0xFFFF
        cmp     byte [si + 10], 1
        jne     .box_go
        mov     di, [si + 11]
.box_go:
        ; Order x1<=x2, y1<=y2
        mov     ax, [si + 0]
        mov     cx, [si + 4]
        cmp     ax, cx
        jle     .bx_ord
        xchg    ax, cx
.bx_ord:
        mov     bx, [si + 2]
        mov     si, [si + 6]
        cmp     bx, si
        jle     .by_ord
        xchg    bx, si
.by_ord:
        ; Draw 4 edges: top, right, bottom, left
        ; Stack locals: [x1, y1, x2, y2]
        push    si                      ; y2
        push    cx                      ; x2
        push    bx                      ; y1
        push    ax                      ; x1
        mov     si, sp                  ; SS:SI -> [x1, y1, x2, y2]

        ; Top: (x1, y1) -> (x2, y1)
        push    word [ss:si + 2]
        push    word [ss:si + 4]
        push    word [ss:si + 2]
        push    word [ss:si + 0]
        call    lio_draw_line_styled
        add     sp, 8

        ; Bottom (if y2 != y1): (x1, y2) -> (x2, y2)
        mov     ax, [ss:si + 6]
        cmp     ax, [ss:si + 2]
        je      .box_done
        push    ax
        push    word [ss:si + 4]
        push    ax
        push    word [ss:si + 0]
        call    lio_draw_line_styled
        add     sp, 8

        ; Left: (x1, y1) -> (x1, y2)
        push    word [ss:si + 6]
        push    word [ss:si + 0]
        push    word [ss:si + 2]
        push    word [ss:si + 0]
        call    lio_draw_line_styled
        add     sp, 8

        ; Right (if x2 != x1): (x2, y1) -> (x2, y2)
        mov     ax, [ss:si + 4]
        cmp     ax, [ss:si + 0]
        je      .box_done
        push    word [ss:si + 6]
        push    ax
        push    word [ss:si + 2]
        push    ax
        call    lio_draw_line_styled
        add     sp, 8

.box_done:
        add     sp, 8
        jmp     lio_ret_ok

.mode_bf:
        ; --- box_mode == 2: Filled Box (BF) ---
        ; Order x1<=x2, y1<=y2
        mov     ax, [si + 0]
        mov     cx, [si + 4]
        cmp     ax, cx
        jle     .bf_xord
        xchg    ax, cx
.bf_xord:
        mov     bx, [si + 2]
        mov     di, [si + 6]
        cmp     bx, di
        jle     .bf_yord
        xchg    bx, di
.bf_yord:
        ; Check sw (+10): 0=solid color, 1=fill color(+11)+outline(+8), 2=tile+outline
        cmp     byte [si + 10], 2
        je      .bf_tile
        cmp     byte [si + 10], 1
        je      .bf_fill_and_border

        ; sw == 0: Solid fill with DL (primary color)
        mov     si, di                  ; SI = y2
        call    lio_fill_rect_solid
        jmp     lio_ret_ok

.bf_fill_and_border:
        ; sw == 1: Fill interior with +11 (if != 0xFF, else DL), then draw outline in DL
        push    di                      ; y2
        push    cx                      ; x2
        push    bx                      ; y1
        push    ax                      ; x1
        push    dx                      ; border color (DL)
        mov     dh, [si + 11]           ; fill color
        cmp     dh, 0xFF
        jne     .bf_fc_ok
        mov     dh, dl
.bf_fc_ok:
        mov     dl, dh
        mov     si, di                  ; SI = y2
        call    lio_fill_rect_solid
        pop     dx                      ; border color (DL)
        pop     ax                      ; x1
        pop     bx                      ; y1
        pop     cx                      ; x2
        pop     di                      ; y2
        jmp     short .bf_draw_outline

.bf_tile:
        ; sw == 2: Tile fill from tile_seg:tile_off (+16:+14), len=+13, then optional border
        push    di                      ; y2
        push    cx                      ; x2
        push    bx                      ; y1
        push    ax                      ; x1
        push    dx                      ; border color in DL (orig +8 checked below)
        push    word [si + 8]           ; save raw +8 byte to check if border requested

        mov     dh, [si + 13]           ; DH = tile_len
        mov     es, [si + 16]           ; ES = tile_seg
        mov     si, [si + 14]           ; SI = tile_off

        ; Clip rectangle against viewport before row loop
        cmp     cx, [GW_VIEWX1]
        jl      .bf_tile_done
        cmp     ax, [GW_VIEWX2]
        jg      .bf_tile_done
        cmp     di, [GW_VIEWY1]
        jl      .bf_tile_done
        cmp     bx, [GW_VIEWY2]
        jg      .bf_tile_done
        cmp     ax, [GW_VIEWX1]
        jge     .bft_x1ok
        mov     ax, [GW_VIEWX1]
.bft_x1ok:
        cmp     cx, [GW_VIEWX2]
        jle     .bft_x2ok
        mov     cx, [GW_VIEWX2]
.bft_x2ok:
        cmp     bx, [GW_VIEWY1]
        jge     .bft_y1ok
        mov     bx, [GW_VIEWY1]
.bft_y1ok:
        cmp     di, [GW_VIEWY2]
        jle     .bft_y2ok
        mov     di, [GW_VIEWY2]
.bft_y2ok:
        ; Row loop: BX = y .. DI = y2, AX = x1, CX = x2, ES:SI = tile, DH = tile_len
.bft_row:
        push    ax
        push    bx
        push    cx
        push    dx
        push    di
        mov     dl, dh                  ; DL = tile_len
        call    lio_hline_tile
        pop     di
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        inc     bx
        cmp     bx, di
        jle     .bft_row

.bf_tile_done:
        pop     si                      ; raw +8 in low byte (SL)
        pop     dx                      ; resolved border color in DL
        pop     ax                      ; x1
        pop     bx                      ; y1
        pop     cx                      ; x2
        pop     di                      ; y2
        ; Only draw border if caller explicitly passed a border color (+8 != 0xFF)
        push    ax
        mov     ax, si
        cmp     al, 0xFF
        pop     ax
        je      .bf_finish

.bf_draw_outline:
        ; Draw solid outline box (AX=x1, BX=y1, CX=x2, DI=y2, DL=color)
        push    ax
        push    bx
        push    cx
        push    dx
        push    di
        call    lio_hline_solid         ; Top: x1..x2 at y1
        pop     di
        pop     dx
        pop     cx
        pop     bx
        pop     ax

        push    ax
        push    bx
        push    cx
        push    dx
        push    di
        mov     bx, di
        call    lio_hline_solid         ; Bottom: x1..x2 at y2
        pop     di
        pop     dx
        pop     cx
        pop     bx
        pop     ax

        push    ax
        push    bx
        push    cx
        push    dx
        push    di
        mov     cx, di
        call    lio_vline_solid         ; Left: x1 at y1..y2
        pop     di
        pop     dx
        pop     cx
        pop     bx
        pop     ax

        mov     ax, cx
        mov     cx, di
        call    lio_vline_solid         ; Right: x2 at y1..y2

.bf_finish:
        jmp     lio_ret_ok

; =============================================================================
; INT AFh: GPOINT2 - Read Pixel Color at (X, Y)
; =============================================================================
; Parameter block at DS:BX:
;   +0 (i16): X
;   +2 (i16): Y
; Return:
;   AX = pixel color (0..15; AH=0, AL=color), or AX = 0xFFFF (-1) if out of bounds
; =============================================================================
lio_gpoint2:
        LIO_ENTER
        call    lio_ensure_init
        call    lio_select_draw_bank
        mov     si, [bp + LIO_BX]

        mov     ax, [si + 0]            ; X
        mov     bx, [si + 2]            ; Y

        ; Bounds check against current screen (0..639 x 0..GW_MAX_Y)
        cmp     ax, 0
        jl      .out_of_bounds
        cmp     ax, 639
        jg      .out_of_bounds
        cmp     bx, 0
        jl      .out_of_bounds
        cmp     bx, [GW_MAX_Y]
        jg      .out_of_bounds

        call    lio_read_pixel_raw      ; Returns AL = color (0..15)
        xor     ah, ah
        mov     [bp + LIO_AX], ax
        jmp     lio_ret_common

.out_of_bounds:
        mov     word [bp + LIO_AX], 0xFFFF
        jmp     lio_ret_common

; =============================================================================
; Shared Primitive Helpers (used by GVIEW, GCLS, GLINE, GCIRCLE)
; =============================================================================

; -----------------------------------------------------------------------------
; lio_fill_rect_solid: Fill clipped solid rectangle (AX=x1, BX=y1, CX=x2, SI=y2)
;                      with color DL. Uses fast GRCG RMW; leaves GRCG OFF.
; Input : AX=x1, BX=y1, CX=x2, SI=y2 (ordered x1<=x2, y1<=y2), DL=color, DS=GWORK
; Clobbers: AX, BX, CX, DX, SI, DI, ES
; -----------------------------------------------------------------------------
lio_fill_rect_solid:
        ; Clip against viewport
        cmp     cx, [GW_VIEWX1]
        jl      .done
        cmp     ax, [GW_VIEWX2]
        jg      .done
        cmp     si, [GW_VIEWY1]
        jl      .done
        cmp     bx, [GW_VIEWY2]
        jg      .done

        cmp     ax, [GW_VIEWX1]
        jge     .x1_ok
        mov     ax, [GW_VIEWX1]
.x1_ok:
        cmp     cx, [GW_VIEWX2]
        jle     .x2_ok
        mov     cx, [GW_VIEWX2]
.x2_ok:
        cmp     bx, [GW_VIEWY1]
        jge     .y1_ok
        mov     bx, [GW_VIEWY1]
.y1_ok:
        cmp     si, [GW_VIEWY2]
        jle     .y2_ok
        mov     si, [GW_VIEWY2]
.y2_ok:
        ; Arm GRCG RMW once for all rows
        push    ax
        push    cx
        mov     al, dl
        mov     ah, 0xC0                ; RMW mode
        call    lio_grcg_set_solid
        pop     cx
        pop     ax

.row_loop:
        push    ax
        push    bx
        push    cx
        call    lio_hline_grcg_rmw_unclipped
        pop     cx
        pop     bx
        pop     ax
        inc     bx
        cmp     bx, si
        jle     .row_loop

        xor     al, al
        out     0x7C, al                ; Disable GRCG
.done:
        ret

; -----------------------------------------------------------------------------
; lio_vline_solid: Draw clipped vertical solid line at X=AX, Y=BX..CX, color DL
; Input : AX=x, BX=y1, CX=y2, DL=color, DS=GWORK
; Clobbers: AX, BX, CX, DX, DI, ES
; -----------------------------------------------------------------------------
lio_vline_solid:
        cmp     bx, cx
        jle     .y_ord
        xchg    bx, cx
.y_ord:
        cmp     ax, [GW_VIEWX1]
        jl      .done
        cmp     ax, [GW_VIEWX2]
        jg      .done
        cmp     cx, [GW_VIEWY1]
        jl      .done
        cmp     bx, [GW_VIEWY2]
        jg      .done
        cmp     bx, [GW_VIEWY1]
        jge     .y1_ok
        mov     bx, [GW_VIEWY1]
.y1_ok:
        cmp     cx, [GW_VIEWY2]
        jle     .y2_ok
        mov     cx, [GW_VIEWY2]
.y2_ok:
        ; Arm GRCG RMW once for the entire column
        push    ax
        push    cx
        mov     al, dl
        mov     ah, 0xC0
        call    lio_grcg_set_solid
        pop     cx
        pop     ax

        ; Compute start byte offset DI = (y1 + yoff)*80 + (x >> 3) and bit mask DH
        push    ax
        mov     ax, bx
        call    lio_calc_row_off        ; DI = row offset
        pop     ax
        mov     dx, ax
        shr     ax, 1
        shr     ax, 1
        shr     ax, 1
        add     di, ax
        push    bx
        mov     bx, dx
        and     bx, 0x07
        mov     dl, [cs:lio_bit_mask + bx]
        pop     bx

        sub     cx, bx
        inc     cx                      ; CX = pixel count (>= 1)
        mov     ax, SEG_GVRAM_B
        mov     es, ax
.vloop:
        mov     [es:di], dl
        add     di, LIO_STRIDE
        loop    .vloop

        xor     al, al
        out     0x7C, al
.done:
        ret

; -----------------------------------------------------------------------------
; lio_draw_line_styled: Clipped Bresenham line with 16-bit rotating style
; Input : Stack args (caller cleans 8 bytes):
;           [sp+2]=x1 (i16), [sp+4]=y1 (i16), [sp+6]=x2 (i16), [sp+8]=y2 (i16)
;         DL = color
;         DI = 16-bit style (0xFFFF = solid; MSB bit 15 tested first)
;         DS = LIO work segment (draw bank already selected)
; Preserves: DS, BP, SI, DI, DX
; -----------------------------------------------------------------------------
lio_draw_line_styled:
        push    bp
        mov     bp, sp
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    di
        push    es

        ; Stack frame:
        ;   [bp+4]=x1, [bp+6]=y1, [bp+8]=x2, [bp+10]=y2
        ; Local variables (14 bytes allocated below BP):
        ;   [bp-16] = style (u16)
        ;   [bp-18] = dx_abs (u16)
        ;   [bp-20] = dy_abs (u16)
        ;   [bp-22] = sx (i16: +1 or -1)
        ;   [bp-24] = sy (i16: +1 or -1)
        ;   [bp-26] = err (i16)
        ;   [bp-28] = count (u16)
        ; Wait: 7 pushed regs = 14 bytes ([bp-2]..[bp-14]), so locals start at [bp-16]
        sub     sp, 14
        mov     [bp - 16], di           ; style

        ; Fast trivial rejection against viewport bounding box
        mov     ax, [bp + 4]            ; x1
        mov     bx, [bp + 8]            ; x2
        cmp     ax, bx
        jle     .xr_ord
        xchg    ax, bx
.xr_ord:
        cmp     bx, [GW_VIEWX1]
        jl      .done_jump
        cmp     ax, [GW_VIEWX2]
        jg      .done_jump

        mov     ax, [bp + 6]            ; y1
        mov     bx, [bp + 10]           ; y2
        cmp     ax, bx
        jle     .yr_ord
        xchg    ax, bx
.yr_ord:
        cmp     bx, [GW_VIEWY1]
        jl      .done_jump
        cmp     ax, [GW_VIEWY2]
        jg      .done_jump

        ; Fast paths for solid (style == 0xFFFF) horizontal or vertical lines
        cmp     word [bp - 16], 0xFFFF
        jne     .bresenham
        mov     ax, [bp + 6]
        cmp     ax, [bp + 10]
        je      .fast_hline
        mov     ax, [bp + 4]
        cmp     ax, [bp + 8]
        je      .fast_vline
        jmp     short .bresenham

.done_jump:
        jmp     .done

.fast_hline:
        mov     ax, [bp + 4]
        mov     cx, [bp + 8]
        mov     bx, [bp + 6]
        call    lio_hline_solid
        jmp     .done

.fast_vline:
        mov     ax, [bp + 4]
        mov     bx, [bp + 6]
        mov     cx, [bp + 10]
        call    lio_vline_solid
        jmp     .done

.bresenham:
        ; Arm GRCG RMW once for the entire line
        mov     al, dl
        mov     ah, 0xC0
        call    lio_grcg_set_solid

        ; Compute dx_abs and sx
        mov     ax, [bp + 8]            ; x2
        sub     ax, [bp + 4]            ; x2 - x1
        mov     word [bp - 22], 1       ; sx = +1
        jns     .dx_pos
        neg     ax
        mov     word [bp - 22], -1      ; sx = -1
.dx_pos:
        mov     [bp - 18], ax           ; dx_abs

        ; Compute dy_abs and sy
        mov     bx, [bp + 10]           ; y2
        sub     bx, [bp + 6]            ; y2 - y1
        mov     word [bp - 24], 1       ; sy = +1
        jns     .dy_pos
        neg     bx
        mov     word [bp - 24], -1      ; sy = -1
.dy_pos:
        mov     [bp - 20], bx           ; dy_abs

        ; Set up ES = SEG_GVRAM_B for fast RMW plotting
        mov     cx, SEG_GVRAM_B
        mov     es, cx

        ; Choose X-major (dx_abs >= dy_abs) vs Y-major (dy_abs > dx_abs)
        cmp     ax, bx
        jb      .y_major

        ; --- X-major loop: AX=dx_abs, BX=dy_abs ---
        inc     ax
        mov     [bp - 28], ax           ; count = dx_abs + 1
        mov     ax, [bp - 18]
        shr     ax, 1                   ; err = dx_abs / 2
        mov     [bp - 26], ax

        mov     ax, [bp + 4]            ; cur_x = x1
        mov     bx, [bp + 6]            ; cur_y = y1
        mov     si, [bp - 16]           ; SI = style
.x_loop:
        rol     si, 1
        jnc     .x_no_plot
        call    lio_plot_pixel_rmw_fast
.x_no_plot:
        dec     word [bp - 28]
        jz      .line_end
        add     ax, [bp - 22]           ; cur_x += sx
        mov     cx, [bp - 26]           ; err
        sub     cx, [bp - 20]           ; err -= dy_abs
        jns     .x_err_ok
        add     cx, [bp - 18]           ; err += dx_abs
        add     bx, [bp - 24]           ; cur_y += sy
.x_err_ok:
        mov     [bp - 26], cx
        jmp     short .x_loop

.y_major:
        ; --- Y-major loop: AX=dx_abs, BX=dy_abs ---
        inc     bx
        mov     [bp - 28], bx           ; count = dy_abs + 1
        mov     ax, [bp - 20]
        shr     ax, 1                   ; err = dy_abs / 2
        mov     [bp - 26], ax

        mov     ax, [bp + 4]            ; cur_x = x1
        mov     bx, [bp + 6]            ; cur_y = y1
        mov     si, [bp - 16]           ; SI = style
.y_loop:
        rol     si, 1
        jnc     .y_no_plot
        call    lio_plot_pixel_rmw_fast
.y_no_plot:
        dec     word [bp - 28]
        jz      .line_end
        add     bx, [bp - 24]           ; cur_y += sy
        mov     cx, [bp - 26]           ; err
        sub     cx, [bp - 18]           ; err -= dx_abs
        jns     .y_err_ok
        add     cx, [bp - 20]           ; err += dy_abs
        add     ax, [bp - 22]           ; cur_x += sx
.y_err_ok:
        mov     [bp - 26], cx
        jmp     short .y_loop

.line_end:
        xor     al, al
        out     0x7C, al                ; Disable GRCG

.done:
        add     sp, 14
        pop     es
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        pop     bp
        ret
