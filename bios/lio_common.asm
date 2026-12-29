; =============================================================================
; QB-BIOS System ROM - Graphics LIO Common Infrastructure (bios/lio_common.asm)
; =============================================================================
; Assembled into Section .lio_area (physical 0xE9000-0xEFFFF, 28 KB, CS=0xE900).
;
; Clean-room 8086 implementation of PC-9801 Graphics LIO shared helpers:
;   - LIO Work Area (`GWORK`) layout in caller DS:0620h..063Fh (32 bytes)
;   - Standard interrupt entry/exit frame preserving all non-return registers
;   - Hardware plane segments (B=A800h, R=B000h, G=B800h, E=E000h)
;   - GRCG (ports 0x7C/0x7E) TDW/RMW fast drawing + guaranteed disable on exit
;   - Viewport clipping, single-pixel plot/read, solid & tiled horizontal spans
;   - Digital 8-color & analog 16-color (4096-color) palette management
; =============================================================================

; -----------------------------------------------------------------------------
; LIO Return Codes (returned in AH)
; -----------------------------------------------------------------------------
LIO_OK                  equ     0x00
LIO_ERR_ILLEGAL         equ     0x05    ; Illegal function call
LIO_ERR_OOM             equ     0x07    ; Out of memory

; -----------------------------------------------------------------------------
; G-VRAM Hardware Constants
; -----------------------------------------------------------------------------
SEG_GVRAM_B             equ     0xA800  ; Plane 0 (Blue)
SEG_GVRAM_R             equ     0xB000  ; Plane 1 (Red)
SEG_GVRAM_G             equ     0xB800  ; Plane 2 (Green)
SEG_GVRAM_E             equ     0xE000  ; Plane 3 (Ext/Intensity)
LIO_STRIDE              equ     80      ; 640 pixels / 8 bits = 80 bytes/row
LIO_SCREEN_W            equ     640

; -----------------------------------------------------------------------------
; LIO Work Area Offsets inside caller DS (DS:0620h..063Fh)
; -----------------------------------------------------------------------------
; Offsets 0620h, 0623h, 0624h, 062Eh, 0630h, 0632h, 0634h are directly read by
; N88-BASIC(86) MS-DOS edition and standard PC-98 LIO callers.
GW_SCRNMODE             equ     0x0620  ; u8 : 0=200L col, 1=200L mono, 2=400L mono, 3=400L col
GW_DISP_SW              equ     0x0621  ; u8 : Display switch (0=norm, 1=mono/alt, 2=OFF, 3=ON)
GW_ACT_PAGE             equ     0x0622  ; u8 : Active drawing page index
GW_FGCOLOR              equ     0x0623  ; u8 : Foreground palette color
GW_BGCOLOR              equ     0x0624  ; u8 : Background palette color
GW_DISP_PAGE            equ     0x0625  ; u8 : Display page selector / bitmask
GW_PALMODE              equ     0x0626  ; u8 : 0=digital 8c, 1=analog 8c, 2=analog 16c
GW_BORDER               equ     0x0627  ; u8 : Border color (port 0x6C)
GW_BANK                 equ     0x0628  ; u8 : Active draw VRAM bank (0/1 -> port 0xA6)
GW_YOFF                 equ     0x0629  ; u8 : Active Y line offset (0 or 200)
GW_PLANES               equ     0x062A  ; u8 : Active plane count (1=mono, 3=8c, 4=16c)
GW_MONO_PLN             equ     0x062B  ; u8 : Mono mode plane index (0=B, 1=R, 2=G, 3=E)
GW_MAX_Y                equ     0x062C  ; u16: Max screen Y (199 or 399)
GW_VIEWX1               equ     0x062E  ; i16: Viewport left X (inclusive)
GW_VIEWY1               equ     0x0630  ; i16: Viewport top Y (inclusive)
GW_VIEWX2               equ     0x0632  ; i16: Viewport right X (inclusive)
GW_VIEWY2               equ     0x0634  ; i16: Viewport bottom Y (inclusive)
GW_DIGPAL               equ     0x0636  ; 8B : Digital palette shadow [0..7] (0636h..063Dh)
GW_DISP_BANK            equ     0x063E  ; u8 : Display VRAM bank (0/1 -> port 0xA4)
GW_DISP_FLAGS           equ     0x063F  ; u8 : bit0=graphics display ON

