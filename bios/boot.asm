; =============================================================================
; QB-BIOS System ROM - Bootstrap Loader (bios/boot.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800).
;
; Probes bootable media according to PC-9801 Memory Switch SW5 (A3FF2) priority,
; loads the Initial Program Loader (IPL) to 1FC0:0000, records the boot device
; code at 0000:0584 (`MEMB_DISK_BOOT`), and transfers control to `1FC0:0000`.
;
; Boot order (standard SW5):
;   1. 1 MB FDD drives 0..1 (DA/UA 0x90, 0x91):
;        - Try 2HD 1024-byte sector (N=3, C=0, H=0, R=1, BX=0400h)
;        - Fallback to 512-byte sector (N=2, C=0, H=0, R=1, BX=0400h -> 1.44 MB / 2HC)
;   2. 640 KB FDD drives 0..1 (DA/UA 0x70, 0x71):
;        - Try 2DD 512-byte sector (N=2, C=0, H=0, R=1, BX=0400h)
;   3. C-Bus Expansion ROMs registered in 0000:04D0..04DF (e.g. SASI HDD at D000h):
;        - Invoke `CALL FAR seg:0015` with AL=0x0A (HDD0), then AL=0x0B (HDD1)
;        - SASI BIOS loads IPL to 1FC0:0000, sets 0000:0584 = 0x80/0x81, and jumps.
;   4. If no bootable media is found -> `INT 1Eh` (clean boot failure screen).
;
; Note: If SW5 (A3FF2) explicitly selects HDD-first boot (e.g. SW5 & 0xF0 == 0x20),
; SASI HDD is probed before FDD.
; =============================================================================

bios_bootstrap:
        cli
        cld
        xor     ax, ax
        mov     ds, ax
        mov     es, ax
        sti                             ; Enable IRQs for FDC/SASI INT 1Bh

        ; Read Memory Switch SW5 (A3FF2) to check for HDD-first boot priority
        push    es
        mov     ax, SEG_TVRAM
        mov     es, ax
        mov     al, [es:0x3FF2]         ; SW5 (memsw[4])
        pop     es

        ; Check if SW5 requests HDD-first (bits 7..4 == 0x20 / 0x30)
        and     al, 0xF0
        cmp     al, 0x20
        je      .order_hdd_first
        cmp     al, 0x30
        je      .order_hdd_first

        ; --- Standard Order: 1 MB FDD -> 640 KB FDD -> Expansion ROM (SASI HDD) ---
.order_fdd_first:
        call    boot_try_1mb_fdds
        call    boot_try_640k_fdds
        call    boot_try_ext_roms
        jmp     short .boot_failed

        ; --- HDD-First Order: Expansion ROM (SASI HDD) -> 1 MB FDD -> 640 KB FDD ---
.order_hdd_first:
        call    boot_try_ext_roms
        call    boot_try_1mb_fdds
        call    boot_try_640k_fdds

.boot_failed:
        ; No bootable media found: invoke INT 1Eh (E800:0000)
        int     0x1E
.hang:
        sti
        hlt
        jmp     short .hang

; -----------------------------------------------------------------------------
; boot_try_1mb_fdds: Probe 1 MB FDD 0 (0x90) and 1 (0x91)
; Jumps directly to 1FC0:0000 on success; returns if neither boots.
; -----------------------------------------------------------------------------
boot_try_1mb_fdds:
        mov     al, 0x90
        call    boot_try_fdd_1mb_unit
        mov     al, 0x91
        call    boot_try_fdd_1mb_unit
        ret

boot_try_fdd_1mb_unit:
        push    ax                      ; Save DA/UA (0x90 / 0x91)

        ; 1. Sense drive status (AH=04h) — skip immediately if no media inserted
        mov     ah, 0x04
        int     0x1B
        jc      .fail

        ; 2. Recalibrate drive (AH=07h)
        pop     ax
        push    ax
        mov     ah, 0x07
        int     0x1B
        jc      .fail

        ; 3. Try PC-98 2HD 1024-byte IPL read (N=3, C=0, H=0, R=1, BX=0400h -> 1FC0:0000)
        pop     ax
        push    ax
        mov     ah, 0xD6                ; Seek (80h) | MFM (40h) | Retry (10h) | Read (06h)
        mov     bx, 0x0400              ; 1024 bytes
        mov     cx, 0x0300              ; CH=3 (1024B/sec), CL=0 (cyl 0)
        mov     dx, 0x0001              ; DH=0 (head 0), DL=1 (sector 1)
        mov     si, SEG_IPL
        mov     es, si
        xor     bp, bp
        int     0x1B
        jnc     .loaded

        ; 4. Fallback: Try 1.44 MB / 512-byte sector IPL read (N=2, 2 sectors = 1024B)
        pop     ax
        push    ax
        mov     ah, 0xD6
        mov     bx, 0x0400              ; 1024 bytes (2 x 512B sectors)
        mov     cx, 0x0200              ; CH=2 (512B/sec), CL=0 (cyl 0)
        mov     dx, 0x0001              ; DH=0 (head 0), DL=1 (sector 1)
        mov     si, SEG_IPL
        mov     es, si
        xor     bp, bp
        int     0x1B
        jc      .fail

