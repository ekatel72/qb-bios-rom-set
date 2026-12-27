; =============================================================================
; QB-BIOS System ROM - Disk BIOS (INT 1Bh) & FDC Driver (bios/int1b_disk.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800).
;
; Responsibilities (Phase 4 core + foundation for Phase 5 Step 5-1):
;   1. `fdc_init_and_detect` (FAR):
;      Hardware reset & Specify for 1 MB FDC (0x90/92/94) and 640 KB FDC
;      (0xC8/CA/CC), populating `MEMB_DISK_EQUIP` (0000:055C).
;   2. `int1b_handler`:
;      - Canonical 9-word register save stack frame (`DS,SI,DI,ES,BP,DX,CX,BX,AX`)
;        matching PC-9801 expansion ROM ABI.
;      - Delegates devices with `0000:04B0[AL >> 4] != 0` via `JMP FAR seg:0018`
;        (enabling QuteBee-Debug built-in SASI BIOS ROM at D000:0000).
;      - Built-in uPD765A + 8237A DMA ch2/ch3 FDD support for:
;          AH & 0x0F == 0x01 (Verify)
;          AH & 0x0F == 0x03 (Initialize)
;          AH & 0x0F == 0x04 (Sense)
;          AH & 0x0F == 0x05 (Write Data)
;          AH & 0x0F == 0x06 (Read Data)
;          AH & 0x0F == 0x07 (Recalibrate)
;          AH & 0x0F == 0x0A (Read ID)
; =============================================================================

; Stack frame layout in `int1b_handler` when BP = SP (after 9 pushes):
;   [bp +  0] = AX  (AL = DA/UA, AH = Command)
;   [bp +  2] = BX  (Transfer byte length)
;   [bp +  4] = CX  (CL = Cylinder, CH = Sector size code N)
;   [bp +  6] = DX  (DL = Sector R, DH = Head H)
;   [bp +  8] = caller BP (Buffer offset)
;   [bp + 10] = caller ES (Buffer segment)
;   [bp + 12] = caller DI
;   [bp + 14] = caller SI
;   [bp + 16] = caller DS
;   [bp + 18] = return IP
;   [bp + 20] = return CS
;   [bp + 22] = return FLAGS (CF is bit 0)

I1B_AX                  equ     0
I1B_BX                  equ     2
I1B_CX                  equ     4
I1B_DX                  equ     6
I1B_BP                  equ     8
I1B_ES                  equ     10
I1B_DI                  equ     12
I1B_SI                  equ     14
I1B_DS                  equ     16
I1B_FLAGS               equ     22

; Internal FDC context struct on stack (allocated below BP when executing FDD cmd)
; We keep controller parameters in registers or a compact 8-byte scratch frame:
;   [bp - 2] = MSR port   (0x0090 or 0x00C8)
;   [bp - 4] = Ctrl port  (0x0094 or 0x00CC)
;   [bp - 6] = low byte: DMA ch (2 or 3), high byte: INTL bit (0x08 or 0x04)
;   [bp - 8] = low byte: unit (0..3),     high byte: port 0xBE value (0x03 or 0x02)

FDC_MSR                 equ     -2
FDC_CTRL                equ     -4
FDC_DMA_CH              equ     -6
FDC_INT_BIT             equ     -5
FDC_UNIT                equ     -8
FDC_MODE_BE             equ     -7