; -----------------------------------------------------------------------------
; Caller Register Frame at SS:BP (after 9 pushes in lio_enter_frame macro)
; -----------------------------------------------------------------------------
LIO_AX                  equ     0
LIO_BX                  equ     2
LIO_CX                  equ     4
LIO_DX                  equ     6
LIO_BP                  equ     8
LIO_ES                  equ     10
LIO_DI                  equ     12
LIO_SI                  equ     14
LIO_DS                  equ     16
LIO_IP                  equ     18
LIO_CS                  equ     20
LIO_FLAGS               equ     22

; Standard entry macro: save all registers, establish SS:BP frame, CLD
%macro LIO_ENTER 0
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
%endmacro

; -----------------------------------------------------------------------------
; Common LIO Exit Paths (disable GRCG, restore regs, IRET)
; -----------------------------------------------------------------------------
lio_ret_ok:
        mov     byte [bp + LIO_AX + 1], LIO_OK
        jmp     short lio_ret_common

lio_ret_illegal:
        mov     byte [bp + LIO_AX + 1], LIO_ERR_ILLEGAL
        jmp     short lio_ret_common

lio_ret_oom:
        mov     byte [bp + LIO_AX + 1], LIO_ERR_OOM

lio_ret_common:
        ; Always leave GRCG disabled so caller / GDC accesses are never disrupted
        xor     al, al
        out     0x7C, al
        mov     sp, bp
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
; Static Lookup Tables (in CS = 0xE900)
; -----------------------------------------------------------------------------
; G-VRAM plane segments indexed by plane number 0..3
lio_plane_segs:
        dw      SEG_GVRAM_B, SEG_GVRAM_R, SEG_GVRAM_G, SEG_GVRAM_E

; Single-pixel bit masks indexed by (x & 7)
lio_bit_mask:
        db      0x80, 0x40, 0x20, 0x10, 0x08, 0x04, 0x02, 0x01

; Left-edge inclusive fill masks: bits (x & 7)..7 set
lio_left_mask:
        db      0xFF, 0x7F, 0x3F, 0x1F, 0x0F, 0x07, 0x03, 0x01

; Right-edge inclusive fill masks: bits 0..(x & 7) set
lio_right_mask:
        db      0x80, 0xC0, 0xE0, 0xF0, 0xF8, 0xFC, 0xFE, 0xFF

; Default 16-color analog palette table (16 entries x 3 bytes: G, R, B in 0..15)
lio_default_analog_pal:
        db      0,  0,  0               ;  0: Black
        db      0,  0,  7               ;  1: Dark Blue
        db      0,  7,  0               ;  2: Dark Red
        db      0,  7,  7               ;  3: Dark Magenta
        db      7,  0,  0               ;  4: Dark Green
        db      7,  0,  7               ;  5: Dark Cyan
        db      7,  7,  0               ;  6: Dark Yellow
        db      7,  7,  7               ;  7: Light Gray
        db      4,  4,  4               ;  8: Dark Gray
        db      0,  0, 15               ;  9: Bright Blue
        db      0, 15,  0               ; 10: Bright Red
        db      0, 15, 15               ; 11: Bright Magenta
        db      15, 0,  0               ; 12: Bright Green
        db      15, 0, 15               ; 13: Bright Cyan
        db      15, 15, 0               ; 14: Bright Yellow
        db      15, 15, 15              ; 15: Bright White

