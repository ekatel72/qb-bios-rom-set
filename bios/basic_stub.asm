; =============================================================================
; QB-BIOS System ROM - BASIC Area Substitute (bios/basic_stub.asm)
; =============================================================================
; Mapped at 0xE8000-0xF7FFF (64 KB, CS = 0xE800).
;
; Clean-room layout:
;   E800:0000  INT 1Eh entry (invoked when no bootable disk is found)
;   E800:0200  Clean-room QB-BIOS ROM SET identification header
;   E800:0DD8  55-byte copyright placeholder matching the exact length of the
;              historical 55-byte banner slot, plus CR/LF/NUL.
;   F000:0000..0FFF (E800:8000..8FFF): 4 KB clean-room deterministic xorshift32
;              PRNG data table (non-executable data). Some PC-98 games (e.g.
;              Jushin Logus) read raw bytes from F000:0000..0FFF as an entropy
;              source for BEEP noise / RNG; 0xFF-only padding would make PIT
;              frequency modulation stall at DC. Because this is pure data,
;              external patches overwriting F000:0000 still never collide with
;              executable BIOS code.
;   Remaining bytes (including F400:0000 and F520:018E) are 0xFF-padded so no
;   QB-BIOS code or data collides with those offsets.
; =============================================================================

basic_area_start:

; -----------------------------------------------------------------------------
; E800:0000 (INT 1Eh): Boot Failure / No System Disk Handler
; -----------------------------------------------------------------------------
int1e_no_boot_disk:
        cli
        cld

        ; Ensure text display is visible via Master GDC START command
        mov     al, 0x0D
        out     0x62, al

        ; Clear text character plane (A000:0000..1FFF) to spaces
        mov     ax, SEG_TVRAM
        mov     es, ax
        xor     di, di
        mov     ax, 0x0020
        mov     cx, 0x1000
        rep     stosw

        ; Clear text attributes (A000:2000..3FDF) to white (0xE1),
        ; stopping before Memory Switch area A3FE0-A3FFF!
        mov     di, 0x2000
        mov     ax, 0x00E1
        mov     cx, 0x0FF0
        rep     stosw

        ; Display boot-failure banner at row 2, col 2
        mov     di, (2 * 80 + 2) * 2
        mov     si, str_boot_fail_title
        call    basic_tvram_puts

        mov     di, (4 * 80 + 2) * 2
        mov     si, str_boot_fail_line1
        call    basic_tvram_puts

        mov     di, (5 * 80 + 2) * 2
        mov     si, str_boot_fail_line2
        call    basic_tvram_puts

        ; Halt cleanly with interrupts enabled (user may reset after inserting disk)
        sti
.halt_loop:
        hlt
        jmp     short .halt_loop

; Helper: write NUL-terminated ASCII string at CS:SI into TVRAM at ES:DI
basic_tvram_puts:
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

str_boot_fail_title:
        db      "QB-BIOS ROM SET - No Bootable Disk", 0
str_boot_fail_line1:
        db      "No bootable FDD or SASI HDD was found.", 0
str_boot_fail_line2:
        db      "Please insert a system disk and reset the machine.", 0

; -----------------------------------------------------------------------------
; Pad to E800:0200: Clean-room identification header
; -----------------------------------------------------------------------------
%if ($ - $$) > OFF_BASIC_ID
        %error "basic_stub.asm INT 1Eh handler exceeded 0x0200 bytes!"
%endif
        times   (OFF_BASIC_ID - ($ - $$)) db 0xFF

basic_area_id:
        db      "QB-BIOS ROM SET", 0

; -----------------------------------------------------------------------------
; Pad to E800:0DD8: 55-byte Copyright Placeholder (+ CR LF NUL)
; -----------------------------------------------------------------------------
%if ($ - $$) > OFF_COPYRIGHT_PLACEHOLDER
        %error "basic_stub.asm header exceeded OFF_COPYRIGHT_PLACEHOLDER (0x0DD8)!"
%endif
        times   (OFF_COPYRIGHT_PLACEHOLDER - ($ - $$)) db 0xFF

copyright_placeholder:
        ; Exact 55-character placeholder string (matching the 55-byte slot),
        ; followed by CR, LF, NUL. No third-party copyright text is embedded.
        db      "<-- Copyright is here -------------------------------->", 0x0D, 0x0A, 0x00
copyright_placeholder_end:

%if (copyright_placeholder_end - copyright_placeholder) != 58
        %error "copyright_placeholder length mismatch: expected 55 chars + CR/LF/NUL (58 bytes)"
%endif

; -----------------------------------------------------------------------------
; Pad to E800:8000 (F000:0000, physical 0xF0000) with 0xFF
; -----------------------------------------------------------------------------
%if ($ - $$) > OFF_F000_NOISE_TABLE
        %error "basic_stub.asm exceeded OFF_F000_NOISE_TABLE (0x8000)!"
%endif
        times   (OFF_F000_NOISE_TABLE - ($ - $$)) db 0xFF

; -----------------------------------------------------------------------------
; F000:0000..0FFF (4 KB): Clean-room deterministic xorshift32 PRNG data table
; -----------------------------------------------------------------------------
; Pure non-executable entropy table (seed 0x51423938 = "QB98") providing
; well-distributed 0x00..0xFF bytes for legacy software that samples ROM bytes
; at F000:0000..0FFF as a pseudo-random / noise generator.
; -----------------------------------------------------------------------------
f000_noise_table:
%assign _prng 0x51423938
%rep F000_NOISE_TABLE_SIZE
        %assign _prng (_prng ^ ((_prng << 13) & 0xFFFFFFFF))
        %assign _prng (_prng ^ (_prng >> 17))
        %assign _prng (_prng ^ ((_prng << 5) & 0xFFFFFFFF))
        db      (_prng & 0xFF)
%endrep
f000_noise_table_end:

%if (f000_noise_table_end - f000_noise_table) != F000_NOISE_TABLE_SIZE
        %error "f000_noise_table size mismatch: expected 0x1000 (4096) bytes"
%endif

; -----------------------------------------------------------------------------
; Pad remainder of 64 KB BASIC area (0xF1000-0xF7FFF) with 0xFF
; Keeps F400:0000 (+0xC000) and F520:018E (+0xD38E) unused.
; -----------------------------------------------------------------------------
%if ($ - $$) > BASIC_AREA_SIZE
        %error "basic_area exceeded 0x10000 (64 KB)!"
%endif
        times   (BASIC_AREA_SIZE - ($ - $$)) db 0xFF
