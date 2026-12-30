; =============================================================================
; QB-BIOS Rom Set - Clean-Room PC-98 Sound BIOS (INT D2h) Implementation
; =============================================================================
; Included at ROM offset +0x2E00. At runtime, CS equals (ROM_BASE_SEG + 0x02E0),
; i.e. 0xCEE0 when the ROM is mapped at 0xCC000. All absolute offsets within
; this module are expressed relative to `sound_bios_header` via `SB(label)`.
;
; Compatible with both direct INT D2h callers and MS-DOS N88-BASIC(86)
; (`N88BASIC /E:SOUND` / `SOUND.EXE`):
;   - Work area pointer: 0000:05E0h (DWORD, offset 0000h, segment = caller ES)
;   - Status area (DS:0x000..0x0FF):
;       * 0x000..0x0BF: 6 channels * 32 bytes (0x20 stride)
;           +0x00 (word): ring_seg      (preserved across AH=00h INIT)
;           +0x02 (word): ring_off      (preserved across AH=00h INIT)
;           +0x04 (word): ring_size     (preserved across AH=00h INIT; 0=direct)
;           +0x06 (word): read_pos
;           +0x08 (word): buf_rem       (unread bytes remaining)
;           +0x10 (byte): last_note
;           +0x11 (byte): def_len       (default 0x30 = 48 ticks)
;           +0x12 (byte): touch         (1..8, default 6)
;           +0x13 (byte): active_flag   (0xFF = playing, 0x00 = idle)
;           +0x14 (byte): key_on_flag   (0xFF = key on,  0x00 = key off)
;           +0x15 (byte): step_cnt      (ticks remaining in current note/rest)
;           +0x16 (byte): cur_dur       (current note/rest duration)
;           +0x17 (byte): gate_cnt      (ticks remaining before key-off)
;           +0x1F (byte): busy_flag     (0xFF = busy,    0x00 = idle)
;       * 0x0C0..0x0FF: Global Sound BIOS status (tempo at +0xC0, IRQ info, etc.)
;   - Work area (DS:0x100..0x2FF):
;       * 0x100..0x1FF: 256-byte OPN register shadow cache
;       * 0x200..0x29B: 3 * 52-byte FM voice parameter caches (51-byte PC-98 format)
;   - OPN I/O ports: 0x0188 (addr/status), 0x018A (data)
;   - OPN IRQ jumper detection: SSG Port A (reg 0x0E) bits 7..6
;       00b -> IRQ3  (INT 0Bh, Master PIC bit 3)
;       01b -> IRQ13 (INT 15h, Slave PIC bit 5)
;       10b -> IRQ10 (INT 12h, Slave PIC bit 2)
;       11b -> IRQ12 (INT 14h, Slave PIC bit 4, PC-9801-86 default)
; =============================================================================

%define SB(lbl) ((lbl) - sound_bios_header)

; --- Hardware I/O Ports ---
OPN_ADDR_PORT           equ     0x0188
OPN_DATA_PORT           equ     0x018A
IO_WAIT_PORT            equ     0x005F
PIC_M_CMD               equ     0x0000
PIC_M_IMR               equ     0x0002
PIC_S_CMD               equ     0x0008
PIC_S_IMR               equ     0x000A

; --- System Low-Memory Work Area Pointer ---
BIOS_SOUND_WORK_OFF     equ     0x05E0  ; 0000:05E0h (offset, 0000h)
BIOS_SOUND_WORK_SEG     equ     0x05E2  ; 0000:05E2h (segment)

; --- Per-Channel Status Array: 6 channels * 32 bytes (0x000..0x0BF) ---
WA_CH_BASE              equ     0x0000
CH_STRIDE               equ     32      ; 0x20 bytes per channel
CH_RING_SEG             equ     0x00    ; word: caller ring buffer segment (preserved)
CH_RING_OFF             equ     0x02    ; word: caller ring buffer base offset (preserved)
CH_RING_SIZE            equ     0x04    ; word: ring buffer capacity in bytes (0 = direct mode)
CH_READ_POS             equ     0x06    ; word: read cursor (0..ring_size-1 or direct offset)
CH_BUF_REM              equ     0x08    ; word: remaining unread bytes in buffer
CH_WRITE_POS            equ     0x0A    ; word: ring write cursor (or direct_seg if ring_size==0)
CH_DIRECT_BASE          equ     0x0C    ; word: direct buffer base offset (when ring_size==0)
CH_LAST_NOTE            equ     0x10    ; byte: current/last note code (0..95 or 0x80)
CH_DEF_LEN              equ     0x11    ; byte: default duration in ticks (default 0x30)
CH_TOUCH                equ     0x12    ; byte: gate ratio 1..8 (default 6)
CH_ACTIVE               equ     0x13    ; byte: 0xFF = active/playing, 0x00 = finished
CH_KEY_ON               equ     0x14    ; byte: 0xFF = sounding, 0x00 = muted
CH_STEP_CNT             equ     0x15    ; byte: remaining ticks in current note/rest
CH_CUR_DUR              equ     0x16    ; byte: duration of current note/rest
CH_GATE_CNT             equ     0x17    ; byte: remaining ticks before key-off
CH_SSG_VOL              equ     0x18    ; byte: SSG volume 0..15 (default 12)
CH_BUSY                 equ     0x1F    ; byte: 0xFF = busy, 0x00 = idle

; --- Global Status Area (0x0C0..0x0FF) ---
WA_TEMPO                equ     0x00C0  ; byte: current tempo in BPM (default 120 = 0x78)
WA_INIT_FLAG            equ     0x00C1  ; byte: 1 when initialized
WA_PLAYING              equ     0x00C2  ; byte: 1 when Timer B playback active
WA_ACTIVE_MASK          equ     0x00C3  ; byte: bits 0..5 = active tracks
WA_IRQ_NUM              equ     0x00C4  ; byte: 3, 10, 12, or 13
WA_IRQ_VEC              equ     0x00C5  ; byte: 0x0B, 0x12, 0x14, or 0x15
WA_PIC_BIT              equ     0x00C6  ; byte: IMR mask bit for detected IRQ
WA_PIC_SLAVE            equ     0x00C7  ; byte: 0 = master PIC, 1 = slave PIC
WA_LFO_MASK             equ     0x00C8  ; byte: bits 0..5 = LFO enabled flags
WA_IRQ_COUNT            equ     0x00CE  ; word: handled OPN timer IRQ counter
WA_TIMER_B_VAL          equ     0x00D0  ; byte: OPN reg 0x26 reload value
WA_CB_PEND              equ     0x00D1  ; byte: bits 0..5 = pending AH=1Dh callbacks
WA_CH_CB_BASE           equ     0x00D2  ; 6 * 6 bytes (0x00D2..0x00F5): per-ch AH=1Dh
CH_CB_OFF               equ     0       ; word: far callback offset
CH_CB_SEG               equ     2       ; word: far callback segment
CH_CB_CTRL              equ     4       ; word: bit15=enable, bits14..0=threshold
CH_CB_STRIDE            equ     6

; --- Work Area (0x100..0x2FF) ---
WA_REG_SHADOW           equ     0x0100  ; 256 bytes: OPN register shadow cache
WA_VOICE_BASE           equ     0x0200  ; 3 * 52 bytes: FM voice parameter caches
VOICE_STRIDE            equ     52
VOICE_PARAM_COUNT       equ     51      ; PC-98 51-byte voice block format (0..50)

; Saved stack frame offsets (BP = SP after pushing all caller regs)
STK_AX                  equ     0
STK_BX                  equ     2
STK_CX                  equ     4
STK_DX                  equ     6
STK_SI                  equ     8
STK_DI                  equ     10
STK_DS                  equ     12
STK_ES                  equ     14
STK_BP                  equ     16

; =============================================================================
; +0x2E00 (CEE0:0000): Standard Sound BIOS Vector Table Header
; =============================================================================
sound_bios_header:
        dw      0x0001                  ; +0x00: 1 interrupt entry
        dw      0x0000                  ; +0x02: reserved
        dw      0x00D2                  ; +0x04: INT D2h
        dw      SB(int_d2_entry)        ; +0x06: handler offset (0x0008)