; -----------------------------------------------------------------------------
; lio_ensure_init: If GWORK was never initialized (GW_PLANES == 0), set sane
;                  640x400 / 640x200 defaults so standalone callers don't fail.
; Input : DS = LIO work segment
; Preserves: all registers
; -----------------------------------------------------------------------------
lio_ensure_init:
        cmp     byte [GW_PLANES], 0
        jne     .ok
        push    ax
        push    es
        xor     ax, ax
        mov     es, ax
        mov     al, [es:WA_PRXCRT]
        pop     es
        mov     byte [GW_SCRNMODE], 0
        mov     word [GW_MAX_Y], 199
        test    al, 0x40
        jz      .is_200
        mov     byte [GW_SCRNMODE], 3
        mov     word [GW_MAX_Y], 399
.is_200:
        mov     byte [GW_DISP_SW], 0
        mov     byte [GW_ACT_PAGE], 0
        mov     byte [GW_FGCOLOR], 7
        mov     byte [GW_BGCOLOR], 0
        mov     byte [GW_DISP_PAGE], 1
        mov     byte [GW_PALMODE], 0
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
        pop     ax
.ok:
        ret

; -----------------------------------------------------------------------------
; lio_select_draw_bank: Write active draw bank (GW_BANK) to port 0xA6.
; Input : DS = LIO work segment
; Clobbers: AL
; -----------------------------------------------------------------------------
lio_select_draw_bank:
        mov     al, [GW_BANK]
        and     al, 0x01
        out     0xA6, al
        ret

; -----------------------------------------------------------------------------
; lio_get_plane_disable_mask: Compute GRCG port 0x7C low-4-bit plane disable mask
; Input : DS = LIO work segment
; Output: AL = disable mask bits 3..0 (0=enable, 1=disable)
;           - 4-plane color : 0x00 (all 4 enabled)
;           - 3-plane color : 0x08 (B,R,G enabled; E disabled)
;           - 1-plane mono  : ~(1 << GW_MONO_PLN) & 0x0F
; -----------------------------------------------------------------------------
lio_get_plane_disable_mask:
        mov     al, [GW_PLANES]
        cmp     al, 4
        je      .p4
        cmp     al, 1
        je      .p1
        mov     al, 0x08                ; 3-plane: disable Plane 3 (E)
        ret
.p4:
        xor     al, al                  ; 4-plane: all enabled
        ret
.p1:
        push    cx
        mov     cl, [GW_MONO_PLN]
        and     cl, 0x03
        mov     al, 0x01
        shl     al, cl
        xor     al, 0x0F                ; Invert: enable only selected plane
        pop     cx
        ret

; -----------------------------------------------------------------------------
; lio_grcg_set_solid: Program GRCG tile registers (0x7E) for a solid color and
;                     enable GRCG in TDW (AH=0x80) or RMW (AH=0xC0) mode.
; Input : AL = color index (0..15; in mono mode non-zero sets selected plane)
;         AH = 0x80 (TDW) or 0xC0 (RMW)
;         DS = LIO work segment
; Clobbers: AX, CX, DX
; -----------------------------------------------------------------------------
lio_grcg_set_solid:
        mov     dl, al                  ; DL = color
        cmp     byte [GW_PLANES], 1
        jne     .color_ready
        ; Monochrome mode: any non-zero color sets all tile regs to 0xFF (only
        ; the active plane is enabled in the disable mask)
        or      dl, dl
        jz      .color_ready
        mov     dl, 0x0F
.color_ready:
        call    lio_get_plane_disable_mask
        or      al, ah                  ; Combine TDW/RMW mode with plane disable mask
        out     0x7C, al                ; Enable GRCG & reset tile register pointer to 0

        ; Write 4 tile bytes (Plane 0=B, 1=R, 2=G, 3=E)
        mov     cx, 4
.tile_loop:
        xor     al, al
        shr     dl, 1
        jnc     .tile_wr
        mov     al, 0xFF
