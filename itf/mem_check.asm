; =============================================================================
; QB-BIOS ITF - Memory Check, VRAM/MSW Init & Display Module (itf/mem_check.asm)
; =============================================================================
; Responsibilities:
;   1. Clear all 640 KB of conventional RAM (00000h - 9FFFFh) without stack.
;   2. Clear TVRAM characters (A000:0000-1FFF) and attributes (A000:2000-3FDF),
;      strictly preserving battery-backed Memory Switch area (A3FE0-A3FFF).
;   3. Validate Memory Switch (A3FE2..A3FFE); write default values ONLY when
;      uninitialized (all 0x00 / all 0xFF) or corrupted (invalid SW3 mem size).
;   4. Clear Graphics VRAM (A8000-BFFFF, banks 0 & 1).
;   5. Detect CPU (V30 vs 80286) and probe extended memory above 1 MB (128 KB
;      blocks up to 14.6 MB, respecting port 0x043B 15 MB hole) via 80286
;      protected mode, storing block count in 0000:0401 (`MEMB_EXPMMSZ`).
;   6. Pre-initialize BIOS work area flags (0000:0480, 0000:0500, 0000:0501).
;   7. Display ITF startup banner and detected memory count on text screen.
; =============================================================================

; -----------------------------------------------------------------------------
; mem_clear_conventional_ram: Zero 00000h - 9FFFFh (640 KB) without stack
; Input : BP = return offset in CS
; -----------------------------------------------------------------------------
mem_clear_conventional_ram:
        xor     bx, bx                  ; Start at segment 0000h
        xor     ax, ax
.seg_loop:
        mov     es, bx
        xor     di, di
        mov     cx, 0x8000              ; 32768 words = 64 KB
        rep     stosw
        add     bx, 0x1000              ; Next 64 KB segment
        cmp     bx, 0xA000              ; Stop before TVRAM (A0000h)
        jb      .seg_loop
        jmp     bp

; -----------------------------------------------------------------------------
; mem_init_vram_and_memsw: Clear TVRAM (protecting MSW), validate MSW, clear GRAM
; -----------------------------------------------------------------------------
mem_init_vram_and_memsw:
        push    ax
        push    bx
        push    cx
        push    si
        push    di
        push    es

        mov     ax, TVRAM_SEG
        mov     es, ax

        ; 1. Clear text character plane (A000:0000 - A000:1FFF) to spaces
        xor     di, di
        mov     ax, 0x0020
        mov     cx, TVRAM_CHAR_WORDS
        rep     stosw

        ; 2. Clear text attribute plane (A000:2000 - A000:3FDF) to white (0xE1)
        ;    Stops at 0x3FE0 so Memory Switch area A3FE0-A3FFF is untouched!
        mov     di, TVRAM_ATTR_START
        mov     ax, 0x00E1
        mov     cx, TVRAM_ATTR_SAFE_WORDS
        rep     stosw

        ; 3. Validate battery-backed Memory Switch (8 bytes at A3FE2, stride 4)
        ;    Re-initialize ONLY if all 0x00, all 0xFF, or (SW3 & 0x07) > 4.
        mov     di, TVRAM_MSW_START
        mov     cx, 8
        xor     bl, bl                  ; OR accumulator (0 => all 0x00)
        mov     bh, 0xFF                ; AND accumulator (0xFF => all 0xFF)
.msw_scan:
        mov     al, [es:di]
        or      bl, al
        and     bh, al
        add     di, 4
        loop    .msw_scan

        or      bl, bl                  ; All zeros?
        jz      .msw_load_defaults
        cmp     bh, 0xFF                ; All 0xFF?
        je      .msw_load_defaults

        mov     al, [es:0x3FEA]         ; SW3: bits 0..2 = base memory size (0..4)
        and     al, 0x07
        cmp     al, 4
        jbe     .msw_valid

