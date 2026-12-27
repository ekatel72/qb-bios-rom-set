; =============================================================================
; QB-BIOS System ROM - BIOS Entry, Shutdown Return & Init (bios/entry.asm)
; =============================================================================
; Assembled into Section 3 (.bios_fd80, CS = 0xFD80, physical 0xFD800-0xFFFFF).
;
; Entry points:
;   FD80:0000 (`bios_entry`)      : Reached from FFFF:0000 (reset / shutdown)
;   FD80:0002 (`bios_entry_itf`)  : Standard PC-9801 ITF -> BIOS handoff point
;                                   (reached from both `itf_ux.rom` and
;                                   `qb_itf.rom` via 0000:04F8 trampoline)
; =============================================================================

; -----------------------------------------------------------------------------
; FD80:0000 / FD80:0002: BIOS Entry & 80286 Shutdown Return Dispatch
; -----------------------------------------------------------------------------
bios_entry:
        nop                             ; +0x0000: 2-byte fallthrough so both
        nop                             ; +0x0001: FD80:0000 & FD80:0002 work
bios_entry_itf:
        cli
        cld

        ; Check System Port C (port 0x35) bit 7 = SHUT0:
        ;   SHUT0 == 0 => 80286 Protected-Mode shutdown return (`OUT 0xF0, 0`)
        ;   SHUT0 == 1 => Normal BIOS cold/warm startup
        in      al, 0x35
        test    al, 0x80
        jnz     bios_cold_start

        ; --- 80286 Shutdown Return Path (SHUT0 == 0) ---
        ; Preserve conventional RAM, restore SHUT0=1, restore SS:SP from
        ; 0000:0404..0407, and RETF to caller's real-mode resume address.
        mov     al, 0x0F                ; Set port 0x35 bit 7 (SHUT0 = 1)
        out     0x37, al
        xor     ax, ax
        mov     ds, ax
        mov     sp, [WA_SHUT_SP]
        mov     ss, [WA_SHUT_SS]
        retf

; -----------------------------------------------------------------------------
; Normal BIOS Startup Sequence
; -----------------------------------------------------------------------------
bios_cold_start:
        ; Ensure ITF bank is disabled (safe no-op if already off)
        ; and establish canonical BIOS stack (0030:00FE).
        mov     ax, BIOS_STACK_SEG
        mov     ss, ax
        mov     sp, BIOS_STACK_TOP
        xor     ax, ax
        mov     ds, ax
        mov     es, ax

        ; Clear saved shutdown SS:SP and trampoline residue
        mov     word [WA_SHUT_SP], 0x0000
        mov     word [WA_SHUT_SS], 0x0000
        mov     word [WA_TRAMPOLINE + 0], 0x0000
        mov     word [WA_TRAMPOLINE + 2], 0x0000
        mov     word [WA_TRAMPOLINE + 4], 0x0000

        ; 1. Initialize Interrupt Vector Table (INT 00h..1Fh at 0000:0000..007F)
        call    bios_init_ivt

        ; 2. Initialize BIOS Work Area (0000:0400..05FF) from DIPSW & MEMSW
        call    bios_init_work_area

        ; 3. Configure PIC interrupt masks for keyboard, cascade & FDC IRQs
        call    bios_init_pic_masks

        ; 4. Initialize FDC hardware (1MB & 640KB) and detect attached drives
        call    SEG_BIOS_F800:fdc_init_and_detect

        ; 5. Scan C-Bus expansion ROMs (0xD0000-0xDFFFF, 4 KB stride, 55 AA)
        ;    Registers IDs in 0000:04D0-04DF and invokes +0Ch / +0Fh / +12h
        ;    (initializes SASI HDD BIOS at D000:0000 if attached).
        call    SEG_BIOS_F800:ext_rom_scan_all

        ; 6. Run bootstrap loader (FDD / SASI HDD -> 1FC0:0000, or INT 1Eh)
        jmp     SEG_BIOS_F800:bios_bootstrap

; -----------------------------------------------------------------------------
; bios_init_ivt: Populate INT 00h..1Fh vectors (0000:0000..007F)
; -----------------------------------------------------------------------------
bios_init_ivt:
        push    ax
        push    cx
        push    si
        push    di

        xor     ax, ax
        mov     es, ax
        xor     di, di
        mov     si, bios_ivt_table
        mov     cx, 32 * 2              ; 32 vectors * 2 words (OFF, SEG)
.copy_ivt:
        mov     ax, [cs:si]
        add     si, 2
        stosw
        loop    .copy_ivt

        pop     di
        pop     si
        pop     cx
        pop     ax
        ret