.tile_wr:
        out     0x7E, al
        loop    .tile_loop
        ret

; -----------------------------------------------------------------------------
; lio_grcg_set_tile4: Program GRCG with explicit 4-plane tile bytes (B,R,G,E)
; Input : BL = Plane 0 (B), BH = Plane 1 (R), DL = Plane 2 (G), DH = Plane 3 (E)
;         AH = 0x80 (TDW) or 0xC0 (RMW)
;         DS = LIO work segment
; Clobbers: AL
; -----------------------------------------------------------------------------
lio_grcg_set_tile4:
        call    lio_get_plane_disable_mask
        or      al, ah
        out     0x7C, al
        mov     al, bl
        out     0x7E, al
        mov     al, bh
        out     0x7E, al
        mov     al, dl
        out     0x7E, al
        mov     al, dh
        out     0x7E, al
        ret

; -----------------------------------------------------------------------------
; lio_grcg_off: Disable GRCG (port 0x7C <- 0x00)
; -----------------------------------------------------------------------------
lio_grcg_off:
        push    ax
        xor     al, al
        out     0x7C, al
        pop     ax
        ret

; -----------------------------------------------------------------------------
; lio_calc_row_off: Compute G-VRAM byte offset for row Y: (Y + GW_YOFF) * 80
; Input : AX = Y (0..399), DS = LIO work segment
; Output: DI = byte offset in G-VRAM segment
; Clobbers: AX, DX
; -----------------------------------------------------------------------------
lio_calc_row_off:
        xor     dx, dx
        mov     dl, [GW_YOFF]
        add     ax, dx                  ; AX = physical Y (0..399)
        ; AX * 80 = (AX * 16) + (AX * 64)
        shl     ax, 1
        shl     ax, 1
        shl     ax, 1
        shl     ax, 1                   ; AX = y * 16
        mov     dx, ax
        shl     ax, 1
        shl     ax, 1                   ; AX = y * 64
        add     ax, dx                  ; AX = y * 80
        mov     di, ax
        ret

; -----------------------------------------------------------------------------
; lio_clip_point: Test if signed (AX=x, BX=y) is inside current viewport
; Input : AX = x (i16), BX = y (i16), DS = LIO work segment
; Output: CF = 0 if inside viewport, CF = 1 if outside
; Preserves: all registers
; -----------------------------------------------------------------------------
lio_clip_point:
        cmp     ax, [GW_VIEWX1]
        jl      .out
        cmp     ax, [GW_VIEWX2]
        jg      .out
        cmp     bx, [GW_VIEWY1]
        jl      .out
        cmp     bx, [GW_VIEWY2]
        jg      .out
        clc
        ret
.out:
        stc
        ret

; -----------------------------------------------------------------------------
; lio_plot_pixel_clipped: Plot single pixel (AX=x, BX=y) in color DL,
;                         clipped to current viewport.
;                         Uses GRCG RMW; caller must have draw bank selected.
; Input : AX = x (i16), BX = y (i16), DL = color, DS = LIO work segment
; Preserves: AX, BX, CX, DX, SI, DI, ES
; -----------------------------------------------------------------------------
lio_plot_pixel_clipped:
        call    lio_clip_point
        jc      .skip
        push    ax
        push    bx
        push    cx
        push    dx
        push    di
        push    es

        ; Program GRCG RMW for solid color DL
        push    ax
        mov     al, dl
        mov     ah, 0xC0                ; RMW mode
        call    lio_grcg_set_solid
        pop     ax

        ; Compute DI = (y + yoff)*80 + (x >> 3) and bit mask in AL
        push    ax                      ; Save x
        mov     ax, bx
        call    lio_calc_row_off        ; DI = row offset
        pop     ax                      ; AX = x
        mov     bx, ax
        shr     ax, 1
        shr     ax, 1
        shr     ax, 1                   ; AX = x >> 3
        add     di, ax
        and     bx, 0x07
        mov     al, [cs:lio_bit_mask + bx]

        mov     cx, SEG_GVRAM_B
        mov     es, cx
        mov     [es:di], al             ; Single GRCG RMW write updates all planes!

        xor     al, al
        out     0x7C, al                ; Disable GRCG

        pop     es
        pop     di
        pop     dx
        pop     cx
        pop     bx
        pop     ax