.msw_load_defaults:
        ; Unlock Memory Switch write access (Mode FF1 bit 6 = 1)
        mov     al, 0x0D
        out     0x68, al
        mov     si, msw_default_values
        mov     di, TVRAM_MSW_START
        mov     cx, 8
.msw_write_loop:
        mov     al, [cs:si]
        mov     [es:di], al
        inc     si
        add     di, 4
        loop    .msw_write_loop
        ; Re-lock Memory Switch write protection (Mode FF1 bit 6 = 0)
        mov     al, 0x0C
        out     0x68, al

.msw_valid:
        ; 4. Clear Graphics VRAM (A8000-BFFFF) on banks 0 and 1
        xor     bl, bl                  ; bank 0, then bank 1
.gram_bank_loop:
        mov     al, bl
        out     0xA6, al                ; Select access VRAM bank
        mov     ax, 0xA800              ; B plane (A8000)
        call    .clear_32kb_plane
        mov     ax, 0xB000              ; R plane (B0000)
        call    .clear_32kb_plane
        mov     ax, 0xB800              ; G plane (B8000)
        call    .clear_32kb_plane
        inc     bl
        cmp     bl, 2
        jb      .gram_bank_loop
        xor     al, al
        out     0xA6, al                ; Restore access bank 0

        pop     es
        pop     di
        pop     si
        pop     cx
        pop     bx
        pop     ax
        ret

.clear_32kb_plane:
        mov     es, ax
        xor     di, di
        xor     ax, ax
        mov     cx, 0x4000              ; 16384 words = 32 KB
        rep     stosw
        ret

; Default PC-9801 Memory Switch bytes (SW1..SW8)
msw_default_values:
        db      0x48, 0x05, 0x04, 0x00, 0x01, 0x00, 0x00, 0x6E

; -----------------------------------------------------------------------------
; mem_detect_and_init_work_area:
;   - Detects V30 vs 80286+ CPU
;   - Probes extended RAM on 80286+ (storing 128 KB block count at 0000:0401)
;   - Populates BIOS work area bytes (0000:0480, 0000:0500, 0000:0501)
; -----------------------------------------------------------------------------
mem_detect_and_init_work_area:
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    di
        push    ds
        push    es

        xor     ax, ax
        mov     ds, ax
        mov     es, ax

        ; Default: 0 extended memory blocks
        mov     byte [WA_EXPMMSZ], 0x00

        ; --- Runtime CPU detection (strictly 8086-safe) ---
        ; On 8086/V30, `PUSH SP` pushes (SP - 2), so popped AX != SP.
        ; On 80286+, `PUSH SP` pushes original SP, so popped AX == SP.
        push    sp
        pop     ax
        cmp     ax, sp
        jne     .cpu_is_v30

        ; Also check PC-98 port 0x42 bit 1 (0 = 80286, 1 = V30)
        in      al, 0x42
        test    al, 0x02
        jnz     .cpu_is_v30

        ; --- 80286+ path: probe extended RAM in protected mode ---
        mov     byte [WA_SYS_TYPE], 0x41 ; 80286 + PC-9801VM/VX/UX type
        call    mem_probe_ext_286
        jmp     short .set_bios_flags

.cpu_is_v30:
        mov     byte [WA_SYS_TYPE], 0x40 ; V30 + PC-9801VM/VX/UX type

.set_bios_flags:
        ; MEMB_BIOS_FLAG0 (0000:0500) = 0x01
        mov     byte [WA_BIOS_FLAG0], 0x01

        ; MEMB_BIOS_FLAG1 (0000:0501):
        ;   bit 7 (0x80): 1 = 8MHz series PIT (port 0x42 bit 5)
        ;   bit 6 (0x40): 1 = V30 CPU (port 0x42 bit 1)
        ;   bit 5 (0x20): 1 = 640KB / PC-9801VM+ standard
        ;   bits 2..0   : base memory size code from Memory Switch SW3 (A3FEA)
        mov     bl, 0x20
        in      al, 0x42
        test    al, 0x20
        jz      .clk_10mhz
        or      bl, 0x80