; =============================================================================
; +0x2E08 (CEE0:0008): INT D2h Sound BIOS Main Entry Point
; =============================================================================
int_d2_entry:
        push    bp
        push    es
        push    ds
        push    di
        push    si
        push    dx
        push    cx
        push    bx
        push    ax
        mov     bp, sp
        cld

        ; AH == 0x00 (INIT) uses caller ES as work area segment
        cmp     ah, 0x00
        jne     .load_work_seg
        call    fn_init
        jmp     .exit

.load_work_seg:
        ; Guard: require valid work area segment in 0000:05E2h
        xor     di, di
        mov     ds, di
        mov     di, [BIOS_SOUND_WORK_SEG]
        or      di, di
        jz      .exit
        mov     ds, di

        ; Dispatch AH (0x01..0x1D)
        cmp     ah, 0x1D
        ja      .exit
        mov     di, ax
        mov     cl, 8
        shr     di, cl                  ; DI = AH
        shl     di, 1                   ; DI = AH * 2
        mov     di, [cs:SB(fn_dispatch_table) + di]
        call    di

.exit:
        pop     ax
        pop     bx
        pop     cx
        pop     dx
        pop     si
        pop     di
        pop     ds
        pop     es
        pop     bp
        iret

; =============================================================================
; Function Dispatch Table (AH = 0x00..0x1D)
; =============================================================================
fn_dispatch_table:
        dw      SB(fn_init)             ; 0x00 INIT
        dw      SB(fn_play)             ; 0x01 PLAY
        dw      SB(fn_resume)           ; 0x02 RESUME (alias)
        dw      SB(fn_noop)             ; 0x03
        dw      SB(fn_noop)             ; 0x04
        dw      SB(fn_noop)             ; 0x05
        dw      SB(fn_noop)             ; 0x06
        dw      SB(fn_noop)             ; 0x07
        dw      SB(fn_noop)             ; 0x08
        dw      SB(fn_noop)             ; 0x09
        dw      SB(fn_noop)             ; 0x0A
        dw      SB(fn_noop)             ; 0x0B
        dw      SB(fn_noop)             ; 0x0C
        dw      SB(fn_noop)             ; 0x0D
        dw      SB(fn_noop)             ; 0x0E
        dw      SB(fn_noop)             ; 0x0F
        dw      SB(fn_read_reg)         ; 0x10 READ REG -> BX
        dw      SB(fn_write_reg)        ; 0x11 WRITE REG
        dw      SB(fn_set_touch)        ; 0x12 SET TOUCH
        dw      SB(fn_note)             ; 0x13 NOTE
        dw      SB(fn_set_length)       ; 0x14 SET LENGTH
        dw      SB(fn_set_tempo)        ; 0x15 SET TEMPO
        dw      SB(fn_set_param_block)  ; 0x16 SET PARAM BLOCK
        dw      SB(fn_read_params)      ; 0x17 READ PARAMS -> BX
        dw      SB(fn_write_params)     ; 0x18 WRITE PARAMS
        dw      SB(fn_stop)             ; 0x19 STOP
        dw      SB(fn_resume)           ; 0x1A RESUME
        dw      SB(fn_lfo_on)           ; 0x1B LFO ON
        dw      SB(fn_lfo_off)          ; 0x1C LFO OFF
        dw      SB(fn_proc_on_end)      ; 0x1D PROC ON END

fn_noop:
        ret

; =============================================================================
; AH = 0x00: INIT — Initialize Work Area, OPN Hardware, and IRQ Vector
; Input: ES = work area segment (at least 0x360 bytes)
; Preserves caller-populated ring descriptors (+0x00..+0x05) per channel!
; =============================================================================
fn_init:
        cli
        ; Reject ES == 0 (never overwrite IVT/BIOS work area)
        mov     ax, [bp + STK_ES]
        or      ax, ax
        jz      .init_ret

        ; Store 0000:05E0 = 0000h, 0000:05E2 = ES
        xor     bx, bx
        mov     ds, bx
        mov     [BIOS_SOUND_WORK_OFF], bx
        mov     [BIOS_SOUND_WORK_SEG], ax

        mov     ds, ax
        mov     es, ax

        ; Clear global status + work area (0x0C0..0x2FF = 576 bytes = 288 words)
        mov     di, 0x00C0
        xor     ax, ax
        mov     cx, (0x0300 - 0x00C0) / 2
        rep     stosw

        mov     byte [WA_INIT_FLAG], 1

        ; Initialize 6 channel status blocks (0x000..0x0BF), preserving +0x00..+0x05
        mov     di, WA_CH_BASE
        mov     cx, 6
.ch_init_loop:
        push    cx
        push    di
        add     di, 6                   ; keep +0x00..+0x05 (ring_seg, ring_off, ring_size)
        xor     ax, ax
        mov     cx, (CH_STRIDE - 6) / 2
        rep     stosw
        pop     di
        pop     cx
        mov     byte [di + CH_DEF_LEN], 0x30 ; 48 ticks (quarter note)
        mov     byte [di + CH_TOUCH], 6      ; 6/8 gate ratio
        mov     byte [di + CH_SSG_VOL], 12   ; SSG volume 12/15
        add     di, CH_STRIDE
        loop    .ch_init_loop

        ; Reset OPN timers (stop & clear flags)
        mov     al, 0x27
        mov     bl, 0x30
        call    opn_write_reg

        ; Silence SSG channels (vol = 0) and configure mixer:
        ;   Port B = output (bit7=1), Port A = input (bit6=0),
        ;   Noise off (bits 5..3 = 111), Tone on (bits 2..0 = 000) -> 0xB8
        mov     al, 0x08
        xor     bl, bl
        call    opn_write_reg
        mov     al, 0x09
        xor     bl, bl
        call    opn_write_reg
        mov     al, 0x0A
        xor     bl, bl
        call    opn_write_reg
        mov     al, 0x07
        mov     bl, 0xB8
        call    opn_write_reg

        ; Silence FM channels 0..2 (Key-Off), enable OPNA L+R output, load default voice
        xor     cx, cx
.fm_reset_loop:
        mov     al, 0x28
        mov     bl, cl
        call    opn_write_reg
        mov     al, 0xB4
        add     al, cl
        mov     bl, 0xC0
        call    opn_write_reg
        mov     al, cl
        call    load_default_fm_voice
        inc     cx
        cmp     cx, 3
        jb      .fm_reset_loop

        ; Set default tempo (120 BPM -> Timer B reload = 0xDC)
        mov     bl, 120
        call    set_tempo_internal

        ; Detect OPN IRQ via SSG Port A (reg 0x0E) bits 7..6 and hook IVT
        call    detect_and_hook_irq

.init_ret:
        ret

; =============================================================================
; AH = 0x01: PLAY — Queue/Start Timer B Playback From 28-Byte Track Table
; Input: ES:BX = 28-byte track pointer table:
;          +0x00 (word): track buffer segment (0 -> use caller ES)
;          +0x02 (word): reserved (0x0000)
;          +0x04 + ch*4 (word): track offset
;          +0x06 + ch*4 (word): track length in bytes (0 -> unused)
; =============================================================================
fn_play:
        cli
        mov     es, [bp + STK_ES]
        mov     si, [bp + STK_BX]

        ; Read first DWORD: word[0] = song segment (fallback to caller ES if 0)
        mov     dx, [es:si]
        or      dx, dx
        jnz     .have_seg
        mov     dx, es
.have_seg:
        add     si, 4                   ; skip 4-byte header DWORD

        xor     cx, cx                  ; CL = ch (0..5)
        mov     di, WA_CH_BASE
.load_ch_loop:
        mov     ax, [es:si]             ; AX = source track offset
        mov     bx, [es:si + 2]         ; BX = source track length
        add     si, 4

        or      bx, bx
        jz      .ch_next                ; length == 0 -> leave channel as-is

        cmp     word [di + CH_RING_SIZE], 0
        je      .load_direct

        ; --- Ring Buffer Mode (e.g. N88BASIC /E:SOUND) ---
        ; Copy BX bytes from DX:AX into [CH_RING_SEG:CH_RING_OFF + CH_WRITE_POS]
        push    cx
        push    si
        push    es
        call    ring_append_bytes       ; DX:AX = src, BX = len, DI = ch struct
        pop     es
        pop     si
        pop     cx
        jmp     .activate_ch