; -----------------------------------------------------------------------------
; fdc_init_and_detect (FAR): Reset 1 MB & 640 KB FDCs and set MEMB_DISK_EQUIP
; -----------------------------------------------------------------------------
fdc_init_and_detect:
        push    ax
        push    bx
        push    cx
        push    dx
        push    ds

        xor     ax, ax
        mov     ds, ax

        ; Initialize 1 MB FDC (port 0xBE = 0x03, MSR=0x90, Data=0x92, Ctrl=0x94)
        mov     al, 0x03
        out     0xBE, al
        out     0x5F, al
        mov     dx, 0x0090
        mov     bx, 0x0094
        call    fdc_hw_reset_and_specify

        ; Initialize 640 KB FDC (port 0xBE = 0x02, MSR=0xC8, Data=0xCA, Ctrl=0xCC)
        mov     al, 0x02
        out     0xBE, al
        out     0x5F, al
        mov     dx, 0x00C8
        mov     bx, 0x00CC
        call    fdc_hw_reset_and_specify

        ; Restore 1 MB mode as default
        mov     al, 0x03
        out     0xBE, al
        out     0x5F, al

        ; Mark standard dual 1 MB FDD drives present in MEMB_DISK_EQUIP (0000:055C)
        ; (bits 0..1 = 1 MB FDD 0 & 1; SASI bits in 055Dh are set by SASI ROM init)
        mov     word [WA_DISK_EQUIP], 0x0003
        mov     byte [WA_DISK_INTL], 0x00

        pop     ds
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        retf

; Helper: Hardware reset + 4x Sense Interrupt Status + Specify (DMA mode)
; Input : DX = MSR port (0x90 or 0xC8), BX = Ctrl port (0x94 or 0xCC)
fdc_hw_reset_and_specify:
        push    ax
        push    cx

        ; Assert RST | FRY | MTON (0xC8), wait briefly, then release RST (0x48)
        xchg    dx, bx                  ; DX = Ctrl port
        mov     al, 0xC8
        out     dx, al
        mov     cx, 32
.rst_delay:
        out     0x5F, al
        loop    .rst_delay
        mov     al, 0x48
        out     dx, al
        mov     cx, 32
.rel_delay:
        out     0x5F, al
        loop    .rel_delay
        xchg    dx, bx                  ; DX = MSR port

        ; Drain up to 4 reset interrupts via Sense Interrupt Status (0x08)
        mov     cx, 4
.drain_loop:
        push    cx
        call    irq_fdc_sense_int
        pop     cx
        loop    .drain_loop

        ; Send uPD765A Specify (0x03, SRT/HUT=0xCF, HLT/ND=0x02 -> DMA mode)
        mov     al, 0x03
        call    fdc_write_byte
        jc      .done
        mov     al, 0xCF
        call    fdc_write_byte
        jc      .done
        mov     al, 0x02
        call    fdc_write_byte
.done:
        pop     cx
        pop     ax
        ret

; -----------------------------------------------------------------------------
; INT 1Bh Entry Point (Disk BIOS)
; -----------------------------------------------------------------------------
int1b_handler:
        ; Save caller registers in exact PC-9801 expansion ROM ABI order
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

        ; Check expansion ROM dispatch table: seg_hi = [0000:04B0 + (AL >> 4)]
        xor     bx, bx
        mov     ds, bx
        mov     bl, al
        mov     cl, 4
        shr     bl, cl                  ; BX = AL >> 4 (0..15)
        mov     bh, [WA_DISK_EXT_SEG + bx]
        or      bh, bh
        jz      .builtin_fdd

        ; --- Delegate to C-Bus Expansion ROM at (BH << 8):0018 ---
        ; PC-9801 expansion ROM INT 1Bh ABI requires:
        ;   - 9-word register frame on stack (`AX..DS` at SS:SP)
        ;   - BP == SP pointing to the saved register frame (expansion ROMs and
        ;     SASI HLE read/write caller AX/BX/CX/DX/BP/ES/FLAGS via [SS:BP+...])
        ;   - Expansion ROM exits via `pop ax..pop ds; iret`.
        mov     word [WA_EXT_JMP_OFF], 0x0018
        xor     bl, bl                  ; BX = seg (e.g. 0xD000)
        mov     [WA_EXT_JMP_SEG], bx
        mov     bp, sp
        mov     ax, [bp + I1B_AX]
        mov     bx, [bp + I1B_BX]
        mov     cx, [bp + I1B_CX]
        jmp     far [WA_EXT_JMP_OFF]