.clk_10mhz:
        test    al, 0x02
        jz      .cpu_flag_done
        or      bl, 0x40
.cpu_flag_done:
        mov     ax, TVRAM_SEG
        mov     es, ax
        mov     al, [es:0x3FEA]         ; SW3
        and     al, 0x07
        or      bl, al
        mov     [WA_BIOS_FLAG1], bl

        pop     es
        pop     ds
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret

; -----------------------------------------------------------------------------
; mem_probe_ext_286: Probe extended RAM (0x100000..0xF9FFFF) in 80286 PM
; -----------------------------------------------------------------------------
; Only called after runtime detection confirms an 80286+ CPU.
; Probes contiguous 128 KB blocks (both 64 KB halves) starting at 0x100000
; up to 0xF9FFFF (117 blocks = 14.6 MB max). Automatically stops at open bus
; or the 15 MB memory hole (0xF00000 when port 0x043B bit 2 is set).
; Clears each detected 128 KB block to 0x0000, records count in 0000:0401,
; and returns cleanly to Real Mode via 80286 shutdown reset (`OUT 0xF0, 0`).
; -----------------------------------------------------------------------------
        cpu     286

mem_probe_ext_286:
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    di
        push    ds
        push    es

        cli
        cld
        xor     ax, ax
        mov     ds, ax
        mov     es, ax

        ; 1. Copy 5-entry temporary GDT + GDTR descriptor to 0000:0600
        mov     si, itf_pm_gdt_template
        mov     di, ITF_TEMP_GDT_BASE
        mov     cx, (itf_pm_gdt_template_end - itf_pm_gdt_template)
.copy_gdt:
        mov     al, [cs:si]
        mov     [di], al
        inc     si
        inc     di
        loop    .copy_gdt

        ; 2. Place anti-wraparound sentinel at physical 0x000000
        mov     word [0x0000], 0xA55A

        ; 3. Enable A20 line (24-bit addressing)
        xor     al, al
        out     0xF2, al
        out     0x5F, al

        ; 4. Set up shutdown return frame so `OUT 0xF0, 0` returns right here:
        ;    Push CS:IP (`F800:.pm_resume`), save SS:SP to 0000:0404..0407,
        ;    write internal signature at 0000:0408..040B, clear SHUT0 (bit 7).
        mov     ax, cs
        push    ax
        mov     ax, .pm_resume
        push    ax
        mov     [WA_SHUT_SP], sp
        mov     [WA_SHUT_SS], ss
        mov     word [WA_ITF_PM_SIG0], ITF_PM_SIG0_VAL
        mov     word [WA_ITF_PM_SIG1], ITF_PM_SIG1_VAL

        mov     al, 0x0E                ; Port 0x35 bit 7 = 0 (SHUT0 active)
        out     0x37, al

        ; 5. Load GDTR and enter 80286 Protected Mode
        lgdt    [ITF_TEMP_GDTR_OFF]
        smsw    ax
        or      ax, 0x0001              ; PE = 1
        lmsw    ax
        jmp     0x0008:.pm_entered

.pm_entered:
        ; Now executing in 80286 Protected Mode (CS = 0x0008 -> base 0x0F8000)
        mov     ax, 0x0010              ; Low RAM data segment (base 0x000000)
        mov     ds, ax
        mov     ax, 0x0020              ; Stack segment (base 0x000300)
        mov     ss, ax

        xor     bl, bl                  ; BL = valid 128 KB block count
        mov     bh, 0x10                ; BH = physical base bits 23..16 (1 MB)