.load_direct:
        ; --- Direct Buffer Mode (caller did not allocate a ring buffer) ---
        mov     [di + CH_WRITE_POS], dx ; store source segment
        mov     [di + CH_DIRECT_BASE], ax
        mov     word [di + CH_READ_POS], 0
        mov     [di + CH_BUF_REM], bx
        mov     byte [di + CH_STEP_CNT], 1
        mov     byte [di + CH_GATE_CNT], 0
        mov     byte [di + CH_KEY_ON], 0

.activate_ch:
        cmp     word [di + CH_BUF_REM], 0
        je      .ch_next
        cmp     byte [di + CH_ACTIVE], 0
        jne     .mark_mask              ; already active -> keep current step_cnt
        mov     byte [di + CH_ACTIVE], 0xFF
        mov     byte [di + CH_BUSY], 0xFF
        mov     byte [di + CH_STEP_CNT], 1
        mov     byte [di + CH_GATE_CNT], 0
.mark_mask:
        mov     al, 1
        shl     al, cl
        or      [WA_ACTIVE_MASK], al

.ch_next:
        add     di, CH_STRIDE
        inc     cx
        cmp     cx, 6
        jb      .load_ch_loop

        cmp     byte [WA_ACTIVE_MASK], 0
        je      .play_done

        ; If already playing, newly appended tracks will run on the next Timer B tick
        cmp     byte [WA_PLAYING], 0
        jne     .play_done

        ; Start playback: process tick 0 immediately so first notes start right away,
        ; then arm OPN Timer B and unmask IRQ if tracks remain active.
        mov     byte [WA_PLAYING], 1
        call    tick_all_channels
        cmp     byte [WA_ACTIVE_MASK], 0
        je      .play_finished_immediately

        call    start_timer_b_and_unmask
        jmp     .play_done

.play_finished_immediately:
        mov     byte [WA_PLAYING], 0
.play_done:
        ret

; =============================================================================
; Helper: Append BX bytes from DX:AX into channel [DI]'s ring buffer
; =============================================================================
ring_append_bytes:
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    di

        ; Compute free space = ring_size - buf_rem
        mov     cx, [di + CH_RING_SIZE]
        sub     cx, [di + CH_BUF_REM]
        jbe     .append_done
        cmp     bx, cx
        jbe     .len_ok
        mov     bx, cx                  ; cap at available ring space
.len_ok:
        mov     cx, bx                  ; CX = byte count to copy
        or      cx, cx
        jz      .append_done

        mov     si, ax                  ; DX:SI = source
        mov     bx, [di + CH_WRITE_POS] ; BX = write cursor (0..ring_size-1)

.copy_byte:
        ; Read byte from DX:SI
        mov     es, dx
        mov     al, [es:si]
        inc     si

        ; Write byte to [CH_RING_SEG : CH_RING_OFF + BX]
        push    di
        mov     es, [di + CH_RING_SEG]
        mov     di, [di + CH_RING_OFF]
        add     di, bx
        mov     [es:di], al
        pop     di

        inc     bx
        cmp     bx, [di + CH_RING_SIZE]
        jb      .no_wrap
        xor     bx, bx
.no_wrap:
        inc     word [di + CH_BUF_REM]
        loop    .copy_byte

        mov     [di + CH_WRITE_POS], bx

.append_done:
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret

; =============================================================================
; AH = 0x10: READ REG — Read OPN Register
; Input : AL = register number (0x00..0xFF)
; Output: BX = register value (BH = 0, BL = data)
; =============================================================================
fn_read_reg:
        mov     al, [bp + STK_AX]
        call    opn_read_reg            ; returns value in BL
        xor     bh, bh
        mov     [bp + STK_BX], bx
        ret

; =============================================================================
; AH = 0x11: WRITE REG — Write OPN Register
; Input: AL = register number, BL = data
; =============================================================================
fn_write_reg:
        mov     al, [bp + STK_AX]
        mov     bl, [bp + STK_BX]
        call    sync_ssg_vol_from_reg
        call    opn_write_reg
        ret

; =============================================================================
; AH = 0x12: SET TOUCH — Set Note Gate Ratio (1..8) for Channel
; Input: AL = channel (0..5), BL = touch (1..8)
; =============================================================================
fn_set_touch:
        mov     al, [bp + STK_AX]
        cmp     al, 6
        jae     .ret
        call    get_ch_ptr
        mov     bl, [bp + STK_BX]
        cmp     bl, 1
        jae     .chk_max
        mov     bl, 1
.chk_max:
        cmp     bl, 8
        jbe     .store
        mov     bl, 8
.store:
        mov     [di + CH_TOUCH], bl
.ret:
        ret

; =============================================================================
; AH = 0x13: NOTE — Immediately Sound Note or Rest on Channel
; Input: AL = channel (0..5), BH = key (0..95, 0x80 = rest/key-off), BL = dur
; =============================================================================
fn_note:
        mov     al, [bp + STK_AX]
        cmp     al, 6
        jae     .ret
        mov     bx, [bp + STK_BX]       ; BH = key, BL = duration
        cmp     bh, 0x80
        je      .do_rest
        cmp     bh, 96
        jae     .ret
        mov     ah, bh                  ; AH = key
        call    channel_note_on
        ret
.do_rest:
        call    channel_note_off
.ret:
        ret

; =============================================================================
; AH = 0x14: SET LENGTH — Set Default Note Length for Channel
; Input: AL = channel (0..5), BL = default duration (1..255)
; =============================================================================
fn_set_length:
        mov     al, [bp + STK_AX]
        cmp     al, 6
        jae     .ret
        call    get_ch_ptr
        mov     bl, [bp + STK_BX]
        or      bl, bl
        jnz     .store
        mov     bl, 0x30
.store:
        mov     [di + CH_DEF_LEN], bl
.ret:
        ret

; =============================================================================
; AH = 0x15: SET TEMPO — Set Song Tempo & Program OPN Timer B
; Input: BL = tempo (BPM; 0 -> default 120)
; =============================================================================
fn_set_tempo:
        mov     bl, [bp + STK_BX]
        call    set_tempo_internal
        ret

; =============================================================================
; AH = 0x16: SET PARAM BLOCK — Load 51-Entry PC-98 FM Voice Parameter Block
; Input: AL = FM channel (0..2), ES:BX = param block, DL = 0(word) / 1(byte)
; =============================================================================
fn_set_param_block:
        mov     al, [bp + STK_AX]
        cmp     al, 3
        jae     .ret
        mov     es, [bp + STK_ES]
        mov     si, [bp + STK_BX]
        mov     dl, [bp + STK_DX]
        call    load_param_block_from_es_si
.ret:
        ret

; =============================================================================
; AH = 0x17: READ PARAMS — Read Cached FM Voice Parameter
; Input : AL = FM channel (0..2), BL = param index (0..50)
; Output: BX = parameter value (0 if out of range)
; =============================================================================
fn_read_params:
        xor     bx, bx
        mov     al, [bp + STK_AX]
        cmp     al, 3
        jae     .store
        mov     dl, [bp + STK_BX]
        cmp     dl, VOICE_PARAM_COUNT
        jae     .store
        call    get_voice_ptr
        xor     dh, dh
        add     di, dx
        mov     bl, [di]
.store:
        mov     [bp + STK_BX], bx
        ret

; =============================================================================
; AH = 0x18: WRITE PARAMS — Write Single FM Voice Parameter & Update OPN
; Input: AL = FM channel (0..2), BL = param index (0..50), DX = value
; =============================================================================
fn_write_params:
        mov     al, [bp + STK_AX]
        cmp     al, 3
        jae     .ret
        mov     bl, [bp + STK_BX]
        cmp     bl, VOICE_PARAM_COUNT
        jae     .ret
        mov     dl, [bp + STK_DX]
        call    write_single_fm_param
.ret:
        ret

; =============================================================================
; AH = 0x19: STOP — Stop Playback, Silence All Channels, Mask OPN IRQ
; =============================================================================
fn_stop:
        cli
        call    stop_playback_internal
        ret

