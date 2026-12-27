; =============================================================================
; QB-BIOS System ROM - Disk BIOS (INT 1Bh) & FDC Driver (bios/int1b_disk.asm)
; =============================================================================
; Assembled into Section 2 (.bios_f800, CS = 0xF800).
;
; Clean-room implementation:
;   1. `fdc_init_and_detect` (FAR):
;      Hardware reset & Specify for 1 MB FDC (0x90/92/94) and 640 KB FDC
;      (0xC8/CA/CC), populating `MEMB_DISK_EQUIP` (0000:055C).
;   2. `int1b_handler`:
;      - Canonical 9-word register save stack frame (`DS,SI,DI,ES,BP,DX,CX,BX,AX`)
;        with `BP == SP` for PC-9801 expansion ROM ABI compatibility.
;      - Delegates devices with `0000:04B0[AL >> 4] != 0` via `JMP FAR seg:0018`
;        (QuteBee-Debug built-in SASI BIOS ROM at D000:0000, SCSI/IDE ROMs).
;      - Built-in uPD765A + 8237A DMA ch2/ch3 FDD support for:
;          AH & 0x0F == 0x01 (Verify)
;          AH & 0x0F == 0x03 (Initialize)
;          AH & 0x0F == 0x04 (Sense)
;          AH & 0x0F == 0x05 (Write Data)
;          AH & 0x0F == 0x06 (Read Data)
;          AH & 0x0F == 0x07 (Recalibrate)
;          AH & 0x0F == 0x0A (Read ID)
;          AH & 0x0F == 0x0D (Format Track)
;      - Multi-sector / head-crossing / cylinder-crossing transfers with
;        64 KB DMA boundary handling (splitting at track/boundary limits and
;        enabling PC-98 1 MB DMA boundary port 0x29 when a single sector spans
;        a 64 KB boundary).
; =============================================================================

; Caller register frame at SS:BP (after 9 pushes):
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

; Local FDC scratch variables allocated below BP (24 bytes: [bp-24..bp-1]):
FDC_MSR                 equ     -2      ; word: MSR port (0x90 or 0xC8)
FDC_CTRL                equ     -4      ; word: Ctrl port (0x94 or 0xCC)
FDC_DMA_CH              equ     -6      ; byte: DMA channel (2 or 3)
FDC_INT_BIT             equ     -5      ; byte: WA_DISK_INTL bit (0x08 or 0x04)
FDC_UNIT                equ     -8      ; byte: drive unit (0..3)
FDC_MODE_BE             equ     -7      ; byte: port 0xBE mode (0x03 or 0x02)
FDC_CUR_LO              equ     -10     ; word: current physical addr bits 15..0
FDC_CUR_PAGE            equ     -12     ; byte: current physical addr bits 19..16
FDC_DMA_MODE            equ     -11     ; byte: 8237A mode base (44h/48h/40h)
FDC_REM_BYTES           equ     -14     ; word: remaining transfer bytes
FDC_CMD_OP              equ     -16     ; byte: uPD765A base opcode (06h/05h)
FDC_CUR_C               equ     -15     ; byte: current cylinder C
FDC_CUR_H               equ     -18     ; byte: current head H (0/1)
FDC_CUR_R               equ     -17     ; byte: current sector R (1..EOT)
FDC_CUR_N               equ     -20     ; byte: sector size code N (0..3)
FDC_CUR_EOT             equ     -19     ; byte: track EOT
FDC_CUR_GPL             equ     -22     ; byte: track GPL
FDC_SPAN_BOUND          equ     -21     ; byte: 1 if current chunk spans 64KB boundary
FDC_SEC_SIZE            equ     -24     ; word: bytes per sector (128 << N)

FDC_LOCAL_BYTES         equ     24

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

        xchg    dx, bx                  ; DX = Ctrl port
        mov     al, 0xC8                ; RST | FRY | MTON
        out     dx, al
        mov     cx, 32