; -----------------------------------------------------------------------------
; Built-in FDD INT 1Bh Dispatcher
; -----------------------------------------------------------------------------
.builtin_fdd:
        mov     bp, sp
        sub     sp, 8                   ; Reserve FDC context scratch [bp-8..bp-1]

        ; Decode DA/UA (AL) -> 1 MB FDC vs 640 KB FDC
        mov     al, [bp + I1B_AX]
        mov     ah, al
        and     al, 0x03                ; Unit 0..3
        mov     [bp + FDC_UNIT], al
        and     ah, 0xF0

        cmp     ah, 0x90                ; 1 MB 2HD
        je      .sel_1mb
        cmp     ah, 0x10                ; 1 MB 2HD (alt)
        je      .sel_1mb
        cmp     ah, 0x30                ; 1.44 MB (1 MB FDC)
        je      .sel_1mb
        cmp     ah, 0xB0                ; 1.44 MB (alt)
        je      .sel_1mb

        cmp     ah, 0x70                ; 640 KB 2DD
        je      .sel_640k
        cmp     ah, 0x50                ; 640 KB 2DD (alt)
        je      .sel_640k
        cmp     ah, 0xF0                ; 640 KB 2DD (alt)
        je      .sel_640k

        ; Unrecognized / unattached device
        mov     ah, 0x40                ; Equipment check
        jmp     int1b_ret_err

.sel_1mb:
        mov     word [bp + FDC_MSR], 0x0090
        mov     word [bp + FDC_CTRL], 0x0094
        mov     byte [bp + FDC_DMA_CH], 2
        mov     byte [bp + FDC_INT_BIT], 0x08
        mov     byte [bp + FDC_MODE_BE], 0x03
        jmp     short .dispatch_cmd

.sel_640k:
        mov     word [bp + FDC_MSR], 0x00C8
        mov     word [bp + FDC_CTRL], 0x00CC
        mov     byte [bp + FDC_DMA_CH], 3
        mov     byte [bp + FDC_INT_BIT], 0x04
        mov     byte [bp + FDC_MODE_BE], 0x02

.dispatch_cmd:
        ; Select active FDC bank on port 0xBE
        mov     al, [bp + FDC_MODE_BE]
        out     0xBE, al
        out     0x5F, al

        ; Extract command low nibble (AH & 0x0F)
        mov     al, [bp + I1B_AX + 1]
        and     al, 0x0F

        cmp     al, 0x03                ; Initialize
        je      int1b_cmd_init
        cmp     al, 0x04                ; Sense
        je      int1b_cmd_sense
        cmp     al, 0x07                ; Recalibrate
        je      int1b_cmd_recal
        cmp     al, 0x06                ; Read Data
        je      int1b_cmd_read
        cmp     al, 0x05                ; Write Data
        je      int1b_cmd_write
        cmp     al, 0x01                ; Verify
        je      int1b_cmd_verify
        cmp     al, 0x0A                ; Read ID
        je      int1b_cmd_read_id

        ; Unsupported command -> safe error return
        mov     ah, 0x40
        jmp     int1b_ret_err

; -----------------------------------------------------------------------------
; AH & 0Fh == 03h: Initialize FDC
; -----------------------------------------------------------------------------
int1b_cmd_init:
        mov     dx, [bp + FDC_MSR]
        mov     bx, [bp + FDC_CTRL]
        call    fdc_hw_reset_and_specify
        xor     ah, ah
        jmp     int1b_ret_ok

; -----------------------------------------------------------------------------
; AH & 0Fh == 04h: Sense Drive Status
; -----------------------------------------------------------------------------
int1b_cmd_sense:
        ; Turn motor ON briefly before sensing drive status
        mov     dx, [bp + FDC_CTRL]
        mov     al, 0x08                ; MTON
        out     dx, al
        out     0x5F, al

        mov     dx, [bp + FDC_MSR]
        mov     al, 0x04                ; uPD765A Sense Drive Status
        call    fdc_write_byte
        jc      .not_ready
        mov     al, [bp + FDC_UNIT]
        call    fdc_write_byte
        jc      .not_ready
        call    fdc_read_byte           ; AL = ST3
        jc      .not_ready

        ; ST3 bit 5 (0x20) = Ready
        test    al, 0x20
        jz      .not_ready

        ; Build PC-98 Sense status in AH:
        ;   bit 4 (0x10): Write Protect (from ST3 bit 6 = 0x40)
        ;   bit 0 (0x01): Double-sided / 2HD present
        mov     ah, 0x01
        test    al, 0x40
        jz      .sense_ok
        or      ah, 0x10