; =============================================================================
; AH = 0x1A / 0x02: RESUME — Resume Playback If Paused (No-Op If Already Playing)
; NOTE: N88BASIC /E:SOUND polls AH=0x1A in a tight loop while waiting for PLAY
; completion; we MUST NOT reset Timer B when WA_PLAYING is already 1!
; =============================================================================
fn_resume:
        cli
        cmp     byte [WA_PLAYING], 0
        jne     .ret                    ; already playing -> do not disturb Timer B!
        cmp     byte [WA_ACTIVE_MASK], 0
        je      .ret
        mov     byte [WA_PLAYING], 1
        call    start_timer_b_and_unmask
.ret:
        ret

; =============================================================================
; AH = 0x1B: LFO ON — Enable LFO State Flag for Channel
; Input: AL = channel (0..5)
; =============================================================================
fn_lfo_on:
        mov     al, [bp + STK_AX]
        cmp     al, 6
        jae     .ret
        mov     cl, al
        mov     al, 1
        shl     al, cl
        or      [WA_LFO_MASK], al
.ret:
        ret

; =============================================================================
; AH = 0x1C: LFO OFF — Disable LFO State Flag for Channel
; Input: AL = channel (0..5)
; =============================================================================
fn_lfo_off:
        mov     al, [bp + STK_AX]
        cmp     al, 6
        jae     .ret
        mov     cl, al
        mov     al, 1
        shl     al, cl
        not     al
        and     [WA_LFO_MASK], al
.ret:
        ret

; =============================================================================
; AH = 0x1D: PROC ON END — Configure Per-Channel Buffer-Threshold Far Callback
; Input: AL = channel (0..5), DX = bit15 enable | bits14..0 threshold bytes,
;        ES:BX = far callback (invoked via CALL FAR when CH_BUF_REM <= threshold)
; =============================================================================
fn_proc_on_end:
        mov     al, [bp + STK_AX]
        cmp     al, 6
        jae     .ret
        mov     cl, al
        mov     bl, CH_CB_STRIDE
        mul     bl                      ; AX = ch * 6
        mov     si, WA_CH_CB_BASE
        add     si, ax

        mov     ax, [bp + STK_BX]
        mov     [si + CH_CB_OFF], ax
        mov     ax, [bp + STK_ES]
        mov     [si + CH_CB_SEG], ax
        mov     ax, [bp + STK_DX]
        mov     [si + CH_CB_CTRL], ax

        ; Clear any stale pending flag for this channel
        mov     al, 1
        shl     al, cl
        not     al
        and     [WA_CB_PEND], al
.ret:
        ret

; =============================================================================
; OPN Hardware IRQ Handler (Timer B Playback Engine)
; =============================================================================
opn_irq_handler:
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    di
        push    bp
        push    ds
        push    es
        cld

        ; Load work area segment from 0000:05E2h
        xor     ax, ax
        mov     ds, ax
        mov     ax, [BIOS_SOUND_WORK_SEG]
        or      ax, ax
        jz      .eoi_master_only
        mov     ds, ax

        ; Read OPN status port (0x0188)
        mov     dx, OPN_ADDR_PORT
        in      al, dx

        inc     word [WA_IRQ_COUNT]

        ; Clear OPN timer flags and keep Timer B running while playing
        mov     al, 0x27
        mov     bl, 0x30
        cmp     byte [WA_PLAYING], 0
        je      .ack_timer
        mov     bl, 0x3A
.ack_timer:
        call    opn_write_reg

        cmp     byte [WA_PLAYING], 0
        je      .send_eoi

        mov     byte [WA_CB_PEND], 0
        call    tick_all_channels

        ; Check if all tracks have finished
        cmp     byte [WA_ACTIVE_MASK], 0
        jne     .eoi_and_cb

        mov     byte [WA_PLAYING], 0
        mov     al, 0x27
        mov     bl, 0x30
        call    opn_write_reg
        call    mask_opn_irq

.eoi_and_cb:
        ; Send EOI before optional user callbacks (callbacks may STI)
        call    send_pic_eoi

        mov     al, [WA_CB_PEND]
        or      al, al
        jz      .irq_done
        mov     byte [WA_CB_PEND], 0

        xor     cx, cx                  ; CL = channel 0..5
        mov     si, WA_CH_CB_BASE
.cb_loop:
        shr     al, 1
        jnc     .cb_next
        cmp     word [si + CH_CB_SEG], 0
        je      .cb_next
        push    ax
        push    cx
        push    si
        push    ds
        push    es
        call    far [si + CH_CB_OFF]
        cli
        pop     es
        pop     ds
        pop     si
        pop     cx
        pop     ax
.cb_next:
        add     si, CH_CB_STRIDE
        inc     cx
        cmp     cx, 6
        jb      .cb_loop
        jmp     .irq_done

.send_eoi:
        call    send_pic_eoi
        jmp     .irq_done

.eoi_master_only:
        mov     al, 0x20
        out     PIC_M_CMD, al
        out     IO_WAIT_PORT, al

.irq_done:
        pop     es
        pop     ds
        pop     bp
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        iret

; =============================================================================
; Track Sequencer Tick (Processes All 6 Channels on Each Timer B Step)
; =============================================================================
tick_all_channels:
        push    bp
        xor     cx, cx                  ; CL = ch (0..5)
        mov     di, WA_CH_BASE
.ch_loop:
        cmp     byte [di + CH_ACTIVE], 0
        je      .next_ch

        ; Gate-time key-off countdown
        mov     al, [di + CH_GATE_CNT]
        or      al, al
        jz      .chk_step
        dec     al
        mov     [di + CH_GATE_CNT], al
        jnz     .chk_step
        cmp     byte [di + CH_KEY_ON], 0
        je      .chk_step
        push    cx
        push    di
        mov     al, cl
        call    channel_note_off
        pop     di
        pop     cx

.chk_step:
        mov     al, [di + CH_STEP_CNT]
        or      al, al
        jz      .fetch_events
        dec     al
        mov     [di + CH_STEP_CNT], al
        jnz     .next_ch

.fetch_events:
        ; Process up to 16 control ops until a note, rest, or end-of-track
        mov     bp, 16
.ev_loop:
        or      bp, bp
        jz      .next_ch
        dec     bp

        cmp     word [di + CH_BUF_REM], 0
        je      .track_end

        call    fetch_track_byte        ; AL = opcode
        cmp     al, 0xFF
        je      .track_end

        ; 0x00..0x5F: 2-byte Note (key, duration)
        cmp     al, 96
        jb      .ev_note

        ; 0x80: 2-byte Rest (0x80, duration)
        cmp     al, 0x80
        je      .ev_rest

        ; 0x81 reg val: Write OPN register
        cmp     al, 0x81
        je      .ev_write_reg

        ; 0x82 touch: Set channel touch
        cmp     al, 0x82
        je      .ev_set_touch

        ; 0x83 len: Set channel default length
        cmp     al, 0x83
        je      .ev_set_len

        ; 0x84 tempo: Set song tempo
        cmp     al, 0x84
        je      .ev_set_tempo

        ; 0x85 type off_lo off_hi seg_lo seg_hi: Set FM param block
        cmp     al, 0x85
        je      .ev_set_param_block

        ; 0x86 param val_lo val_hi: Write single FM param
        cmp     al, 0x86
        je      .ev_write_param

        ; 0x87 / 0x88: LFO ON / OFF
        cmp     al, 0x87
        je      .ev_lfo_on
        cmp     al, 0x88
        je      .ev_lfo_off

        ; Unknown opcode -> skip safely
        jmp     .ev_loop

.ev_note:
        mov     ah, al                  ; AH = key (0..95)
        ; Fetch 2nd byte: duration (fallback to CH_DEF_LEN if buffer ends or 0)
        mov     al, [di + CH_DEF_LEN]
        cmp     word [di + CH_BUF_REM], 0
        je      .note_have_dur
        push    ax
        call    fetch_track_byte
        mov     bl, al
        pop     ax
        or      bl, bl
        jz      .note_have_dur
        mov     al, bl
.note_have_dur:
        or      al, al
        jnz     .note_dur_ok
        mov     al, 1