.rst_delay:
        out     0x5F, al
        loop    .rst_delay
        mov     al, 0x48                ; Release RST, keep FRY | MTON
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
        ; PC-9801 expansion ROM INT 1Bh ABI requires BP == SP pointing to the
        ; 9-word register frame on the stack; expansion ROM exits via POPs+IRET.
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
        sub     sp, FDC_LOCAL_BYTES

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

        cmp     ah, 0x70                ; 640 KB 2DD
        je      .sel_640k
        cmp     ah, 0x50                ; 640 KB 2DD (alt)
        je      .sel_640k
        cmp     ah, 0xF0                ; 640 KB 2DD (alt)
        je      .sel_640k

        ; 3-mode 1.44 MB (0x30/0xB0) & unattached devices return 0x40 (UX21 compat)
        mov     ah, 0x40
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
        cmp     al, 0x0D                ; Format Track
        je      int1b_cmd_format

        mov     ah, 0x40                ; Unsupported command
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

        test    al, 0x20                ; ST3 bit 5 = Ready
        jz      .not_ready

        ; Build PC-98 Sense status in AH:
        ;   bit 4 (0x10): Write Protect (ST3 bit 6)
        ;   bit 3 (0x08): Double-sided / ready
        ;   bit 2 (0x04): 2HD media / 1 MB mode
        ;   bit 0 (0x01): Drive ready
        mov     ah, 0x0D                ; Standard 2HD ready status
        cmp     byte [bp + FDC_DMA_CH], 2
        je      .chk_wp
        mov     ah, 0x09                ; 640 KB 2DD ready status
.chk_wp:
        test    al, 0x40                ; Write Protect?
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
; Supports multi-sector, head-crossing, cylinder-crossing, and 64 KB DMA
; boundary-safe transfers.
; -----------------------------------------------------------------------------
int1b_cmd_read:
        mov     byte [bp + FDC_DMA_MODE], 0x44 ; Single, Inc, Write-to-RAM
        mov     byte [bp + FDC_CMD_OP], 0x06   ; uPD765A Read Data
        jmp     short int1b_do_rwv

int1b_cmd_write:
        mov     byte [bp + FDC_DMA_MODE], 0x48 ; Single, Inc, Read-from-RAM
        mov     byte [bp + FDC_CMD_OP], 0x05   ; uPD765A Write Data
        jmp     short int1b_do_rwv

int1b_cmd_verify:
        mov     byte [bp + FDC_DMA_MODE], 0x40 ; Single, Inc, Verify
        mov     byte [bp + FDC_CMD_OP], 0x06   ; uPD765A Read Data

int1b_do_rwv:
        ; Check zero transfer length
        mov     ax, [bp + I1B_BX]
        or      ax, ax
        jnz     .nonzero_len
        xor     ah, ah
        jmp     int1b_ret_ok

.nonzero_len:
        mov     [bp + FDC_REM_BYTES], ax

        ; Verify drive is ready before starting transfer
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

        ; Initialize 20-bit physical address (ES << 4) + BP
        mov     ax, [bp + I1B_ES]
        mov     cl, 4
        shl     ax, cl
        mov     dx, [bp + I1B_ES]
        shr     dx, cl
        shr     dx, cl
        shr     dx, cl
        add     ax, [bp + I1B_BP]
        adc     dl, 0
        and     dl, 0x0F
        mov     [bp + FDC_CUR_LO], ax
        mov     [bp + FDC_CUR_PAGE], dl

        ; Initialize C, H, R, N, sector size (128 << N), and EOT/GPL
        mov     al, [bp + I1B_CX]       ; CL = Cylinder
        mov     [bp + FDC_CUR_C], al
        mov     al, [bp + I1B_DX + 1]   ; DH = Head
        and     al, 0x01
        mov     [bp + FDC_CUR_H], al
        mov     al, [bp + I1B_DX]       ; DL = Sector R
        mov     [bp + FDC_CUR_R], al
        mov     al, [bp + I1B_CX + 1]   ; CH = N (0..3)
        and     al, 0x03
        mov     [bp + FDC_CUR_N], al

        mov     cl, al
        mov     ax, 128
        shl     ax, cl                  ; AX = 128 << N (128/256/512/1024)
        mov     [bp + FDC_SEC_SIZE], ax

        mov     al, [bp + FDC_CUR_N]
        call    fdc_get_eot_gpl         ; AL = EOT, AH = GPL
        mov     [bp + FDC_CUR_EOT], al
        mov     [bp + FDC_CUR_GPL], ah