.sense_ok:
        jmp     int1b_ret_ok

.not_ready:
        mov     ah, 0x60                ; Not Ready
        jmp     int1b_ret_err

; -----------------------------------------------------------------------------
; AH & 0Fh == 07h: Recalibrate Drive (seek to cylinder 0)
; -----------------------------------------------------------------------------
int1b_cmd_recal:
        call    fdc_do_recalibrate
        jc      int1b_ret_err
        xor     ah, ah
        jmp     int1b_ret_ok

; -----------------------------------------------------------------------------
; AH & 0Fh == 06h (Read) / 05h (Write) / 01h (Verify)
; -----------------------------------------------------------------------------
int1b_cmd_read:
        mov     bl, 0x44                ; 8237A DMA: Single, Inc, Write-to-RAM (FDC->RAM)
        mov     bh, 0x06                ; uPD765A Read Data base opcode
        jmp     short int1b_do_rwv

int1b_cmd_write:
        mov     bl, 0x48                ; 8237A DMA: Single, Inc, Read-from-RAM (RAM->FDC)
        mov     bh, 0x05                ; uPD765A Write Data base opcode
        jmp     short int1b_do_rwv

int1b_cmd_verify:
        mov     bl, 0x40                ; 8237A DMA: Single, Inc, Verify
        mov     bh, 0x06                ; uPD765A Read Data base opcode

int1b_do_rwv:
        ; Save DMA mode (BL) and FDC base cmd (BH) across seek
        push    bx

        ; Verify drive is ready before DMA transfer
        mov     dx, [bp + FDC_CTRL]
        mov     al, 0x08                ; MTON
        out     dx, al
        out     0x5F, al

        mov     dx, [bp + FDC_MSR]
        mov     al, 0x04                ; Sense Drive Status
        call    fdc_write_byte
        jc      .rwv_not_ready
        mov     al, [bp + FDC_UNIT]
        call    fdc_write_byte
        jc      .rwv_not_ready
        call    fdc_read_byte
        jc      .rwv_not_ready
        test    al, 0x20                ; Ready?
        jz      .rwv_not_ready

        ; Perform Seek / Recalibrate if requested (AH bit 7) or always for safety
        mov     al, [bp + I1B_CX]       ; CL = target cylinder
        call    fdc_do_seek
        jc      .rwv_pop_err

        pop     bx                      ; BL = DMA mode, BH = FDC base opcode

        ; Check zero transfer length
        mov     cx, [bp + I1B_BX]
        or      cx, cx
        jnz     .len_ok
        xor     ah, ah
        jmp     int1b_ret_ok

.rwv_not_ready:
        pop     bx
        mov     ah, 0x60
        jmp     int1b_ret_err

.rwv_pop_err:
        pop     bx
        jmp     int1b_ret_err