.note_dur_ok:
        mov     [di + CH_CUR_DUR], al
        mov     [di + CH_STEP_CNT], al

        ; Sound note AH on channel CL
        push    ax
        push    cx
        push    di
        mov     al, cl
        call    channel_note_on
        pop     di
        pop     cx
        pop     ax

        ; Gate countdown = (dur * touch) >> 3 (0 if touch >= 8 for legato)
        cmp     byte [di + CH_TOUCH], 8
        jae     .note_legato
        xor     ah, ah
        mov     bl, [di + CH_TOUCH]
        mul     bl
        shr     ax, 1
        shr     ax, 1
        shr     ax, 1
        or      al, al
        jnz     .store_gate
        mov     al, 1
        jmp     .store_gate
.note_legato:
        xor     al, al
.store_gate:
        mov     [di + CH_GATE_CNT], al
        call    check_ch_callback
        jmp     .next_ch

.ev_rest:
        ; Fetch 2nd byte: rest duration (fallback to CH_DEF_LEN if 0 or end)
        mov     al, [di + CH_DEF_LEN]
        cmp     word [di + CH_BUF_REM], 0
        je      .rest_have_dur
        call    fetch_track_byte
        or      al, al
        jnz     .rest_have_dur
        mov     al, [di + CH_DEF_LEN]
.rest_have_dur:
        or      al, al
        jnz     .rest_dur_ok
        mov     al, 1
.rest_dur_ok:
        mov     [di + CH_LAST_NOTE], byte 0x80
        mov     [di + CH_CUR_DUR], al
        mov     [di + CH_STEP_CNT], al
        mov     byte [di + CH_GATE_CNT], 0
        push    cx
        push    di
        mov     al, cl
        call    channel_note_off
        pop     di
        pop     cx
        call    check_ch_callback
        jmp     .next_ch

.ev_write_reg:
        cmp     word [di + CH_BUF_REM], 2
        jb      .track_end
        call    fetch_track_byte
        mov     dl, al                  ; reg
        call    fetch_track_byte
        mov     bl, al                  ; val
        mov     al, dl
        push    cx
        push    di
        call    sync_ssg_vol_from_reg
        call    opn_write_reg
        pop     di
        pop     cx
        jmp     .ev_loop

.ev_set_touch:
        cmp     word [di + CH_BUF_REM], 1
        jb      .track_end
        call    fetch_track_byte
        cmp     al, 1
        jae     .t_max
        mov     al, 1
.t_max:
        cmp     al, 8
        jbe     .t_ok
        mov     al, 8
.t_ok:
        mov     [di + CH_TOUCH], al
        jmp     .ev_loop

.ev_set_len:
        cmp     word [di + CH_BUF_REM], 1
        jb      .track_end
        call    fetch_track_byte
        or      al, al
        jnz     .l_ok
        mov     al, 0x30
.l_ok:
        mov     [di + CH_DEF_LEN], al
        jmp     .ev_loop

.ev_set_tempo:
        cmp     word [di + CH_BUF_REM], 1
        jb      .track_end
        call    fetch_track_byte
        mov     bl, al
        push    cx
        push    di
        call    set_tempo_internal
        pop     di
        pop     cx
        jmp     .ev_loop

.ev_set_param_block:
        cmp     word [di + CH_BUF_REM], 5
        jb      .track_end
        call    fetch_track_byte
        mov     dl, al                  ; DL = type (0=word, 1=byte)
        call    fetch_track_byte
        mov     bl, al                  ; off_lo
        call    fetch_track_byte
        mov     bh, al                  ; off_hi
        push    bx                      ; save block offset
        call    fetch_track_byte
        mov     bl, al                  ; seg_lo
        call    fetch_track_byte
        mov     bh, al                  ; seg_hi -> BX = block segment
        pop     si                      ; SI = block offset
        cmp     cl, 3
        jae     .ev_loop
        push    cx
        push    di
        push    es
        mov     es, bx
        mov     al, cl
        call    load_param_block_from_es_si
        pop     es
        pop     di
        pop     cx
        jmp     .ev_loop

.ev_write_param:
        cmp     word [di + CH_BUF_REM], 3
        jb      .track_end
        call    fetch_track_byte
        mov     bl, al                  ; param index
        call    fetch_track_byte
        mov     dl, al                  ; val_lo
        call    fetch_track_byte        ; val_hi
        cmp     cl, 3
        jae     .ev_loop
        cmp     bl, VOICE_PARAM_COUNT
        jae     .ev_loop
        push    cx
        push    di
        mov     al, cl
        call    write_single_fm_param
        pop     di
        pop     cx
        jmp     .ev_loop

.ev_lfo_on:
        mov     al, 1
        shl     al, cl
        or      [WA_LFO_MASK], al
        jmp     .ev_loop

.ev_lfo_off:
        mov     al, 1
        shl     al, cl
        not     al
        and     [WA_LFO_MASK], al
        jmp     .ev_loop

.track_end:
        mov     byte [di + CH_ACTIVE], 0
        mov     byte [di + CH_BUSY], 0
        mov     byte [di + CH_STEP_CNT], 0
        mov     byte [di + CH_GATE_CNT], 0
        mov     al, 1
        shl     al, cl
        not     al
        and     [WA_ACTIVE_MASK], al
        push    cx
        push    di
        mov     al, cl
        call    channel_note_off
        pop     di
        pop     cx
        call    check_ch_callback

.next_ch:
        add     di, CH_STRIDE
        inc     cx
        cmp     cx, 6
        jb      .ch_loop
        pop     bp
        ret

; =============================================================================
; Helper: Check Per-Channel AH=1Dh Callback Threshold (CL = ch 0..5, DI = block)
; =============================================================================
check_ch_callback:
        push    ax
        push    bx
        push    si
        mov     al, cl
        mov     bl, CH_CB_STRIDE
        mul     bl
        mov     si, WA_CH_CB_BASE
        add     si, ax
        mov     ax, [si + CH_CB_CTRL]
        test    ah, 0x80                ; Bit 15 = callback enabled?
        jz      .done
        cmp     word [si + CH_CB_SEG], 0
        je      .done
        and     ah, 0x7F                ; AX = byte threshold
        cmp     [di + CH_BUF_REM], ax
        ja      .done
        mov     al, 1
        shl     al, cl
        or      [WA_CB_PEND], al
.done:
        pop     si
        pop     bx
        pop     ax
        ret

; =============================================================================
; Helper: Fetch One Byte from Channel Buffer [DI] -> AL (Ring or Direct Mode)
; =============================================================================
fetch_track_byte:
        push    bx
        push    si
        push    es

        mov     bx, [di + CH_READ_POS]
        cmp     word [di + CH_RING_SIZE], 0
        je      .fetch_direct

        ; Ring buffer mode: read [CH_RING_SEG : CH_RING_OFF + CH_READ_POS]
        mov     es, [di + CH_RING_SEG]
        mov     si, [di + CH_RING_OFF]
        add     si, bx
        mov     al, [es:si]
        inc     bx
        cmp     bx, [di + CH_RING_SIZE]
        jb      .store_pos
        xor     bx, bx
        jmp     .store_pos

.fetch_direct:
        ; Direct buffer mode: read [CH_WRITE_POS(seg) : CH_DIRECT_BASE + CH_READ_POS]
        mov     es, [di + CH_WRITE_POS]
        mov     si, [di + CH_DIRECT_BASE]
        add     si, bx
        mov     al, [es:si]
        inc     bx

.store_pos:
        mov     [di + CH_READ_POS], bx
        dec     word [di + CH_BUF_REM]

        pop     es
        pop     si
        pop     bx
        ret

; =============================================================================
; Helper: Stop Playback, Silence All 6 Channels, Stop Timer B, Mask IRQ
; =============================================================================
stop_playback_internal:
        mov     byte [WA_PLAYING], 0
        mov     byte [WA_ACTIVE_MASK], 0
        mov     al, 0x27
        mov     bl, 0x30
        call    opn_write_reg
        call    mask_opn_irq
        xor     cx, cx
        mov     di, WA_CH_BASE
.sil_loop:
        mov     byte [di + CH_ACTIVE], 0
        mov     byte [di + CH_BUSY], 0
        mov     byte [di + CH_STEP_CNT], 0
        mov     byte [di + CH_GATE_CNT], 0
        mov     al, cl
        push    cx
        push    di
        call    channel_note_off
        pop     di
        pop     cx
        add     di, CH_STRIDE
        inc     cx
        cmp     cx, 6
        jb      .sil_loop
        ret