.pm_block_loop:
        cmp     bh, 0xFA                ; Stop before 0xFA0000 hardware reserve
        jae     .pm_probe_done

        ; Probe first 64 KB half (base = BH << 16)
        mov     al, bh
        call    .pm_probe_64kb_half
        jnz     .pm_probe_done

        ; Probe second 64 KB half (base = (BH + 1) << 16)
        mov     al, bh
        inc     al
        call    .pm_probe_64kb_half
        jnz     .pm_probe_done

        ; Both halves valid: zero full 128 KB block
        mov     al, bh
        call    .pm_clear_64kb_half
        mov     al, bh
        inc     al
        call    .pm_clear_64kb_half

        inc     bl                      ; Count this 128 KB block
        add     bh, 2                   ; Advance by 128 KB (2 * 64 KB)
        jmp     short .pm_block_loop

.pm_probe_done:
        ; Store detected 128 KB block count in BIOS work area 0000:0401
        mov     [WA_EXPMMSZ], bl
        ; Clear anti-wrap sentinel at 0000:0000
        mov     word [0x0000], 0x0000

        ; Trigger 80286 CPU-only reset to return cleanly to Real Mode
        xor     al, al
        out     0xF0, al
        hlt
        jmp     short $

; PM Helper: probe 64 KB segment at physical base (AL << 16)
; Returns ZF=1 if RAM is present & writable without aliasing 0x000000; ZF=0 otherwise.
.pm_probe_64kb_half:
        mov     [ITF_TEMP_GDT_BASE + 0x18 + 4], al ; Update descriptor 0x18 base_hi
        mov     ax, 0x0018
        mov     es, ax                  ; Reload ES segment cache

        ; Pattern 1: 0x55AA at offset 0x0000, complement 0xAA55 at 0x0002
        mov     word [es:0x0000], 0x55AA
        mov     word [es:0x0002], 0xAA55
        cmp     word [es:0x0000], 0x55AA
        jne     .probe_fail
        ; Ensure physical 0x000000 sentinel was not overwritten (A20 wrap guard)
        cmp     word [ds:0x0000], 0xA55A
        jne     .probe_fail

        ; Pattern 2: 0xAA55 at offset 0x0000, complement 0x55AA at 0x0002
        mov     word [es:0x0000], 0xAA55
        mov     word [es:0x0002], 0x55AA
        cmp     word [es:0x0000], 0xAA55
        jne     .probe_fail

        ; Also verify top of the 64 KB half (offset 0xFFFE)
        mov     word [es:0xFFFE], 0x3CC3
        mov     word [es:0xFFFC], 0xC33C
        cmp     word [es:0xFFFE], 0x3CC3
        jne     .probe_fail

        xor     ax, ax                  ; ZF = 1 (success)
        ret
.probe_fail:
        or      al, 0x01                ; ZF = 0 (no RAM)
        ret

; PM Helper: zero 64 KB segment at physical base (AL << 16)
.pm_clear_64kb_half:
        mov     [ITF_TEMP_GDT_BASE + 0x18 + 4], al
        mov     ax, 0x0018
        mov     es, ax
        xor     di, di
        xor     ax, ax
        mov     cx, 0x8000              ; 32768 words = 64 KB
        rep     stosw
        ret

; Real-mode resume point after `OUT 0xF0, 0` shutdown reset
.pm_resume:
        cli
        cld
        ; Restore SHUT0 = 1 (normal state)
        mov     al, 0x0F
        out     0x37, al

        ; Zero temporary GDT/GDTR area (0000:0600..063F) and saved SS:SP
        xor     ax, ax
        mov     ds, ax
        mov     es, ax
        mov     di, ITF_TEMP_GDT_BASE
        mov     cx, 0x0020              ; 32 words = 64 bytes
        rep     stosw
        mov     word [WA_SHUT_SP], 0x0000
        mov     word [WA_SHUT_SS], 0x0000

        pop     es
        pop     ds
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret

        cpu     8086                    ; Return to strict 8086 mode