.len_ok:
        ; Program 8237A DMA channel (ch2 for 1MB, ch3 for 640KB)
        ;   ES:BP(caller) -> 20-bit physical address = (ES << 4) + BP
        push    bx                      ; Preserve BL/BH
        mov     al, bl                  ; DMA mode base
        call    fdc_setup_dma
        pop     bx

        ; Enable DMA + Motor ON on FDC control port
        mov     dx, [bp + FDC_CTRL]
        mov     al, 0x18                ; DMAE (0x10) | MTON (0x08)
        out     dx, al
        out     0x5F, al

        ; Clear FDC interrupt flag before issuing command
        mov     al, [bp + FDC_INT_BIT]
        not     al
        and     [WA_DISK_INTL], al

        ; Build uPD765A command byte: base | MFM (bit6) | MT (bit5)
        mov     al, [bp + I1B_AX + 1]   ; Caller AH
        and     al, 0x60                ; Preserve MFM & MT flags
        or      al, bh                  ; Combine with Read (06h) / Write (05h)

        mov     dx, [bp + FDC_MSR]
        call    fdc_write_byte          ; Byte 0: Command
        jc      .rwv_dma_fail

        ; Byte 1: (Head << 2) | Unit
        mov     al, [bp + I1B_DX + 1]   ; DH = Head
        and     al, 0x01
        shl     al, 1
        shl     al, 1
        or      al, [bp + FDC_UNIT]
        call    fdc_write_byte
        jc      .rwv_dma_fail

        ; Byte 2: Cylinder C
        mov     al, [bp + I1B_CX]       ; CL
        call    fdc_write_byte
        jc      .rwv_dma_fail

        ; Byte 3: Head H
        mov     al, [bp + I1B_DX + 1]   ; DH
        and     al, 0x01
        call    fdc_write_byte
        jc      .rwv_dma_fail

        ; Byte 4: Sector R
        mov     al, [bp + I1B_DX]       ; DL
        call    fdc_write_byte
        jc      .rwv_dma_fail

        ; Byte 5: Sector Size Code N
        mov     al, [bp + I1B_CX + 1]   ; CH
        call    fdc_write_byte
        jc      .rwv_dma_fail

        ; Byte 6: EOT (End of Track based on N)
        mov     al, [bp + I1B_CX + 1]   ; CH = N
        call    fdc_get_eot_gpl         ; Returns AL = EOT, AH = GPL
        push    ax
        call    fdc_write_byte          ; Byte 6: EOT
        pop     ax
        jc      .rwv_dma_fail

        ; Byte 7: GPL (Gap 3 length)
        mov     al, ah
        call    fdc_write_byte
        jc      .rwv_dma_fail

        ; Byte 8: DTL (0x80 if N==0, else 0xFF)
        mov     al, 0xFF
        cmp     byte [bp + I1B_CX + 1], 0
        jne     .send_dtl
        mov     al, 0x80
.send_dtl:
        call    fdc_write_byte
        jc      .rwv_dma_fail

        ; Wait for FDC completion IRQ (INT 13h / INT 12h)
        call    fdc_wait_irq
        jc      .rwv_dma_timeout

        ; Read 7-byte result phase (ST0, ST1, ST2, C, H, R, N)
        call    fdc_read_result7
        jc      .rwv_dma_fail

        ; Mask DMA channel after transfer
        mov     al, [bp + FDC_DMA_CH]
        or      al, 0x04
        out     0x15, al

        ; Translate uPD765A ST0/ST1/ST2 to PC-98 INT 1Bh status
        call    fdc_eval_result7
        jc      int1b_ret_err
        xor     ah, ah
        jmp     int1b_ret_ok

.rwv_dma_timeout:
        mov     al, [bp + FDC_DMA_CH]
        or      al, 0x04
        out     0x15, al
        mov     ah, 0x60                ; Timeout / Not Ready
        jmp     int1b_ret_err

.rwv_dma_fail:
        mov     al, [bp + FDC_DMA_CH]
        or      al, 0x04
        out     0x15, al
        mov     ah, 0xA0                ; Equipment / FDC error
        jmp     int1b_ret_err

; -----------------------------------------------------------------------------
; AH & 0Fh == 0Ah: Read ID
; -----------------------------------------------------------------------------
int1b_cmd_read_id:
        mov     dx, [bp + FDC_CTRL]
        mov     al, 0x08                ; MTON
        out     dx, al
        out     0x5F, al

        ; Seek if AH bit 7 set
        test    byte [bp + I1B_AX + 1], 0x80
        jz      .no_seek
        mov     al, [bp + I1B_CX]
        call    fdc_do_seek
        jc      int1b_ret_err