; =============================================================================
; Helper: Channel Note On (AL = ch 0..5, AH = key 0..95)
; Standard PC-98 note mapping:
;   key = 0 (O1 C = 32.70 Hz), 36 / 0x24 (O4 C = 261.63 Hz),
;   45 / 0x2D (O4 A = 440.00 Hz), 95 / 0x5F (O8 B)
; =============================================================================
channel_note_on:
        push    bx
        push    cx
        push    dx
        push    si
        push    di

        mov     cl, al                  ; CL = ch
        call    get_ch_ptr              ; DI = channel struct
        mov     [di + CH_LAST_NOTE], ah
        mov     byte [di + CH_KEY_ON], 0xFF

        ; Divide key (0..95) by 12 -> AL = oct (0..7 = O1..O8), AH = semi (0..11)
        mov     al, ah
        xor     ah, ah
        mov     bl, 12
        div     bl                      ; AL = oct (0..7), AH = semitone (0..11)
        mov     dl, al                  ; DL = oct (0..7)
        mov     bl, ah
        xor     bh, bh
        shl     bx, 1                   ; BX = semitone * 2

        cmp     cl, 3
        jae     .ssg_note_on

        ; --- FM Channel (0..2) ---
        ; Key-off first for clean re-trigger
        mov     al, 0x28
        push    bx
        mov     bl, cl
        call    opn_write_reg
        pop     bx

        ; YM2203 block = min(oct + 1, 7) -> O4 (oct=3) uses block=4 (A4 = 440.10 Hz)
        inc     dl
        cmp     dl, 7
        jbe     .fm_blk_ok
        mov     dl, 7
.fm_blk_ok:
        mov     si, [cs:SB(fm_fnum_table) + bx] ; SI = 11-bit F-Number
        ; High byte: reg (0xA4 + ch) = (block << 3) | (F-Num >> 8)
        mov     al, dl
        shl     al, 1
        shl     al, 1
        shl     al, 1
        mov     bx, si
        or      al, bh
        mov     bl, al
        mov     al, 0xA4
        add     al, cl
        call    opn_write_reg

        ; Low byte: reg (0xA0 + ch) = F-Num & 0xFF
        mov     bx, si
        mov     al, 0xA0
        add     al, cl
        call    opn_write_reg

        ; Key-On all 4 operators: reg 0x28 = 0xF0 | ch
        mov     al, 0x28
        mov     bl, 0xF0
        or      bl, cl
        call    opn_write_reg
        jmp     .note_on_done

.ssg_note_on:
        ; --- SSG Channel (3..5 -> ssg_ch 0..2) ---
        ; O1 (oct=0) uses ssg_tp_b1_table[semi] >> 0; O4 (oct=3) uses >> 3 (A4 = 440.99 Hz)
        sub     cl, 3                   ; CL = ssg_ch (0..2)
        mov     ax, [cs:SB(ssg_tp_b1_table) + bx]
        or      dl, dl
        jz      .ssg_write_tp
        push    cx
        mov     cl, dl
        shr     ax, cl
        pop     cx
        or      ax, ax
        jnz     .ssg_write_tp
        mov     ax, 1
.ssg_write_tp:
        ; Write Fine Tune (reg ssg_ch*2) and Coarse Tune (reg ssg_ch*2 + 1)
        mov     si, ax
        mov     al, cl
        shl     al, 1
        mov     bx, si
        call    opn_write_reg
        inc     al
        mov     bl, bh
        and     bl, 0x0F
        call    opn_write_reg

        ; Preserve user/MML mixer configuration in reg 0x07 (do not clobber
        ; noise-only channels!). Only auto-enable tone if BOTH tone (1<<ch)
        ; and noise (8<<ch) are currently disabled for this SSG channel.
        mov     al, 0x07
        call    opn_read_reg
        mov     al, 0x09                ; bit0=tone_dis, bit3=noise_dis
        shl     al, cl
        mov     ah, bl
        and     ah, al
        cmp     ah, al                  ; Both tone and noise disabled?
        jne     .ssg_mixer_ok
        mov     al, 1
        shl     al, cl
        not     al
        and     bl, al                  ; Enable tone for this channel
        or      bl, 0x80                ; Keep Port B output
        and     bl, 0xBF                ; Keep Port A input
        mov     al, 0x07
        call    opn_write_reg
.ssg_mixer_ok:

        ; Set SSG volume / hardware envelope enable (reg 0x08 + ssg_ch).
        ; Preserve bit 4 (hardware envelope enable) and bits 3..0 (volume).
        mov     al, 0x08
        add     al, cl
        mov     bl, [di + CH_SSG_VOL]
        and     bl, 0x1F
        call    opn_write_reg

        ; If hardware envelope mode (bit 4) is active, re-trigger envelope
        ; shape register 0x0D from shadow so each new note restarts envelope.
        test    bl, 0x10
        jz      .note_on_done
        mov     bl, [WA_REG_SHADOW + 0x0D]
        mov     al, 0x0D
        call    opn_write_reg

.note_on_done:
        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        ret

; =============================================================================
; Helper: Channel Note Off (AL = ch 0..5)
; =============================================================================
channel_note_off:
        push    bx
        push    di
        cmp     al, 6
        jae     .off_done
        call    get_ch_ptr
        mov     byte [di + CH_KEY_ON], 0
        cmp     al, 3
        jae     .ssg_off
        ; FM Key-Off: reg 0x28 = ch
        mov     bl, al
        mov     al, 0x28
        call    opn_write_reg
        jmp     .off_done
.ssg_off:
        ; SSG Mute: reg 0x08 + (ch - 3) = 0
        add     al, (0x08 - 3)
        xor     bl, bl
        call    opn_write_reg
.off_done:
        pop     di
        pop     bx
        ret

; =============================================================================
; Helper: Set Tempo (BL = BPM; 0 -> 120) & Write OPN Timer B Reload (0x26)
; Formula: Timer B tick = 1152 * (256 - NB) / 3,993,600 s.
; For 48 ticks/quarter note: (256 - NB) = round(4333 / BPM), clamped 1..255.
; =============================================================================
set_tempo_internal:
        push    ax
        push    bx
        push    dx

        or      bl, bl
        jnz     .have_bpm
        mov     bl, 120
.have_bpm:
        mov     [WA_TEMPO], bl

        mov     ax, 4333
        xor     dx, dx
        xor     bh, bh
        div     bx
        cmp     ax, 1
        jae     .chk_hi
        mov     ax, 1
.chk_hi:
        cmp     ax, 255
        jbe     .calc_nb
        mov     ax, 255
.calc_nb:
        mov     bx, 256
        sub     bx, ax
        mov     [WA_TIMER_B_VAL], bl
        mov     al, 0x26
        call    opn_write_reg

        pop     dx
        pop     bx
        pop     ax
        ret

; =============================================================================
; Helper: Load Default Clean-Room FM Voice into Channel AL (0..2)
; =============================================================================
load_default_fm_voice:
        push    ax
        push    cx
        push    si
        push    di
        call    get_voice_ptr
        mov     si, SB(default_fm_voice)
        mov     cx, VOICE_PARAM_COUNT
.copy_def:
        mov     bl, [cs:si]
        mov     [di], bl
        inc     si
        inc     di
        loop    .copy_def
        call    apply_fm_voice
        pop     di
        pop     si
        pop     cx
        pop     ax
        ret

; =============================================================================
; Helper: Load PC-98 FM Voice Block from ES:SI into FM Channel AL (0..2)
; Input: AL = ch (0..2), ES:SI = source, DL = 0(word stride 50-entry V%(4,9)) /
;                                             1(byte stride 51-byte ROM block)
; Note : In the 51-byte canonical/ROM layout (DL=1), indices [20..21] hold two
;        padding bytes before SL [22..25]. In N88-BASIC's 5x10 word array
;        DIM V%(4,9) (DL=0, 50 words), there is only one header word at [20]
;        before SL [21..24], so insert 0 at canonical index 21 when DL == 0.
; =============================================================================
load_param_block_from_es_si:
        push    ax
        push    bx
        push    cx
        push    si
        push    di
        call    get_voice_ptr
        or      dl, dl
        jnz     .copy_bytes

        ; Word-stride 50-word V%(4,9) block: [0..20] -> [0..20], 0 -> [21], [21..49] -> [22..50]
        mov     cx, 21