; Initial Interrupt Vector Table for INT 00h..1Fh
bios_ivt_table:
        dw      int_dummy_iret, SEG_BIOS_F800   ; INT 00h: Divide Error
        dw      int_dummy_iret, SEG_BIOS_F800   ; INT 01h: Single Step
        dw      int02_nmi,      SEG_BIOS_F800   ; INT 02h: NMI
        dw      int_dummy_iret, SEG_BIOS_F800   ; INT 03h: Breakpoint
        dw      int_dummy_iret, SEG_BIOS_F800   ; INT 04h: Overflow
        dw      int_dummy_iret, SEG_BIOS_F800   ; INT 05h: COPY key
        dw      int_dummy_iret, SEG_BIOS_F800   ; INT 06h: STOP key
        dw      int_dummy_iret, SEG_BIOS_F800   ; INT 07h: Interval Timer callback
        dw      int08_irq0_pit, SEG_BIOS_F800   ; INT 08h: IRQ0 PIT
        dw      int09_irq1_kbd, SEG_BIOS_F800   ; INT 09h: IRQ1 Keyboard
        dw      int_irq_m_eoi,  SEG_BIOS_F800   ; INT 0Ah: IRQ2 CRTV
        dw      int_irq_m_eoi,  SEG_BIOS_F800   ; INT 0Bh: IRQ3 INT0
        dw      int_irq_m_eoi,  SEG_BIOS_F800   ; INT 0Ch: IRQ4 RS-232C
        dw      int_irq_m_eoi,  SEG_BIOS_F800   ; INT 0Dh: IRQ5 INT1
        dw      int_irq_m_eoi,  SEG_BIOS_F800   ; INT 0Eh: IRQ6 INT2
        dw      int_irq_m_eoi,  SEG_BIOS_F800   ; INT 0Fh: IRQ7 Slave Cascade
        dw      int_irq_s_eoi,  SEG_BIOS_F800   ; INT 10h: IRQ8 Printer
        dw      int_irq_s_eoi,  SEG_BIOS_F800   ; INT 11h: IRQ9 SASI / INT3
        dw      int12_irq10_fd2,SEG_BIOS_F800   ; INT 12h: IRQ10 640KB FDC
        dw      int13_irq11_fd1,SEG_BIOS_F800   ; INT 13h: IRQ11 1MB FDC
        dw      int_irq_s_eoi,  SEG_BIOS_F800   ; INT 14h: IRQ12 INT5 (Sound)
        dw      int_irq_s_eoi,  SEG_BIOS_F800   ; INT 15h: IRQ13 INT6 (Mouse)
        dw      int_irq_s_eoi,  SEG_BIOS_F800   ; INT 16h: IRQ14 Reserved
        dw      int_irq_s_eoi,  SEG_BIOS_F800   ; INT 17h: IRQ15 FPU / Reserved
        dw      int18_handler,  SEG_BIOS_F800   ; INT 18h: CRT / Keyboard BIOS
        dw      int19_handler,  SEG_BIOS_F800   ; INT 19h: RS-232C BIOS
        dw      int1a_handler,  SEG_BIOS_F800   ; INT 1Ah: Printer / CMT BIOS
        dw      int1b_handler,  SEG_BIOS_F800   ; INT 1Bh: Disk BIOS
        dw      int1c_handler,  SEG_BIOS_F800   ; INT 1Ch: RTC / Timer BIOS
        dw      int_dummy_iret, SEG_BIOS_F800   ; INT 1Dh: Reserved
        dw      0x0000,         SEG_BASIC       ; INT 1Eh: Boot fail / BASIC
        dw      int1f_handler,  SEG_BIOS_F800   ; INT 1Fh: 80286 Extended BIOS

; -----------------------------------------------------------------------------
; bios_init_work_area: Populate PC-9801 BIOS work area (0000:0400..05FF)
; -----------------------------------------------------------------------------
; Preserves ITF-populated fields (0401h MEMB_EXPMMSZ, 0480h CPU bit, 0501h
; clock/CPU/base-mem flags) while initializing BIOS runtime fields.
; -----------------------------------------------------------------------------
bios_init_work_area:
        push    ax
        push    bx
        push    cx
        push    di
        push    es

        xor     ax, ax
        mov     ds, ax
        mov     es, ax

        ; Clear expansion ROM & disk tables (04B0..04EF)
        mov     di, WA_DISK_EXT_SEG
        mov     cx, 0x20                ; 64 bytes (04B0..04EF)
        rep     stosw

        ; System type byte (0000:0480): preserve ITF CPU bit0, set VM/VX+1MB flags
        mov     al, [WA_SYS_TYPE]
        and     al, 0x01                ; bit 0: 0=V30, 1=286+
        or      al, 0x48                ; bit 6 (VM/VX) | bit 3 (1MB FDD I/F)
        mov     [WA_SYS_TYPE], al
        mov     byte [0x0493], 0xFF

        ; BIOS_FLAG0 (0000:0500): standard initialized BIOS flag (0x03)
        mov     byte [WA_BIOS_FLAG0], 0x03

        ; BIOS_FLAG1 (0000:0501): if zero (e.g. entered without ITF), derive from HW
        cmp     byte [WA_BIOS_FLAG1], 0x00
        jne     .flag1_ok
        mov     bl, 0x20
        in      al, 0x42
        test    al, 0x20
        jz      .no_8mhz
        or      bl, 0x80