.no_seek:
        mov     al, [bp + FDC_INT_BIT]
        not     al
        and     [WA_DISK_INTL], al

        mov     dx, [bp + FDC_MSR]
        mov     al, [bp + I1B_AX + 1]
        and     al, 0x40                ; MFM flag
        or      al, 0x0A                ; uPD765A Read ID
        call    fdc_write_byte
        jc      .rid_err

        mov     al, [bp + I1B_DX + 1]   ; Head
        and     al, 0x01
        shl     al, 1
        shl     al, 1
        or      al, [bp + FDC_UNIT]
        call    fdc_write_byte
        jc      .rid_err

        call    fdc_wait_irq
        jc      .rid_timeout

        call    fdc_read_result7
        jc      .rid_err

        call    fdc_eval_result7
        jc      int1b_ret_err

        ; Return detected C, H, R, N in caller CX & DX
        call    fdc_result_ptr          ; SI = result buffer in DS=0000
        mov     al, [si + 3]            ; C -> CL
        mov     [bp + I1B_CX], al
        mov     al, [si + 6]            ; N -> CH
        mov     [bp + I1B_CX + 1], al
        mov     al, [si + 5]            ; R -> DL
        mov     [bp + I1B_DX], al
        mov     al, [si + 4]            ; H -> DH
        mov     [bp + I1B_DX + 1], al

        xor     ah, ah
        jmp     int1b_ret_ok

.rid_timeout:
        mov     ah, 0x60
        jmp     int1b_ret_err
.rid_err:
        mov     ah, 0xA0
        jmp     int1b_ret_err

; -----------------------------------------------------------------------------
; Common INT 1Bh Return Paths (update caller AH & FLAGS.CF)
; -----------------------------------------------------------------------------
int1b_ret_ok:
        mov     [bp + I1B_AX + 1], ah
        and     word [bp + I1B_FLAGS], 0xFFFE ; CF = 0
        jmp     short int1b_ret_common

int1b_ret_err:
        mov     [bp + I1B_AX + 1], ah
        or      word [bp + I1B_FLAGS], 0x0001 ; CF = 1

int1b_ret_common:
        mov     sp, bp                  ; Release scratch frame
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
; Internal uPD765A & 8237A Helper Routines
; =============================================================================

; fdc_do_recalibrate: Issue Recalibrate (0x07, unit) and await IRQ
; Output: CF=0 on success, CF=1 & AH=error on failure
fdc_do_recalibrate:
        mov     dx, [bp + FDC_CTRL]
        mov     al, 0x08                ; MTON
        out     dx, al
        out     0x5F, al

        mov     al, [bp + FDC_INT_BIT]
        not     al
        and     [WA_DISK_INTL], al

        mov     dx, [bp + FDC_MSR]
        mov     al, 0x07                ; Recalibrate
        call    fdc_write_byte
        jc      .err
        mov     al, [bp + FDC_UNIT]
        call    fdc_write_byte
        jc      .err

        call    fdc_wait_irq
        jc      .timeout

        call    fdc_result_ptr
        mov     al, [si]                ; ST0 stored by IRQ handler
        test    al, 0xC0                ; Normal termination (00b)?
        jnz     .check_st0
        clc
        ret

.check_st0:
        test    al, 0x08
        jnz     .timeout
.err:
        mov     ah, 0xA0
        stc
        ret
.timeout:
        mov     ah, 0x60
        stc
        ret

; fdc_do_seek: Seek to cylinder AL (uses Recalibrate when AL==0)
fdc_do_seek:
        or      al, al
        jz      fdc_do_recalibrate

        push    ax                      ; Save target cylinder
        mov     al, [bp + FDC_INT_BIT]
        not     al
        and     [WA_DISK_INTL], al

        mov     dx, [bp + FDC_MSR]
        mov     al, 0x0F                ; Seek
        call    fdc_write_byte
        jc      .pop_err
        mov     al, [bp + FDC_UNIT]
        call    fdc_write_byte
        jc      .pop_err
        pop     ax                      ; AL = NCN (cylinder)
        call    fdc_write_byte
        jc      .err

        call    fdc_wait_irq
        jc      .timeout

        call    fdc_result_ptr
        mov     al, [si]                ; ST0 stored by IRQ handler
        test    al, 0xC0
        jnz     .check_st0
        clc
        ret

.pop_err:
        pop     ax
.err:
        mov     ah, 0xA0
        stc
        ret
.check_st0:
        test    al, 0x08
        jnz     .timeout
        mov     ah, 0xE0                ; Seek error
        stc
        ret
.timeout:
        mov     ah, 0x60
        stc
        ret