; --- Chunk loop: transfer up to track-end & 64 KB boundary per FDC command ---
.chunk_loop:
        cmp     word [bp + FDC_REM_BYTES], 0
        je      .rwv_all_done

        ; Seek to current cylinder [bp + FDC_CUR_C]
        mov     al, [bp + FDC_CUR_C]
        call    fdc_do_seek
        jc      int1b_ret_err

        ; Compute max sectors remaining on current track: track_secs = EOT - R + 1
        xor     ax, ax
        mov     al, [bp + FDC_CUR_EOT]
        sub     al, [bp + FDC_CUR_R]
        jb      .use_single_sec         ; If caller passed R > EOT, try 1 sector
        inc     al                      ; AL = sectors remaining on track (1..EOT)
        jmp     short .have_track_secs
.use_single_sec:
        mov     al, 1
.have_track_secs:
        ; track_bytes = min(track_secs * sec_size, 0x8000)
        xor     ah, ah
        mul     word [bp + FDC_SEC_SIZE] ; DX:AX = track_secs * sec_size
        or      dx, dx
        jnz     .cap_track_bytes
        cmp     ax, [bp + FDC_REM_BYTES]
        jbe     .have_chunk_bytes
.cap_track_bytes:
        mov     ax, [bp + FDC_REM_BYTES]
.have_chunk_bytes:
        ; AX = desired chunk bytes (<= remaining bytes & <= track end)
        ; Check 64 KB DMA boundary: avail_in_page = 0x10000 - cur_lo
        mov     byte [bp + FDC_SPAN_BOUND], 0
        mov     bx, [bp + FDC_CUR_LO]
        or      bx, bx
        jz      .dma_chunk_ready        ; Starts at page offset 0 -> never crosses (<64KB)
        neg     bx                      ; BX = bytes until 64 KB boundary (1..0xFFFF)
        cmp     ax, bx
        jbe     .dma_chunk_ready        ; Fits cleanly inside current 64 KB page

        ; Chunk would cross 64 KB boundary.
        ; If at least 1 full sector fits before boundary, clamp chunk to whole
        ; sectors before the boundary; otherwise transfer exactly 1 sector with
        ; PC-98 1 MB DMA boundary mode (port 0x29 bit 2=1) enabled.
        cmp     bx, [bp + FDC_SEC_SIZE]
        jb      .span_single_sector

        ; Clamp BX down to whole sectors: (BX / sec_size) * sec_size
        xor     dx, dx
        mov     ax, bx
        div     word [bp + FDC_SEC_SIZE] ; AX = full sectors fitting before boundary
        mul     word [bp + FDC_SEC_SIZE] ; AX = clamped chunk bytes
        jmp     short .dma_chunk_ready

.span_single_sector:
        ; Single sector straddles 64 KB boundary: clamp to min(rem_bytes, sec_size)
        ; and temporarily enable 1 MB DMA boundary mode on port 0x29.
        mov     ax, [bp + FDC_SEC_SIZE]
        cmp     ax, [bp + FDC_REM_BYTES]
        jbe     .mark_span
        mov     ax, [bp + FDC_REM_BYTES]
.mark_span:
        mov     byte [bp + FDC_SPAN_BOUND], 1

.dma_chunk_ready:
        ; AX = chunk_bytes (> 0) for this FDC transfer
        push    ax                      ; Save chunk_bytes on stack

        ; Program 8237A DMA channel for (cur_page:cur_lo, len=AX)
        call    fdc_setup_dma_chunk

        ; Enable DMA + Motor ON on FDC control port
        mov     dx, [bp + FDC_CTRL]
        mov     al, 0x18                ; DMAE (0x10) | MTON (0x08)
        out     dx, al
        out     0x5F, al

        ; Clear FDC interrupt flag before issuing command
        mov     al, [bp + FDC_INT_BIT]
        not     al
        and     [WA_DISK_INTL], al

        ; Send 9-byte uPD765A Read/Write Data command
        mov     al, [bp + I1B_AX + 1]   ; Caller AH
        and     al, 0x40                ; Preserve MFM flag (bit 6); single-head per chunk
        or      al, [bp + FDC_CMD_OP]

        mov     dx, [bp + FDC_MSR]
        call    fdc_write_byte          ; Byte 0: Command
        jc      .chunk_dma_fail

        mov     al, [bp + FDC_CUR_H]
        shl     al, 1
        shl     al, 1
        or      al, [bp + FDC_UNIT]
        call    fdc_write_byte          ; Byte 1: (H << 2) | unit
        jc      .chunk_dma_fail

        mov     al, [bp + FDC_CUR_C]
        call    fdc_write_byte          ; Byte 2: C
        jc      .chunk_dma_fail

        mov     al, [bp + FDC_CUR_H]
        call    fdc_write_byte          ; Byte 3: H
        jc      .chunk_dma_fail

        mov     al, [bp + FDC_CUR_R]
        call    fdc_write_byte          ; Byte 4: R
        jc      .chunk_dma_fail

        mov     al, [bp + FDC_CUR_N]
        call    fdc_write_byte          ; Byte 5: N
        jc      .chunk_dma_fail

        ; Byte 6: EOT = max(cur_eot, cur_r)
        mov     al, [bp + FDC_CUR_EOT]
        cmp     al, [bp + FDC_CUR_R]
        jae     .send_eot
        mov     al, [bp + FDC_CUR_R]