; 5-entry 80286 GDT + GDTR template copied to 0000:0600
itf_pm_gdt_template:
        ; 0x00: Null descriptor
        dw      0x0000, 0x0000, 0x0000, 0x0000
        ; 0x08: ITF Code segment (base 0x0F8000, limit 0xFFFF, R/X Ring 0)
        dw      0xFFFF, 0x8000
        db      0x0F, 0x9A
        dw      0x0000
        ; 0x10: Low RAM Data segment (base 0x000000, limit 0xFFFF, R/W Ring 0)
        dw      0xFFFF, 0x0000
        db      0x00, 0x92
        dw      0x0000
        ; 0x18: Extended RAM probe Data segment (base patched dynamically)
        dw      0xFFFF, 0x0000
        db      0x10, 0x92
        dw      0x0000
        ; 0x20: Stack Data segment (base 0x000300, limit 0xFFFF, R/W Ring 0)
        dw      0xFFFF, 0x0300
        db      0x00, 0x92
        dw      0x0000
        ; Pad to +0x30 for GDTR
        times   (0x30 - ($ - itf_pm_gdt_template)) db 0x00
        ; +0x30 (0000:0630): GDTR (limit = 5*8 - 1 = 0x0027, base = 0x000600)
        dw      0x0027
        dw      ITF_TEMP_GDT_BASE
        db      0x00, 0x00
itf_pm_gdt_template_end:

; =============================================================================
; Text Screen Display Helpers (direct TVRAM writes at A000:0000)
; =============================================================================

; itf_display_banner: Show "QB-BIOS ITF" at row 0, col 0
itf_display_banner:
        push    ax
        push    si
        push    di
        push    es

        mov     ax, TVRAM_SEG
        mov     es, ax
        xor     di, di                  ; Row 0, Col 0
        mov     si, str_itf_banner
        call    itf_tvram_puts

        pop     es
        pop     di
        pop     si
        pop     ax
        ret

; itf_display_mem_summary: Show "MEMORY 640KB [+ NNNNNKB] OK" at row 1, col 0
itf_display_mem_summary:
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    di
        push    ds
        push    es

        xor     ax, ax
        mov     ds, ax
        mov     ax, TVRAM_SEG
        mov     es, ax

        mov     di, 160                 ; Row 1, Col 0 (80 chars * 2 bytes)
        mov     si, str_mem_base
        call    itf_tvram_puts

        ; Check extended memory blocks at 0000:0401
        xor     ax, ax
        mov     al, [WA_EXPMMSZ]
        or      al, al
        jz      .print_ok

        mov     si, str_mem_plus
        call    itf_tvram_puts

        ; Convert blocks * 128 KB into decimal KB (max 117 * 128 = 14976 <= 65535)
        mov     cl, 7
        shl     ax, cl
        call    itf_tvram_put_dec16

        mov     si, str_mem_kb
        call    itf_tvram_puts

.print_ok:
        mov     si, str_mem_ok
        call    itf_tvram_puts

        pop     es
        pop     ds
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret

; Helper: write NUL-terminated ASCII string at CS:SI to ES:DI (TVRAM word cells)
itf_tvram_puts:
        push    ax
        xor     ah, ah
.loop:
        mov     al, [cs:si]
        inc     si
        or      al, al
        jz      .done
        stosw
        jmp     short .loop
.done:
        pop     ax
        ret

; Helper: write unsigned 16-bit integer AX in decimal to TVRAM at ES:DI
itf_tvram_put_dec16:
        push    ax
        push    bx
        push    cx
        push    dx

        xor     cx, cx
        mov     bx, 10
.div_loop:
        xor     dx, dx
        div     bx
        add     dl, '0'
        push    dx
        inc     cx
        or      ax, ax
        jnz     .div_loop
.emit_loop:
        pop     ax
        xor     ah, ah
        stosw
        loop    .emit_loop

        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret

str_itf_banner: db "QB-BIOS ITF", 0
str_mem_base:   db "MEMORY 640KB", 0
str_mem_plus:   db " + ", 0
str_mem_kb:     db "KB", 0
str_mem_ok:     db " OK", 0