; fdc_setup_dma: Program 8237A DMAC ch2 (1MB) or ch3 (640KB)
; Input : AL = DMA mode base (0x44=Read, 0x48=Write, 0x40=Verify)
;         caller ES = [bp+I1B_ES], caller BP = [bp+I1B_BP], len = [bp+I1B_BX]
fdc_setup_dma:
        push    ax
        push    bx
        push    cx
        push    dx

        mov     bl, [bp + FDC_DMA_CH]   ; 2 or 3
        mov     bh, al                  ; DMA mode base

        ; Mask DMA channel while programming
        mov     al, bl
        or      al, 0x04
        out     0x15, al
        out     0x5F, al

        ; Clear byte pointer flip-flop
        xor     al, al
        out     0x19, al
        out     0x5F, al

        ; Set DMA mode register (mode_base | ch)
        mov     al, bh
        or      al, bl
        out     0x17, al
        out     0x5F, al

        ; Compute 20-bit physical address = (ES << 4) + BP
        ;   DX:AX => DL = page (bits 19..16), AX = low 16 bits
        mov     ax, [bp + I1B_ES]
        mov     cl, 4
        shl     ax, cl                  ; AX = ES << 4 (low 16)
        mov     dx, [bp + I1B_ES]
        shr     dx, cl
        shr     dx, cl
        shr     dx, cl                  ; DL = ES >> 12 (bits 19..16)
        add     ax, [bp + I1B_BP]       ; Add buffer offset
        adc     dl, 0                   ; Propagate carry into page nibble
        and     dl, 0x0F

        ; Select channel I/O ports:
        ;   ch2: addr=0x09, count=0x0B, page=0x23
        ;   ch3: addr=0x0D, count=0x0F, page=0x25
        cmp     bl, 2
        jne     .dma_ch3

        ; Channel 2
        push    ax
        mov     al, dl
        out     0x23, al                ; Page register ch2
        pop     ax
        out     0x09, al                ; Base addr low
        mov     al, ah
        out     0x09, al                ; Base addr high
        mov     ax, [bp + I1B_BX]
        dec     ax                      ; Count = len - 1
        out     0x0B, al                ; Count low
        mov     al, ah
        out     0x0B, al                ; Count high
        jmp     short .unmask

.dma_ch3:
        ; Channel 3
        push    ax
        mov     al, dl
        out     0x25, al                ; Page register ch3
        pop     ax
        out     0x0D, al                ; Base addr low
        mov     al, ah
        out     0x0D, al                ; Base addr high
        mov     ax, [bp + I1B_BX]
        dec     ax
        out     0x0F, al                ; Count low
        mov     al, ah
        out     0x0F, al                ; Count high

.unmask:
        ; Unmask DMA channel
        mov     al, bl
        out     0x15, al
        out     0x5F, al

        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret

; fdc_write_byte: Write AL to uPD765A Data port (DX = MSR port, Data = DX+2)
; Output: CF=0 ok, CF=1 timeout
fdc_write_byte:
        push    ax
        push    cx
        mov     ah, al                  ; Save data byte
        mov     cx, 0x4000
.wait:
        in      al, dx
        and     al, 0xC0
        cmp     al, 0x80                ; RQM=1, DIO=0
        je      .ready
        loop    .wait
        pop     cx
        pop     ax
        stc
        ret
.ready:
        add     dx, 2
        mov     al, ah
        out     dx, al
        sub     dx, 2
        out     0x5F, al
        pop     cx
        pop     ax
        clc
        ret

; fdc_read_byte: Read byte into AL from uPD765A Data port (DX = MSR port)
; Output: CF=0 & AL=byte, CF=1 timeout
fdc_read_byte:
        push    cx
        mov     cx, 0x4000
.wait:
        in      al, dx
        and     al, 0xC0
        cmp     al, 0xC0                ; RQM=1, DIO=1
        je      .ready
        loop    .wait
        pop     cx
        stc
        ret
.ready:
        add     dx, 2
        in      al, dx
        sub     dx, 2
        pop     cx
        clc
        ret