.send_eot:
        call    fdc_write_byte
        jc      .chunk_dma_fail

        mov     al, [bp + FDC_CUR_GPL]
        call    fdc_write_byte          ; Byte 7: GPL
        jc      .chunk_dma_fail

        mov     al, 0xFF
        cmp     byte [bp + FDC_CUR_N], 0
        jne     .send_dtl
        mov     al, 0x80
.send_dtl:
        call    fdc_write_byte          ; Byte 8: DTL
        jc      .chunk_dma_fail

        ; Await completion IRQ and read 7-byte result phase
        call    fdc_wait_irq
        jc      .chunk_dma_timeout

        call    fdc_read_result7
        jc      .chunk_dma_fail

        call    fdc_finish_dma_chunk

        ; Evaluate result (ST0/ST1/ST2)
        call    fdc_eval_result7
        jc      .chunk_pop_err

        ; Advance cur_lo/cur_page, rem_bytes, and (C, H, R)
        pop     ax                      ; AX = chunk_bytes transferred
        sub     [bp + FDC_REM_BYTES], ax
        add     [bp + FDC_CUR_LO], ax
        adc     byte [bp + FDC_CUR_PAGE], 0
        and     byte [bp + FDC_CUR_PAGE], 0x0F

        ; Advance sector counter by ceil(chunk_bytes / sec_size)
        xor     dx, dx
        add     ax, [bp + FDC_SEC_SIZE]
        dec     ax
        div     word [bp + FDC_SEC_SIZE] ; AL = sectors transferred
        add     al, [bp + FDC_CUR_R]
        mov     [bp + FDC_CUR_R], al
        cmp     al, [bp + FDC_CUR_EOT]
        jbe     .next_chunk
        mov     byte [bp + FDC_CUR_R], 1
        xor     byte [bp + FDC_CUR_H], 1
        jnz     .next_chunk
        inc     byte [bp + FDC_CUR_C]
.next_chunk:
        jmp     .chunk_loop

.rwv_all_done:
        xor     ah, ah
        jmp     int1b_ret_ok

.rwv_not_ready:
        mov     ah, 0x60
        jmp     int1b_ret_err

.chunk_dma_timeout:
        call    fdc_finish_dma_chunk
        pop     ax
        mov     ah, 0x60
        jmp     int1b_ret_err

.chunk_dma_fail:
        call    fdc_finish_dma_chunk
        pop     ax
        mov     ah, 0xA0
        jmp     int1b_ret_err

.chunk_pop_err:
        pop     bx                      ; Discard saved chunk_bytes (keep AH error)
        jmp     int1b_ret_err