.copy_w1:
        mov     bl, [es:si]
        mov     [di], bl
        add     si, 2
        inc     di
        loop    .copy_w1
        mov     byte [di], 0
        inc     di
        mov     cx, (VOICE_PARAM_COUNT - 22) ; 29 words ([21..49] -> [22..50])
.copy_w2:
        mov     bl, [es:si]
        mov     [di], bl
        add     si, 2
        inc     di
        loop    .copy_w2
        jmp     short .apply

.copy_bytes:
        mov     cx, VOICE_PARAM_COUNT
.copy_b:
        mov     bl, [es:si]
        mov     [di], bl
        inc     si
        inc     di
        loop    .copy_b

.apply:
        call    apply_fm_voice
        pop     di
        pop     si
        pop     cx
        pop     bx
        pop     ax
        ret

; =============================================================================
; Helper: Write Single FM Parameter & Apply to OPN
; Input: AL = FM ch (0..2), BL = index (0..50), DL = value
; =============================================================================
write_single_fm_param:
        push    di
        call    get_voice_ptr
        push    bx
        xor     bh, bh
        add     di, bx
        mov     [di], dl
        pop     bx
        call    apply_fm_voice
        pop     di
        ret

; =============================================================================
; Helper: Apply Cached 51-Byte PC-98 FM Voice Block to YM2203 Registers
; PC-98 N88-BASIC / Sound BIOS 51-byte voice block layout:
;   [0]      : (FB << 3) | ALG        -> reg 0xB0 + ch
;   [1..4]   : Op1..4 AR (inverted)   -> hw_AR = 31 - val
;   [6..9]   : Op1..4 DR (inverted)   -> hw_DR = 31 - val
;   [11..14] : Op1..4 SR (inverted)   -> hw_SR = 31 - val
;   [16..19] : Op1..4 RR (inverted)   -> hw_RR = 15 - val
;   [22..25] : Op1..4 SL (inverted)   -> hw_SL = 15 - val
;   [27..30] : Op1..4 TL (inverted)   -> hw_TL = 127 - val
;   [32..35] : Op1..4 KS (0..3)       -> direct
;   [37..40] : Op1..4 ML (0..15)      -> direct
;   [42..45] : Op1..4 DT              -> bits 6..4 of reg 0x30+slot+ch
; =============================================================================
apply_fm_voice:
        push    ax
        push    bx
        push    cx
        push    dx
        push    si
        push    di

        mov     cl, al                  ; CL = ch (0..2)
        call    get_voice_ptr           ; DI = voice cache base

        ; 0xB0 + ch: (FB << 3) | ALG directly from [DI + 0]
        mov     bl, [di + 0]
        and     bl, 0x3F
        mov     al, 0xB0
        add     al, cl
        call    opn_write_reg

        xor     si, si                  ; SI = op index 0..3
.op_loop:
        mov     dl, [cs:SB(fm_slot_offset) + si] ; 0, 8, 4, 12
        add     dl, cl                           ; slot_off + ch

        ; 0x30 + slot + ch: (hw_DT << 4) | (ML & 0x0F)
        ; PC-98 DT is signed (-3..+3); YM2203 DT is 3-bit sign-magnitude:
        ;   0..+3 -> 0..3, -1..-3 -> 5..7 (negate & OR 0x04)
        mov     bl, [di + 42]           ; DT (signed i8: -3..+3)
        test    bl, 0x80
        jz      .dt_pos
        neg     bl                      ; -1->1, -2->2, -3->3
        and     bl, 0x03
        or      bl, 0x04                ; 5, 6, 7
        jmp     short .dt_shift
.dt_pos:
        and     bl, 0x07
.dt_shift:
        shl     bl, 1
        shl     bl, 1
        shl     bl, 1
        shl     bl, 1
        mov     al, [di + 37]           ; ML
        and     al, 0x0F
        or      bl, al
        mov     al, 0x30
        add     al, dl
        call    opn_write_reg

        ; 0x40 + slot + ch: hw_TL = (127 - TL) & 0x7F
        mov     bl, 127
        sub     bl, [di + 27]
        and     bl, 0x7F
        mov     al, 0x40
        add     al, dl
        call    opn_write_reg

        ; 0x50 + slot + ch: (KS << 6) | ((31 - AR) & 0x1F)
        mov     bl, [di + 32]           ; KS
        and     bl, 0x03
        ror     bl, 1
        ror     bl, 1                   ; bits 7..6
        mov     al, 31
        sub     al, [di + 1]            ; AR
        and     al, 0x1F
        or      bl, al
        mov     al, 0x50
        add     al, dl
        call    opn_write_reg

        ; 0x60 + slot + ch: (31 - DR) & 0x1F
        mov     bl, 31
        sub     bl, [di + 6]            ; DR
        and     bl, 0x1F
        mov     al, 0x60
        add     al, dl
        call    opn_write_reg

        ; 0x70 + slot + ch: (31 - SR) & 0x1F
        mov     bl, 31
        sub     bl, [di + 11]           ; SR
        and     bl, 0x1F
        mov     al, 0x70
        add     al, dl
        call    opn_write_reg

        ; 0x80 + slot + ch: (((15 - SL) & 0x0F) << 4) | ((15 - RR) & 0x0F)
        mov     bl, 15
        sub     bl, [di + 22]           ; SL
        and     bl, 0x0F
        shl     bl, 1
        shl     bl, 1
        shl     bl, 1
        shl     bl, 1
        mov     al, 15
        sub     al, [di + 16]           ; RR
        and     al, 0x0F
        or      bl, al
        mov     al, 0x80
        add     al, dl
        call    opn_write_reg

        inc     di
        inc     si
        cmp     si, 4
        jb      .op_loop

        pop     di
        pop     si
        pop     dx
        pop     cx
        pop     bx
        pop     ax
        ret

; =============================================================================
; Helper: Detect OPN IRQ from SSG Port A (reg 0x0E bits 7..6) & Hook IVT
; =============================================================================
detect_and_hook_irq:
        push    ax
        push    bx
        push    es

        ; Ensure Port A = input (bit6=0), Port B = output (bit7=1)
        mov     al, 0x07
        call    opn_read_reg
        or      bl, 0x80
        and     bl, 0xBF
        mov     al, 0x07
        call    opn_write_reg

        ; Read SSG Port A (reg 0x0E)
        mov     al, 0x0E
        call    opn_read_reg
        and     bl, 0xC0

        cmp     bl, 0x00
        je      .irq3
        cmp     bl, 0x40
        je      .irq13
        cmp     bl, 0x80
        je      .irq10
        ; 0xC0 -> IRQ12 (INT 14h, Slave PIC bit 4) — PC-9801-86 default
        mov     byte [WA_IRQ_NUM], 12
        mov     byte [WA_IRQ_VEC], 0x14
        mov     byte [WA_PIC_BIT], 0x10
        mov     byte [WA_PIC_SLAVE], 1
        jmp     .install_irq
.irq3:
        mov     byte [WA_IRQ_NUM], 3
        mov     byte [WA_IRQ_VEC], 0x0B
        mov     byte [WA_PIC_BIT], 0x08
        mov     byte [WA_PIC_SLAVE], 0
        jmp     .install_irq
.irq10:
        mov     byte [WA_IRQ_NUM], 10
        mov     byte [WA_IRQ_VEC], 0x12
        mov     byte [WA_PIC_BIT], 0x04
        mov     byte [WA_PIC_SLAVE], 1
        jmp     .install_irq
.irq13:
        mov     byte [WA_IRQ_NUM], 13
        mov     byte [WA_IRQ_VEC], 0x15
        mov     byte [WA_PIC_BIT], 0x20
        mov     byte [WA_PIC_SLAVE], 1

.install_irq:
        xor     ax, ax
        mov     es, ax
        mov     bl, [WA_IRQ_VEC]
        xor     bh, bh
        shl     bx, 1
        shl     bx, 1
        mov     word [es:bx], SB(opn_irq_handler)
        mov     word [es:bx + 2], cs

        pop     es
        pop     bx
        pop     ax
        ret