; fdc_wait_irq: Wait for FDC IRQ completion bit in WA_DISK_INTL (0000:055E)
; Output: CF=0 received, CF=1 timeout
fdc_wait_irq:
        push    ax
        push    cx
        push    dx

        mov     ah, [bp + FDC_INT_BIT]
        sti                             ; Interrupts MUST be enabled to receive IRQ10/11!

        ; Bounded wait (handles both instant emulator IRQs and multi-ms delays)
        mov     dx, 0x0040
.outer:
        mov     cx, 0x8000
.inner:
        test    [WA_DISK_INTL], ah
        jnz     .got_irq
        loop    .inner
        dec     dx
        jnz     .outer

        pop     dx
        pop     cx
        pop     ax
        stc
        ret

.got_irq:
        pop     dx
        pop     cx
        pop     ax
        clc
        ret

; fdc_result_ptr: Return SI = WA_DISK_RESULT (+0 for 1MB, +8 for 640KB)
fdc_result_ptr:
        mov     si, WA_DISK_RESULT
        cmp     byte [bp + FDC_DMA_CH], 2
        je      .done
        add     si, 8
.done:
        ret

; fdc_read_result7: Read 7 uPD765A result bytes into [WA_DISK_RESULT(+8)]
fdc_read_result7:
        push    ax
        push    cx
        push    dx
        push    si

        call    fdc_result_ptr
        mov     dx, [bp + FDC_MSR]
        mov     cx, 7
.loop:
        call    fdc_read_byte
        jc      .fail
        mov     [si], al
        inc     si
        loop    .loop

        pop     si
        pop     dx
        pop     cx
        pop     ax
        clc
        ret
.fail:
        pop     si
        pop     dx
        pop     cx
        pop     ax
        stc
        ret

; fdc_eval_result7: Inspect 7-byte result -> CF=0 ok, CF=1 & AH=PC-98 status
fdc_eval_result7:
        push    si
        call    fdc_result_ptr
        mov     al, [si + 0]            ; ST0
        test    al, 0xC0                ; IC bits == 00 -> Normal Termination
        jz      .ok

        ; Check abnormal termination reasons
        test    al, 0x08                ; NR (Not Ready)
        jnz     .not_ready
        mov     al, [si + 1]            ; ST1
        test    al, 0x02                ; NW (Write Protect)
        jnz     .write_prot
        test    al, 0x20                ; DE (Data / CRC Error)
        jnz     .crc_err
        test    al, 0x04                ; ND (No Data / Sector not found)
        jnz     .no_data
        test    al, 0x01                ; MA (Missing Address Mark)
        jnz     .no_am

        mov     ah, 0xA0                ; Generic FDC error
        pop     si
        stc
        ret
.ok:
        pop     si
        clc
        ret
.not_ready:
        mov     ah, 0x60
        pop     si
        stc
        ret
.write_prot:
        mov     ah, 0x70
        pop     si
        stc
        ret
.crc_err:
        mov     ah, 0xB0
        pop     si
        stc
        ret
.no_data:
        mov     ah, 0xC0
        pop     si
        stc
        ret
.no_am:
        mov     ah, 0xA0
        pop     si
        stc
        ret

; fdc_get_eot_gpl: Return standard EOT (AL) and GPL (AH) for sector code N (AL)
fdc_get_eot_gpl:
        cmp     al, 3
        je      .n3
        cmp     al, 2
        je      .n2
        cmp     al, 1
        je      .n1
        ; N == 0 (128 B/sector)
        mov     ax, 0x071A              ; EOT=26, GPL=0x07
        ret
.n1:    ; N == 1 (256 B/sector)
        mov     ax, 0x0E10              ; EOT=16, GPL=0x0E
        ret
.n2:    ; N == 2 (512 B/sector: covers 2DD 8/9 sec, 2HC 15 sec, 1.44MB 18 sec)
        mov     ax, 0x1B12              ; EOT=18, GPL=0x1B
        ret
.n3:    ; N == 3 (1024 B/sector: PC-98 2HD 8 sec/track)
        mov     ax, 0x3508              ; EOT=8, GPL=0x35
        ret