; -----------------------------------------------------------------------------
; AH & 0Fh == 0Ah: Read ID
; -----------------------------------------------------------------------------
int1b_cmd_read_id:
        mov     dx, [bp + FDC_CTRL]
        mov     al, 0x08                ; MTON
        out     dx, al
        out     0x5F, al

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
        call    fdc_result_ptr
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
; AH & 0Fh == 0Dh: Format Track
; Input: BX = ID table byte length (4 * SC), CH = N, CL = C, DH = H, DL = fill
;        ES:BP = ID table buffer (4 bytes per sector: C, H, R, N)
; -----------------------------------------------------------------------------
int1b_cmd_format:
        mov     dx, [bp + FDC_CTRL]
        mov     al, 0x08                ; MTON
        out     dx, al
        out     0x5F, al

        ; Seek to target cylinder CL
        mov     al, [bp + I1B_CX]
        call    fdc_do_seek
        jc      int1b_ret_err

        ; Compute 20-bit physical address for ID table
        mov     ax, [bp + I1B_ES]
        mov     cl, 4
        shl     ax, cl
        mov     dx, [bp + I1B_ES]
        shr     dx, cl
        shr     dx, cl
        shr     dx, cl
        add     ax, [bp + I1B_BP]
        adc     dl, 0
        and     dl, 0x0F
        mov     [bp + FDC_CUR_LO], ax
        mov     [bp + FDC_CUR_PAGE], dl
        mov     byte [bp + FDC_DMA_MODE], 0x48 ; Read-from-RAM (RAM->FDC)
        mov     byte [bp + FDC_SPAN_BOUND], 0

        mov     ax, [bp + I1B_BX]       ; ID table length in bytes
        or      ax, ax
        jnz     .fmt_len_ok
        xor     ah, ah
        jmp     int1b_ret_ok
.fmt_len_ok:
        call    fdc_setup_dma_chunk

        mov     dx, [bp + FDC_CTRL]
        mov     al, 0x18                ; DMAE | MTON
        out     dx, al
        out     0x5F, al

        mov     al, [bp + FDC_INT_BIT]
        not     al
        and     [WA_DISK_INTL], al

        ; Send 6-byte uPD765A Format a Track command
        mov     dx, [bp + FDC_MSR]
        mov     al, [bp + I1B_AX + 1]
        and     al, 0x40                ; MFM flag
        or      al, 0x0D                ; Format Track
        call    fdc_write_byte
        jc      .fmt_err

        mov     al, [bp + I1B_DX + 1]   ; Head
        and     al, 0x01
        shl     al, 1
        shl     al, 1
        or      al, [bp + FDC_UNIT]
        call    fdc_write_byte
        jc      .fmt_err

        mov     al, [bp + I1B_CX + 1]   ; N
        and     al, 0x03
        call    fdc_write_byte
        jc      .fmt_err

        mov     ax, [bp + I1B_BX]       ; SC = BX / 4
        shr     ax, 1
        shr     ax, 1
        call    fdc_write_byte
        jc      .fmt_err

        ; Format GPL based on N
        mov     al, [bp + I1B_CX + 1]
        and     al, 0x03
        call    fdc_get_fmt_gpl
        call    fdc_write_byte
        jc      .fmt_err

        mov     al, [bp + I1B_DX]       ; Fill byte D (DL)
        call    fdc_write_byte
        jc      .fmt_err

        call    fdc_wait_irq
        jc      .fmt_timeout

        call    fdc_read_result7
        jc      .fmt_err

        call    fdc_finish_dma_chunk
        call    fdc_eval_result7
        jc      int1b_ret_err
        xor     ah, ah
        jmp     int1b_ret_ok

.fmt_timeout:
        call    fdc_finish_dma_chunk
        mov     ah, 0x60
        jmp     int1b_ret_err
.fmt_err:
        call    fdc_finish_dma_chunk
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

; =============================================================================
; Internal uPD765A & 8237A Helper Routines
; =============================================================================

; fdc_do_recalibrate: Issue Recalibrate (0x07, unit) and await IRQ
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
        test    al, 0xC0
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

        push    ax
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
        pop     ax
        call    fdc_write_byte
        jc      .err

        call    fdc_wait_irq
        jc      .timeout

        call    fdc_result_ptr
        mov     al, [si]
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

; fdc_setup_dma_chunk: Program 8237A DMAC ch2/ch3 for AX bytes at cur_page:cur_lo
fdc_setup_dma_chunk:
        push    ax
        push    bx
        push    cx
        push    dx

        mov     cx, ax                  ; CX = chunk_bytes
        mov     bl, [bp + FDC_DMA_CH]   ; 2 or 3

        ; Mask DMA channel
        mov     al, bl
        or      al, 0x04
        out     0x15, al
        out     0x5F, al

        ; If this single-sector chunk crosses a 64 KB boundary, enable PC-98
        ; 1 MB DMA boundary increment mode (port 0x29 bits 3..2 = 11b -> 0x0C;
        ; note 0x04 is 128 KB mode which only toggles bit 16 and wraps odd->even!).
        cmp     byte [bp + FDC_SPAN_BOUND], 0
        je      .no_1mb_mode
        mov     al, bl
        or      al, 0x0C                ; Mode 3: 1 MB linear carry for channel
        out     0x29, al
        out     0x5F, al