.skip:
        ret

; -----------------------------------------------------------------------------
; lio_plot_pixel_rmw_fast: Plot pixel (AX=x, BX=y) assuming GRCG RMW is ALREADY
;                          programmed for the desired color & draw bank selected!
; Input : AX = x (i16), BX = y (i16), DS = LIO work segment, ES = SEG_GVRAM_B
; Preserves: AX, BX, CX, DX, SI, DI, ES
; -----------------------------------------------------------------------------
lio_plot_pixel_rmw_fast:
        call    lio_clip_point
        jc      .skip
        push    ax
        push    bx
        push    dx
        push    di

        push    ax
        mov     ax, bx
        call    lio_calc_row_off
        pop     ax
        mov     bx, ax
        shr     ax, 1
        shr     ax, 1
        shr     ax, 1
        add     di, ax
        and     bx, 0x07
        mov     al, [cs:lio_bit_mask + bx]
        mov     [es:di], al

        pop     di
        pop     dx
        pop     bx
        pop     ax
.skip:
        ret

; -----------------------------------------------------------------------------
; lio_read_pixel_raw: Read pixel color at valid screen coordinate (AX=x, BX=y)
;                     Assumes GRCG is OFF and draw bank is already selected!
; Input : AX = x (0..639), BX = y (0..max_y), DS = LIO work segment
; Output: AL = pixel color (0..15; 0/1 in mono mode)
; Preserves: BX, CX, DX, SI, DI, ES
; -----------------------------------------------------------------------------
lio_read_pixel_raw:
        push    bx
        push    cx
        push    dx
        push    di
        push    es

        push    ax                      ; Save x
        mov     ax, bx
        call    lio_calc_row_off        ; DI = row offset
        pop     ax
        mov     bx, ax
        shr     ax, 1
        shr     ax, 1
        shr     ax, 1
        add     di, ax                  ; DI = byte offset
        and     bx, 0x07
        mov     dh, [cs:lio_bit_mask + bx] ; DH = bit mask

        cmp     byte [GW_PLANES], 1
        je      .read_mono

        ; Color mode (3 or 4 planes): assemble bit0=B, bit1=R, bit2=G[, bit3=E]
        xor     dl, dl                  ; DL = accumulated color
        mov     ax, SEG_GVRAM_B
        mov     es, ax
        test    [es:di], dh
        jz      .no_b
        or      dl, 0x01
.no_b:
        mov     ax, SEG_GVRAM_R
        mov     es, ax
        test    [es:di], dh
        jz      .no_r
        or      dl, 0x02
.no_r:
        mov     ax, SEG_GVRAM_G
        mov     es, ax
        test    [es:di], dh
        jz      .no_g
        or      dl, 0x04
.no_g:
        cmp     byte [GW_PLANES], 4
        jb      .done_read
        mov     ax, SEG_GVRAM_E
        mov     es, ax
        test    [es:di], dh
        jz      .done_read
        or      dl, 0x08
.done_read:
        mov     al, dl
        pop     es
        pop     di
        pop     dx
        pop     cx
        pop     bx
        ret

.read_mono:
        xor     bx, bx
        mov     bl, [GW_MONO_PLN]
        and     bl, 0x03
        shl     bx, 1
        mov     ax, [cs:lio_plane_segs + bx]
        mov     es, ax
        xor     al, al
        test    [es:di], dh
        jz      .mono_done
        mov     al, 0x01
.mono_done:
        pop     es
        pop     di
        pop     dx
        pop     cx
        pop     bx
        ret