.loaded:
        pop     ax                      ; AL = boot device code (0x90 / 0x91)
        jmp     boot_jump_to_ipl

.fail:
        pop     ax
        ret

; -----------------------------------------------------------------------------
; boot_try_640k_fdds: Probe 640 KB FDD 0 (0x70) and 1 (0x71)
; -----------------------------------------------------------------------------
boot_try_640k_fdds:
        mov     al, 0x70
        call    boot_try_fdd_640k_unit
        mov     al, 0x71
        call    boot_try_fdd_640k_unit
        ret

boot_try_fdd_640k_unit:
        push    ax

        mov     ah, 0x04                ; Sense
        int     0x1B
        jc      .fail

        pop     ax
        push    ax
        mov     ah, 0x07                ; Recalibrate
        int     0x1B
        jc      .fail

        pop     ax
        push    ax
        mov     ah, 0xD6                ; Seek | MFM | Read
        mov     bx, 0x0400              ; 1024 bytes (2 x 512B sectors)
        mov     cx, 0x0200              ; CH=2 (512B/sec), CL=0 (cyl 0)
        mov     dx, 0x0001              ; DH=0 (head 0), DL=1 (sector 1)
        mov     si, SEG_IPL
        mov     es, si
        xor     bp, bp
        int     0x1B
        jc      .fail

        pop     ax
        jmp     boot_jump_to_ipl

.fail:
        pop     ax
        ret

; -----------------------------------------------------------------------------
; boot_jump_to_ipl: Finalize BIOS state and transfer control to 1FC0:0000
; Input : AL = boot device code (0x90, 0x91, 0x70, 0x71, ...)
;         CH = sector size code N (3 or 2), BX = bytes read (0x0400)
; -----------------------------------------------------------------------------
boot_jump_to_ipl:
        xor     ah, ah
        xor     dx, dx
        mov     ds, dx
        mov     [WA_DISK_BOOT], al      ; Record boot device in 0000:0584

        ; Canonical PC-9801 IPL entry register state
        mov     dx, SEG_IPL
        mov     es, dx
        mov     si, dx                  ; SI = 1FC0h
        mov     di, WA_DISK_EQUIP       ; DI = 055Ch
        xor     bp, bp
        mov     dx, 0x0001              ; DH=0, DL=1
        sti
        jmp     SEG_IPL:0x0000

; -----------------------------------------------------------------------------
; boot_try_ext_roms: Invoke +0015h boot entry of registered expansion ROMs
; -----------------------------------------------------------------------------
; Standard PC-9801 boot codes passed in AL to `CALL FAR seg:0015`:
;   0x0A = SASI HDD unit 0 (loads IPL, sets 0000:0584=0x80, calls 1FC0:0000)
;   0x0B = SASI HDD unit 1 (loads IPL, sets 0000:0584=0x81, calls 1FC0:0000)
; -----------------------------------------------------------------------------
boot_try_ext_roms:
        push    ax
        push    bx
        push    cx
        push    si
        push    ds

        xor     ax, ax
        mov     ds, ax
        xor     si, si                  ; Slot 0..15 (D000h..DF00h)

.slot_loop:
        cmp     byte [WA_EXT_ROM_ID + si], 0x00
        je      .next_slot

        ; Compute segment = 0xD000 + (SI << 8)
        mov     bx, si
        xchg    bl, bh
        add     bx, 0xD000

        ; Try boot code 0x0A (HDD0), then 0x0B (HDD1)
        mov     cl, 0x0A
.unit_loop:
        push    bx
        push    cx
        push    si
        xor     ax, ax
        mov     ds, ax
        mov     word [WA_EXT_JMP_OFF], 0x0015
        mov     [WA_EXT_JMP_SEG], bx
        mov     al, cl
        sti
        call    far [WA_EXT_JMP_OFF]
        pop     si
        pop     cx
        pop     bx

        inc     cl
        cmp     cl, 0x0C
        jb      .unit_loop

.next_slot:
        inc     si
        cmp     si, 16
        jb      .slot_loop

        pop     ds
        pop     si
        pop     cx
        pop     bx
        pop     ax
        ret
