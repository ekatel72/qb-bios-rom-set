; =============================================================================
; QB-BIOS System ROM - Minimal Safe INT Stubs (bios/int_stubs.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800).
;
; Phase 4 placeholders for INT 18h / 19h / 1Ah / 1Ch / 1Fh that preserve all
; caller registers and return safely. Full hardware implementations are added
; in Phase 5 (`int18_crt_kbd.asm`, `int19_rs232.asm`, `int1a_prt_cmt.asm`,
; `int1c_rtc_timer.asm`, `int1f_ext.asm`).
; =============================================================================

; INT 18h: CRT / Keyboard BIOS (Phase 5 Step 5-2)
int18_handler:
        cmp     ah, 0x01                ; Key buffer sense -> report empty (BH=0)
        jne     .check_shift
        xor     bh, bh
        iret
.check_shift:
        cmp     ah, 0x02                ; Shift status -> report 0
        jne     .ret
        xor     al, al
.ret:
        iret

; INT 19h: RS-232C BIOS (Phase 5 Step 5-4)
int19_handler:
        xor     ah, ah
        iret

; INT 1Ah: Printer / CMT BIOS (Phase 5 Step 5-4)
int1a_handler:
        mov     ah, 0x01                ; Printer ready stub
        iret

; INT 1Ch: Calendar RTC / Interval Timer BIOS (Phase 5 Step 5-3)
int1c_handler:
        iret

; INT 1Fh: 80286 Extended BIOS (Phase 5 Step 5-4)
; Unimplemented functions safely return CF=1 on stack FLAGS.
int1f_handler:
        push    bp
        mov     bp, sp
        or      word [bp + 6], 0x0001   ; Set caller CF = 1
        pop     bp
        iret