; -----------------------------------------------------------------------------
; lio_hline_solid: Draw clipped horizontal solid span [AX=x1 .. CX=x2] at y=BX
;                  with color DL. Uses fast GRCG RMW/TDW; leaves GRCG OFF.
; Input : AX = x1 (i16), CX = x2 (i16), BX = y (i16), DL = color, DS = LIO work
; Preserves: DS, BP
; -----------------------------------------------------------------------------
lio_hline_solid:
        ; Ensure x1 <= x2
        cmp     ax, cx
        jle     .x_ord
        xchg    ax, cx
.x_ord:
        ; Clip Y against viewport
        cmp     bx, [GW_VIEWY1]
        jl      .done
        cmp     bx, [GW_VIEWY2]
        jg      .done
        ; Clip X against viewport
        cmp     cx, [GW_VIEWX1]
        jl      .done
        cmp     ax, [GW_VIEWX2]
        jg      .done
        cmp     ax, [GW_VIEWX1]
        jge     .x1_ok
        mov     ax, [GW_VIEWX1]
.x1_ok:
        cmp     cx, [GW_VIEWX2]
        jle     .x2_ok
        mov     cx, [GW_VIEWX2]
.x2_ok:
        ; Program GRCG RMW with solid color DL (also handles full middle bytes
        ; by writing 0xFF, which is identical to TDW and avoids switching modes!)
        push    ax
        push    cx
        push    dx
        mov     al, dl
        mov     ah, 0xC0                ; RMW mode
        call    lio_grcg_set_solid
        pop     dx
        pop     cx
        pop     ax

        call    lio_hline_grcg_rmw_unclipped

        xor     al, al
        out     0x7C, al                ; Disable GRCG
.done:
        ret

; -----------------------------------------------------------------------------
; lio_hline_grcg_rmw_unclipped: Fill horizontal span [AX=x1 .. CX=x2] at y=BX
;                               assuming 0 <= x1 <= x2 < 640, GRCG RMW ALREADY
;                               armed, and draw bank ALREADY selected!
; Input : AX = x1, CX = x2, BX = y, DS = LIO work
; Clobbers: AX, BX, CX, DX, DI, ES
; -----------------------------------------------------------------------------
lio_hline_grcg_rmw_unclipped:
        push    ax                      ; Save x1
        mov     ax, bx
        call    lio_calc_row_off        ; DI = row byte offset
        pop     ax                      ; AX = x1

        mov     dx, SEG_GVRAM_B
        mov     es, dx

        ; Compute left byte index (SI-free: use DX) and right byte index
        mov     bx, ax
        and     bx, 0x07
        mov     dl, [cs:lio_left_mask + bx] ; DL = left edge mask

        mov     bx, cx
        and     bx, 0x07
        mov     dh, [cs:lio_right_mask + bx] ; DH = right edge mask

        shr     ax, 1
        shr     ax, 1
        shr     ax, 1                   ; AX = byte_x1
        shr     cx, 1
        shr     cx, 1
        shr     cx, 1                   ; CX = byte_x2

        add     di, ax                  ; ES:DI -> first byte
        sub     cx, ax                  ; CX = byte_x2 - byte_x1
        jnz     .multi_byte

        ; Single byte span: mask = left_mask & right_mask
        mov     al, dl
        and     al, dh
        mov     [es:di], al
        ret

.multi_byte:
        ; Write left edge byte
        mov     al, dl
        stosb
        dec     cx                      ; Middle full bytes = (byte_x2 - byte_x1) - 1
        jz      .right_byte

        ; Fill full middle bytes with 0xFF (RMW replaces all 8 bits with tile!)
        mov     al, 0xFF
        rep     stosb

.right_byte:
        mov     al, dh
        stosb
        ret