.no_8mhz:
        test    al, 0x02
        jz      .no_v30
        or      bl, 0x40
.no_v30:
        push    es
        mov     ax, SEG_TVRAM
        mov     es, ax
        mov     al, [es:0x3FEA]         ; SW3 base memory size
        pop     es
        and     al, 0x07
        or      bl, al
        mov     [WA_BIOS_FLAG1], bl
.flag1_ok:

        ; Keyboard ring buffer (0000:0502..0521) & pointers
        mov     di, WA_KB_BUF
        xor     ax, ax
        mov     cx, 16                  ; 32 bytes
        rep     stosw
        mov     word [WA_KB_HEAD], WA_KB_BUF
        mov     word [WA_KB_TAIL], WA_KB_BUF
        mov     byte [WA_KB_COUNT], 0x00
        mov     di, WA_KB_BITMAP
        mov     cx, 8                   ; 16 bytes (052A..0539)
        rep     stosw
        mov     byte [WA_KB_SHIFT], 0x00
        mov     byte [0x053B], 0x0F
        mov     byte [0x053C], 0x84

        ; Default CRT / Display state bytes (0000:054C = PRXCRT, 054D = PRXDUPD)
        ;   PRXCRT (054Ch):
        ;     bit 7: 0=25 lines, 1=20 lines (from SW1 bit 0 / GDC)
        ;     bit 6: 1=24 kHz high-res CRT (port 0x33 bit 3), 0=15 kHz
        ;     bit 5: 0=color, 1=mono
        ;     bit 3: 1=80 cols (0=40 cols)
        ;     bit 2: 1=graphic/attr normal
        ;     bit 1: 1=text display ON
        ;     bit 0: 1=KAC/CRT active
        mov     bl, 0x0F
        in      al, 0x33
        test    al, 0x08                ; 24 kHz mode?
        jz      .crt_15k
        or      bl, 0x40
.crt_15k:
        mov     [WA_PRXCRT], bl
        mov     byte [WA_PRXDUPD], 0x10

        ; Disk & timer/cursor work area defaults
        mov     word [WA_DISK_EQUIP], 0x0000
        mov     byte [WA_DISK_INTL], 0x00
        mov     byte [WA_DISK_SASI_INT], 0x00
        mov     byte [WA_DISK_BOOT], 0x00
        mov     word [WA_TIMER_CNT], 0x0000
        mov     word [WA_TIMER_RELOAD], 0x0000
        mov     byte [WA_CSR_DISP], 0x00
        mov     byte [WA_CSR_BLINK], 0x00
        mov     byte [WA_CSR_SHAPE], 0x00
        mov     al, 15
        test    byte [WA_PRXCRT], 0x40
        jnz     .csr_lr_ok
        mov     al, 7
.csr_lr_ok:
        mov     [WA_CSR_LR], al

        ; Standard ROM table far pointers in BIOS work area
        mov     word [WA_KEY_TBL_PTR + 0], OFF_KEY_TABLE
        mov     word [WA_KEY_TBL_PTR + 2], SEG_BIOS_FD80
        mov     word [WA_F2DD_PTR + 0], OFF_F2DD_TABLE
        mov     word [WA_F2DD_PTR + 2], SEG_BIOS_FD80
        mov     word [WA_F2HD_PTR + 0], OFF_F2HD_TABLE
        mov     word [WA_F2HD_PTR + 2], SEG_BIOS_FD80

        pop     es
        pop     di
        pop     cx
        pop     bx
        pop     ax
        ret

; -----------------------------------------------------------------------------
; bios_init_pic_masks: Enable Keyboard (IRQ1), Slave Cascade (IRQ7),
;                      1MB FDC (IRQ11), and 640KB FDC (IRQ10)
; -----------------------------------------------------------------------------
bios_init_pic_masks:
        push    ax
        ; Master PIC IMR (port 0x02): unmask IRQ1 (bit1) and IRQ7 (bit7) => 0x7D -> 0x3D?
        ;   bit7=0 (IRQ7 slave), bit6=0? Wait: 0x3D = 0011_1101b (unmasks IRQ1, IRQ6, IRQ7)
        ;   Actually bit6 is IRQ6 (INT2) and bit7 is IRQ7 (Slave cascade).
        ;   Unmask IRQ1 (bit1) & IRQ7 (bit7): ~(0x02 | 0x80) = 0x7D.
        mov     al, 0x7D
        out     0x02, al
        out     0x5F, al

        ; Slave PIC IMR (port 0x0A): unmask IRQ11 (1MB FDC, bit3) & IRQ10 (640KB FDC, bit2)
        ;   ~(0x08 | 0x04) = 0xF3. (SASI IRQ9 bit1 will be unmasked by ext_rom_scan if present.)
        mov     al, 0xF3
        out     0x0A, al
        out     0x5F, al
        pop     ax
        ret