; =============================================================================
; Helpers: PIC Mask / Unmask / EOI & OPN Timer B Start
; =============================================================================
start_timer_b_and_unmask:
        push    ax
        push    bx
        mov     al, 0x26
        mov     bl, [WA_TIMER_B_VAL]
        call    opn_write_reg
        call    unmask_opn_irq
        mov     al, 0x27
        mov     bl, 0x3A                ; reset flags + Timer B IRQ enable + start
        call    opn_write_reg
        pop     bx
        pop     ax
        ret

unmask_opn_irq:
        push    ax
        mov     ah, [WA_PIC_BIT]
        not     ah
        cmp     byte [WA_PIC_SLAVE], 0
        jne     .unmask_slave
        in      al, PIC_M_IMR
        and     al, ah
        out     PIC_M_IMR, al
        out     IO_WAIT_PORT, al
        pop     ax
        ret
.unmask_slave:
        in      al, PIC_S_IMR
        and     al, ah
        out     PIC_S_IMR, al
        out     IO_WAIT_PORT, al
        ; Ensure master PIC cascade (IRQ7 = bit 7) is unmasked
        in      al, PIC_M_IMR
        and     al, 0x7F
        out     PIC_M_IMR, al
        out     IO_WAIT_PORT, al
        pop     ax
        ret

mask_opn_irq:
        push    ax
        mov     ah, [WA_PIC_BIT]
        cmp     byte [WA_PIC_SLAVE], 0
        jne     .mask_slave
        in      al, PIC_M_IMR
        or      al, ah
        out     PIC_M_IMR, al
        out     IO_WAIT_PORT, al
        pop     ax
        ret
.mask_slave:
        in      al, PIC_S_IMR
        or      al, ah
        out     PIC_S_IMR, al
        out     IO_WAIT_PORT, al
        pop     ax
        ret

send_pic_eoi:
        push    ax
        mov     al, 0x20
        cmp     byte [WA_PIC_SLAVE], 0
        je      .master_eoi
        out     PIC_S_CMD, al
        out     IO_WAIT_PORT, al
        ; Check Slave PIC ISR: only send Master EOI if no other Slave IRQ is in-service
        mov     al, 0x0B
        out     PIC_S_CMD, al
        out     IO_WAIT_PORT, al
        in      al, PIC_S_CMD
        or      al, al
        jnz     .eoi_done
        mov     al, 0x20
.master_eoi:
        out     PIC_M_CMD, al
        out     IO_WAIT_PORT, al
.eoi_done:
        pop     ax
        ret

; =============================================================================
; Helper: Sync Per-Channel CH_SSG_VOL When External Caller/MML Writes 0x08..0x0A
; Input: AL = OPN register number, BL = value written
; Preserves: AX, BX
; =============================================================================
sync_ssg_vol_from_reg:
        cmp     al, 0x08
        jb      .done
        cmp     al, 0x0A
        ja      .done
        push    ax
        push    bx
        push    di
        sub     al, 0x05                ; reg 0x08..0x0A -> channel 3..5
        call    get_ch_ptr
        and     bl, 0x1F                ; keep bit 4 (HW env) + bits 3..0 (vol)
        mov     [di + CH_SSG_VOL], bl
        pop     di
        pop     bx
        pop     ax
.done:
        ret

; =============================================================================
; Low-Level OPN (YM2203 / YM2608 26K Mode) Register Read / Write
; =============================================================================
opn_wait_ready:
        push    ax
        push    cx
        push    dx
        mov     dx, OPN_ADDR_PORT
        mov     cx, 0x1000
.wait_loop:
        in      al, dx
        test    al, 0x80
        jz      .ready
        loop    .wait_loop
.ready:
        pop     dx
        pop     cx
        pop     ax
        ret

opn_write_reg:
        push    ax
        push    bx
        push    dx
        push    si

        mov     si, ax
        and     si, 0x00FF
        mov     [WA_REG_SHADOW + si], bl

        call    opn_wait_ready
        mov     dx, OPN_ADDR_PORT
        out     dx, al
        out     IO_WAIT_PORT, al
        out     IO_WAIT_PORT, al

        call    opn_wait_ready
        mov     dx, OPN_DATA_PORT
        mov     al, bl
        out     dx, al
        out     IO_WAIT_PORT, al
        out     IO_WAIT_PORT, al

        pop     si
        pop     dx
        pop     bx
        pop     ax
        ret

opn_read_reg:
        push    ax
        push    dx
        push    si

        cmp     al, 0x10
        jb      .hw_read
        mov     si, ax
        and     si, 0x00FF
        mov     bl, [WA_REG_SHADOW + si]
        jmp     .read_done

.hw_read:
        call    opn_wait_ready
        mov     dx, OPN_ADDR_PORT
        out     dx, al
        out     IO_WAIT_PORT, al
        out     IO_WAIT_PORT, al
        mov     dx, OPN_DATA_PORT
        in      al, dx
        mov     bl, al

.read_done:
        pop     si
        pop     dx
        pop     ax
        ret

; =============================================================================
; Index Helpers
; =============================================================================
; get_ch_ptr: AL = ch (0..5) -> DI = WA_CH_BASE + ch * 32
get_ch_ptr:
        push    ax
        xor     ah, ah
        shl     ax, 1
        shl     ax, 1
        shl     ax, 1
        shl     ax, 1
        shl     ax, 1                   ; * 32
        add     ax, WA_CH_BASE
        mov     di, ax
        pop     ax
        ret

; get_voice_ptr: AL = FM ch (0..2) -> DI = WA_VOICE_BASE + ch * 52
get_voice_ptr:
        push    ax
        push    dx
        xor     ah, ah
        mov     dl, VOICE_STRIDE
        mul     dl
        add     ax, WA_VOICE_BASE
        mov     di, ax
        pop     dx
        pop     ax
        ret

; =============================================================================
; Clean-Room Constants & Tables (Derived from YM2203 3.9936 MHz Spec)
; =============================================================================

; YM2203 FM operator register slot offsets for Op1..Op4
fm_slot_offset:
        db      0, 8, 4, 12

; Equal-temperament FM F-Numbers (A4 = 440 Hz, OPN clock = 3.9936 MHz, Block 4)
fm_fnum_table:
        dw      0x026A, 0x028F, 0x02B6, 0x02DF  ; C,  C#, D,  D#
        dw      0x030B, 0x0339, 0x036A, 0x039E  ; E,  F,  F#, G
        dw      0x03D5, 0x0410, 0x044E, 0x048F  ; G#, A,  A#, B

; Equal-temperament SSG 12-bit Tone Periods for O1 (32.7..61.7 Hz, 124800 / Hz)
ssg_tp_b1_table:
        dw      0x0EE8, 0x0E12, 0x0D48, 0x0C89  ; C,  C#, D,  D#
        dw      0x0BD5, 0x0B2B, 0x0A8A, 0x09F3  ; E,  F,  F#, G
        dw      0x0964, 0x08DD, 0x085E, 0x07E6  ; G#, A,  A#, B

; Clean-room default FM voice (51 bytes in PC-98 N88-BASIC inverted parameter format)
; Alg 4 (Op1->Op2 + Op3->Op4), FB=5, fast attack, clean electric-piano envelope
default_fm_voice:
        db      (5 << 3) | 4                    ; [0]      FB=5, ALG=4
        db      0, 0, 0, 0, 0                   ; [1..5]   AR=31..31 (31-0), pad
        db      21, 23, 21, 23, 0               ; [6..10]  DR=10,8,10,8 (31-val), pad
        db      29, 29, 29, 29, 0               ; [11..15] SR=2,2,2,2 (31-val), pad
        db      8, 8, 8, 8, 0, 0                ; [16..21] RR=7,7,7,7 (15-val), pad*2
        db      11, 13, 11, 13, 0               ; [22..26] SL=4,2,4,2 (15-val), pad
        db      97, 113, 93, 113, 0             ; [27..31] TL=30,14,34,14 (127-val), pad
        db      1, 1, 1, 1, 0                   ; [32..36] KS=1,1,1,1, pad
        db      2, 1, 4, 1, 0                   ; [37..41] ML=2,1,4,1, pad
        db      0, 0, 3, 0, 0, 0, 0, 0, 0       ; [42..50] DT=0,0,3,0, pad*5