; -----------------------------------------------------------------------------
; lio_load_tile_row: Load 4-plane tile bytes (BL=B, BH=R, DL=G, DH=E) for row Y
;                    from caller tile string (ES:SI, length CL bytes).
; Input : AX = Y (row index)
;         ES:SI = tile string address
;         CL = tile length in bytes (1..255; 0 => solid 0)
;         DS = LIO work segment
; Output: BL=B, BH=R, DL=G, DH=E
; Preserves: AX, CX, SI, DI, ES, DS, BP
; -----------------------------------------------------------------------------
lio_load_tile_row:
        xor     bx, bx
        xor     dx, dx
        or      cl, cl
        jz      .done

        push    ax
        push    cx
        push    si

        ; Step size per row = GW_PLANES (1, 3, or 4)
        xor     ch, ch
        mov     bl, [GW_PLANES]         ; BL = planes per row (1, 3, or 4)
        or      bl, bl
        jnz     .pl_ok
        mov     bl, 3
.pl_ok:
        ; n_rows = (tile_len + planes - 1) / planes
        push    ax                      ; Save Y
        xor     ah, ah
        mov     al, cl                  ; tile_len
        add     al, bl
        dec     al
        adc     ah, 0
        div     bl                      ; AL = n_rows (>= 1)
        mov     bh, al                  ; BH = n_rows
        pop     ax                      ; AX = Y
        ; row_idx = Y % n_rows (use 16-bit unsigned mod via DIV BH if n_rows>1)
        cmp     bh, 1
        jbe     .row_zero
        xor     dx, dx
        push    bx
        xor     bh, bh
        ; Actually use DIV with 16-bit divisor = n_rows
        pop     bx
        push    cx
        mov     cl, bh
        xor     ch, ch
        div     cx                      ; DX = Y % n_rows
        pop     cx
        mov     ax, dx
        jmp     short .have_row
.row_zero:
        xor     ax, ax
.have_row:
        ; Byte offset in tile string = row_idx * planes
        mul     bl                      ; AX = row_idx * planes
        ; Note: CL = tile_len (CH=0). Read up to `planes` bytes while offset < tile_len
        mov     bh, cl                  ; BH = tile_len
        mov     cl, bl                  ; CL = planes (1..4)
        add     si, ax                  ; ES:SI -> start of row in tile string
        sub     bh, al                  ; BH = remaining bytes available in tile
        jbe     .empty_row

        xor     dx, dx
        xor     ax, ax                  ; AL=B, AH=R; DL=G, DH=E
        ; Plane 0 (B)
        mov     al, [es:si]
        inc     si
        dec     bh
        jz      .pack
        dec     cl
        jz      .pack
        ; Plane 1 (R)
        mov     ah, [es:si]
        inc     si
        dec     bh
        jz      .pack
        dec     cl
        jz      .pack
        ; Plane 2 (G)
        mov     dl, [es:si]
        inc     si
        dec     bh
        jz      .pack
        dec     cl
        jz      .pack
        ; Plane 3 (E)
        mov     dh, [es:si]
.pack:
        mov     bx, ax                  ; BL=B, BH=R, DL=G, DH=E
        cmp     byte [GW_PLANES], 1
        jne     .pop_done
        ; In mono mode, replicate plane 0 byte to all 4 tile regs (only selected plane enabled)
        mov     bh, bl
        mov     dl, bl
        mov     dh, bl
        jmp     short .pop_done
.empty_row:
        xor     bx, bx
        xor     dx, dx
.pop_done:
        pop     si
        pop     cx
        pop     ax
.done:
        ret

; -----------------------------------------------------------------------------
; lio_hline_tile: Draw clipped horizontal tiled span [AX=x1 .. CX=x2] at y=BX
; Input : AX = x1, CX = x2, BX = y, DS = LIO work
;         ES:SI = tile string, DL = tile_len
; Preserves: DS, ES, SI, BP
; -----------------------------------------------------------------------------
lio_hline_tile:
        cmp     ax, cx
        jle     .x_ord
        xchg    ax, cx