.no_1mb_mode:

        ; Clear flip-flop & set DMA mode register
        xor     al, al
        out     0x19, al
        out     0x5F, al
        mov     al, [bp + FDC_DMA_MODE]
        or      al, bl
        out     0x17, al
        out     0x5F, al

        mov     ax, [bp + FDC_CUR_LO]
        mov     dl, [bp + FDC_CUR_PAGE]
        dec     cx                      ; DMA count = chunk_bytes - 1

        cmp     bl, 2
        jne     .ch3

        ; Channel 2: page=0x23, addr=0x09, count=0x0B
        push    ax
        mov     al, dl
        out     0x23, al
        pop     ax
        out     0x09, al
        mov     al, ah
        out     0x09, al
        mov     al, cl
        out     0x0B, al
        mov     al, ch
        out     0x0B, al
        jmp     short .unmask

.ch3:
        ; Channel 3: page=0x25, addr=0x0D, count=0x0F
        push    ax
        mov     al, dl
        out     0x25, al
        pop     ax
        out     0x0D, al
        mov     al, ah
        out     0x0D, al
        mov     al, cl
        out     0x0F, al
        mov     al, ch
        out     0x0F, al

.unmask:
        mov     al, bl
        out     0x15, al
        out     0x5F, al

        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret

; fdc_finish_dma_chunk: Mask DMA channel & restore 64 KB boundary mode if changed
fdc_finish_dma_chunk:
        push    ax
        mov     al, [bp + FDC_DMA_CH]
        or      al, 0x04
        out     0x15, al
        cmp     byte [bp + FDC_SPAN_BOUND], 0
        je      .done
        mov     al, [bp + FDC_DMA_CH]   ; Restore standard 64 KB boundary mode
        out     0x29, al
.done:
        pop     ax
        ret

; fdc_write_byte: Write AL to uPD765A Data port (DX = MSR port, Data = DX+2)
fdc_write_byte:
        push    ax
        push    cx
        mov     ah, al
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
fdc_wait_irq:
        push    ax
        push    cx
        push    dx

        mov     ah, [bp + FDC_INT_BIT]
        sti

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
        test    al, 0xC0
        jz      .ok

        test    al, 0x08                ; NR (Not Ready)
        jnz     .not_ready
        mov     al, [si + 1]            ; ST1
        test    al, 0x02                ; NW (Write Protect)
        jnz     .write_prot
        test    al, 0x20                ; DE (CRC Error)
        jnz     .crc_err
        test    al, 0x04                ; ND (No Data)
        jnz     .no_data
        test    al, 0x80                ; EN (End of Cylinder - ok if TC reached)
        jnz     .ok

        mov     ah, 0xA0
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

; fdc_get_eot_gpl: Return standard EOT (AL) and GPL (AH) for sector code N (AL)
fdc_get_eot_gpl:
        cmp     al, 3
        je      .n3
        cmp     al, 2
        je      .n2
        cmp     al, 1
        je      .n1
        mov     ax, 0x071A              ; N=0: EOT=26, GPL=0x07
        ret
.n1:
        mov     ax, 0x0E10              ; N=1: EOT=16, GPL=0x0E
        ret
.n2:
        ; 640 KB 2DD (ch3): EOT=8 (standard PC-98 2DD); 1 MB (ch2): EOT=18 (covers 1.44MB/2HC)
        cmp     byte [bp + FDC_DMA_CH], 2
        je      .n2_1mb
        mov     ax, 0x2A08              ; 2DD: EOT=8, GPL=0x2A
        ret
.n2_1mb:
        mov     ax, 0x1B12              ; 1MB N=2: EOT=18, GPL=0x1B
        ret
.n3:
        mov     ax, 0x3508              ; 2HD: EOT=8, GPL=0x35
        ret

; fdc_get_fmt_gpl: Return format Gap 3 length in AL for sector code N (AL)
fdc_get_fmt_gpl:
        cmp     al, 3
        je      .fn3
        cmp     al, 2
        je      .fn2
        cmp     al, 1
        je      .fn1
        mov     al, 0x1B
        ret
.fn1:
        mov     al, 0x36
        ret
.fn2:
        mov     al, 0x54
        ret
.fn3:
        mov     al, 0x74
        ret