.x_ord:
        cmp     bx, [GW_VIEWY1]
        jl      .done
        cmp     bx, [GW_VIEWY2]
        jg      .done
        cmp     cx, [GW_VIEWX1]
        jl      .done
        cmp     ax, [GW_VIEWX2]
        jg      .done
        cmp     ax, [GW_VIEWX1]
        jge     .x1_ok
        mov     ax, [GW_VIEWX1]
.x1_ok:
        cmp     cx, [GW_VIEWX2]
        jle     .x2_ok
        mov     cx, [GW_VIEWX2]
.x2_ok:
        push    ax
        push    bx
        push    cx
        push    dx
        push    es
        push    di

        ; Load 4-plane tile bytes for row Y = BX
        push    ax
        push    cx
        mov     ax, bx
        mov     cl, dl                  ; tile_len
        call    lio_load_tile_row       ; BL=B, BH=R, DL=G, DH=E
        mov     ah, 0xC0                ; RMW mode
        call    lio_grcg_set_tile4
        pop     cx
        pop     ax

        ; Reload BX = y from stack (stack layout: di, es, dx, cx, bx, ax -> [sp+8] = bx)
        ; Simpler: preserve y in BP? No, BP is frame! Save y in a temporary push:
        pop     di
        pop     es
        pop     dx
        pop     cx
        pop     bx
        pop     ax

        push    es
        push    si
        push    dx
        call    lio_hline_grcg_rmw_unclipped
        xor     al, al
        out     0x7C, al
        pop     dx
        pop     si
        pop     es
.done:
        ret

; -----------------------------------------------------------------------------
; lio_program_digital_palette: Write all 8 shadowed digital palette entries
;                              GW_DIGPAL[0..7] to hardware ports 0xA8..0xAE.
; Input : DS = LIO work segment
; Clobbers: AX, CX
; -----------------------------------------------------------------------------
lio_program_digital_palette:
        mov     cl, 4
        ; Port 0xA8: (pal[3] << 4) | pal[7]
        mov     al, [GW_DIGPAL + 3]
        and     al, 0x07
        shl     al, cl
        mov     ah, [GW_DIGPAL + 7]
        and     ah, 0x07
        or      al, ah
        out     0xA8, al
        ; Port 0xAA: (pal[1] << 4) | pal[5]
        mov     al, [GW_DIGPAL + 1]
        and     al, 0x07
        shl     al, cl
        mov     ah, [GW_DIGPAL + 5]
        and     ah, 0x07
        or      al, ah
        out     0xAA, al
        ; Port 0xAC: (pal[2] << 4) | pal[6]
        mov     al, [GW_DIGPAL + 2]
        and     al, 0x07
        shl     al, cl
        mov     ah, [GW_DIGPAL + 6]
        and     ah, 0x07
        or      al, ah
        out     0xAC, al
        ; Port 0xAE: (pal[0] << 4) | pal[4]
        mov     al, [GW_DIGPAL + 0]
        and     al, 0x07
        shl     al, cl
        mov     ah, [GW_DIGPAL + 4]
        and     ah, 0x07
        or      al, ah
        out     0xAE, al
        ret

; -----------------------------------------------------------------------------
; lio_program_default_analog_palette: Program 16 default analog RGB entries
; Input : none (assumes port 0x6A = 0x01 already set)
; Clobbers: AX, CX, SI
; -----------------------------------------------------------------------------
lio_program_default_analog_palette:
        mov     si, lio_default_analog_pal
        xor     cx, cx                  ; CL = palette index 0..15
.loop:
        mov     al, cl
        out     0xA8, al
        mov     al, [cs:si]             ; Green
        out     0xAA, al
        mov     al, [cs:si + 1]         ; Red
        out     0xAC, al
        mov     al, [cs:si + 2]         ; Blue
        out     0xAE, al
        add     si, 3
        inc     cx
        cmp     cx, 16
        jb      .loop
        ret
