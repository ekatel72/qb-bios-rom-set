; =============================================================================
; QB-BIOS System ROM - Fixed-Address Compatibility Tables (bios/tables.asm)
; =============================================================================
; Assembled into Section 3 (.bios_fd80, CS = 0xFD80, physical 0xFD800-0xFFFFF).
;
; Clean-room PC-9801 standard parameter tables placed at canonical BIOS offsets:
;   - FD80:0E00 (0xFE600): Keyboard scancode -> ASCII/Kana table (8 x 96 = 768 B)
;   - FD80:1AAF (0xFF2AF): FDD 2HD (1 MB) parameter table
;   - FD80:1AD7 (0xFF2D7): FDD 2DD (640 KB) parameter table
;
; Note: FD80:17C0 (0xFEFC0) lies in the unused 0xFF-padded gap between the
; keyboard table (ending at 0x1100) and F2HD table (starting at 0x1AAF).
; =============================================================================

; -----------------------------------------------------------------------------
; Pad to FD80:0E00 (0xFE600): Keyboard Translation Table (0x300 bytes)
; -----------------------------------------------------------------------------
%if ($ - $$) > OFF_KEY_TABLE
        %error "entry.asm exceeded OFF_KEY_TABLE (FD80:0E00)!"
%endif
        times   (OFF_KEY_TABLE - ($ - $$)) db 0xFF

; Standard PC-9801 8-layer x 96-key (0x00..0x5F) clean-room translation table:
;   Layer 0 (+0x000): Normal
;   Layer 1 (+0x060): Shift
;   Layer 2 (+0x0C0): CAPS
;   Layer 3 (+0x120): CAPS + Shift
;   Layer 4 (+0x180): KANA
;   Layer 5 (+0x1E0): KANA + Shift
;   Layer 6 (+0x240): GRPH
;   Layer 7 (+0x2A0): CTRL
key_trans_table:

; Layer 0: Normal (scancodes 0x00..0x5F)
        ; 0x00..0x0F: ESC, 1..0, -, ^, \, BS, TAB
        db      0x1B, '1',  '2',  '3',  '4',  '5',  '6',  '7'
        db      '8',  '9',  '0',  '-',  '^',  '\',  0x08, 0x09
        ; 0x10..0x1F: q..p, @, [, CR, a..d
        db      'q',  'w',  'e',  'r',  't',  'y',  'u',  'i'
        db      'o',  'p',  '@',  '[',  0x0D, 'a',  's',  'd'
        ; 0x20..0x2F: f..l, ;, :, ], z..n
        db      'f',  'g',  'h',  'j',  'k',  'l',  ';',  ':'
        db      ']',  'z',  'x',  'c',  'v',  'b',  'n',  'm'
        ; 0x30..0x3F: , . / \ SPC XFER ROLLUP ROLLDN INS DEL UP LEFT RIGHT DOWN HOME HELP
        db      ',',  '.',  '/',  '\',  ' ',  0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        ; 0x40..0x4F: Numpad (-, /, 7, 8, 9, *, 4, 5, 6, +, 1, 2, 3, =, 0, ,)
        db      '-',  '/',  '7',  '8',  '9',  '*',  '4',  '5'
        db      '6',  '+',  '1',  '2',  '3',  '=',  '0',  ','
        ; 0x50..0x5F: Numpad '.', NFER, VF1..VF5, etc.
        db      '.',  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00

; Layer 1: Shift (scancodes 0x00..0x5F)
        db      0x1B, '!',  '"',  '#',  '$',  '%',  '&',  0x27
        db      '(',  ')',  0x00, '=',  '~',  '|',  0x08, 0x09
        db      'Q',  'W',  'E',  'R',  'T',  'Y',  'U',  'I'
        db      'O',  'P',  '`',  '{',  0x0D, 'A',  'S',  'D'
        db      'F',  'G',  'H',  'J',  'K',  'L',  '+',  '*'
        db      '}',  'Z',  'X',  'C',  'V',  'B',  'N',  'M'
        db      '<',  '>',  '?',  '_',  ' ',  0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        db      '-',  '/',  '7',  '8',  '9',  '*',  '4',  '5'
        db      '6',  '+',  '1',  '2',  '3',  '=',  '0',  ','
        db      '.',  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00

; Layer 2: CAPS (letters uppercase, punctuation normal)
        db      0x1B, '1',  '2',  '3',  '4',  '5',  '6',  '7'
        db      '8',  '9',  '0',  '-',  '^',  '\',  0x08, 0x09
        db      'Q',  'W',  'E',  'R',  'T',  'Y',  'U',  'I'
        db      'O',  'P',  '@',  '[',  0x0D, 'A',  'S',  'D'
        db      'F',  'G',  'H',  'J',  'K',  'L',  ';',  ':'
        db      ']',  'Z',  'X',  'C',  'V',  'B',  'N',  'M'
        db      ',',  '.',  '/',  0x00, ' ',  0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        db      '-',  '/',  '7',  '8',  '9',  '*',  '4',  '5'
        db      '6',  '+',  '1',  '2',  '3',  '=',  '0',  ','
        db      '.',  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00

; Layer 3: CAPS + Shift (letters lowercase, punctuation shifted)
        db      0x1B, '!',  '"',  '#',  '$',  '%',  '&',  0x27
        db      '(',  ')',  0x00, '=',  '~',  '|',  0x08, 0x09
        db      'q',  'w',  'e',  'r',  't',  'y',  'u',  'i'
        db      'o',  'p',  '`',  '{',  0x0D, 'a',  's',  'd'
        db      'f',  'g',  'h',  'j',  'k',  'l',  '+',  '*'
        db      '}',  'z',  'x',  'c',  'v',  'b',  'n',  'm'
        db      '<',  '>',  '?',  '_',  ' ',  0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        db      '-',  '/',  '7',  '8',  '9',  '*',  '4',  '5'
        db      '6',  '+',  '1',  '2',  '3',  '=',  '0',  ','
        db      '.',  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00

; Layer 4: KANA (JIS Kana layout in half-width Hankaku Katakana 0xA1..0xDF)
        db      0x1B, 0xC7, 0xCC, 0xB1, 0xB3, 0xB4, 0xB5, 0xD4
        db      0xD5, 0xD6, 0xDC, 0xCE, 0xCD, 0xB0, 0x08, 0x09
        db      0xC0, 0xC3, 0xB2, 0xBD, 0xB6, 0xDD, 0xC5, 0xC6
        db      0xD7, 0xBE, 0xDE, 0xDF, 0x0D, 0xC1, 0xC4, 0xBC
        db      0xCA, 0xB7, 0xB8, 0xCF, 0xC9, 0xD8, 0xDA, 0xB9
        db      0xD1, 0xC2, 0xBB, 0xBF, 0xCB, 0xBA, 0xD0, 0xD3
        db      0xC8, 0xD9, 0xD2, 0xDB, ' ',  0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        db      '-',  '/',  '7',  '8',  '9',  '*',  '4',  '5'
        db      '6',  '+',  '1',  '2',  '3',  '=',  '0',  ','
        db      '.',  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00

; Layer 5: KANA + Shift (small kana & JIS punctuation)
        db      0x1B, 0xC7, 0xCC, 0xA7, 0xA9, 0xAA, 0xAB, 0xAC
        db      0xAD, 0xAE, 0xA6, 0xCE, 0xCD, 0xB0, 0x08, 0x09
        db      0xC0, 0xC3, 0xA8, 0xBD, 0xB6, 0xDD, 0xC5, 0xC6
        db      0xD7, 0xBE, 0xDE, 0xA2, 0x0D, 0xC1, 0xC4, 0xBC
        db      0xCA, 0xB7, 0xB8, 0xCF, 0xC9, 0xD8, 0xDA, 0xB9
        db      0xA3, 0xAF, 0xBB, 0xBF, 0xCB, 0xBA, 0xD0, 0xD3
        db      0xA4, 0xA1, 0xA5, 0xDB, ' ',  0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        db      '-',  '/',  '7',  '8',  '9',  '*',  '4',  '5'
        db      '6',  '+',  '1',  '2',  '3',  '=',  '0',  ','
        db      '.',  0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00

; Layer 6: GRPH (placeholder zeros — expanded as needed in Phase 5)
        times   96 db 0x00

; Layer 7: CTRL (ASCII control codes 0x01..0x1F)
        db      0x1B, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x1E, 0x1C, 0x08, 0x09
        db      0x11, 0x17, 0x05, 0x12, 0x14, 0x19, 0x15, 0x09
        db      0x0F, 0x10, 0x00, 0x1B, 0x0D, 0x01, 0x13, 0x04
        db      0x06, 0x07, 0x08, 0x0A, 0x0B, 0x0C, 0x00, 0x00
        db      0x1D, 0x1A, 0x18, 0x03, 0x16, 0x02, 0x0E, 0x0D
        db      0x00, 0x00, 0x00, 0x1F, ' ',  0x00, 0x00, 0x00
        db      0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00
        times   32 db 0x00

key_trans_table_end:
%if (key_trans_table_end - key_trans_table) != 0x300
        %error "key_trans_table must be exactly 0x300 (768) bytes!"
%endif

; -----------------------------------------------------------------------------
; Pad to FD80:1AAF (0xFF2AF): FDD 2HD (1 MB) Parameter Table
; -----------------------------------------------------------------------------
%if ($ - $$) > OFF_F2HD_TABLE
        %error "tables.asm exceeded OFF_F2HD_TABLE (FD80:1AAF)!"
%endif
        times   (OFF_F2HD_TABLE - ($ - $$)) db 0xFF

; Standard uPD765A 2HD timing & sector format table (40 bytes: 1AAF..1AD6)
; Fields per entry (clean-room standard uPD765A specification):
;   Specify SRT/HUT, HLT/ND, Motor settle, N=0..3 (EOT, GPL, DTL, Format GPL)
f2hd_param_table:
        db      0xCF, 0x02              ; Specify bytes (SRT/HUT, HLT/ND=DMA)
        db      0x00, 0x08, 0x00, 0x00  ; Motor/step timing
        ; N=0 (128B): EOT=26, GPL=0x07, DTL=0x80, FmtGPL=0x1B
        db      0x1A, 0x07, 0x80, 0x1B
        ; N=1 (256B): EOT=16, GPL=0x0E, DTL=0xFF, FmtGPL=0x36
        db      0x10, 0x0E, 0xFF, 0x36
        ; N=2 (512B): EOT=15, GPL=0x1B, DTL=0xFF, FmtGPL=0x54
        db      0x0F, 0x1B, 0xFF, 0x54
        ; N=3 (1024B): EOT=8, GPL=0x35, DTL=0xFF, FmtGPL=0x74
        db      0x08, 0x35, 0xFF, 0x74
        ; Reserve remaining bytes up to FD80:1AD7 (40 bytes total)
        times   (OFF_F2DD_TABLE - OFF_F2HD_TABLE - ($ - f2hd_param_table)) db 0x00

; -----------------------------------------------------------------------------
; FD80:1AD7 (0xFF2D7): FDD 2DD (640 KB) Parameter Table
; -----------------------------------------------------------------------------
%if ($ - $$) != OFF_F2DD_TABLE
        %error "f2dd_param_table misaligned: expected FD80:1AD7!"
%endif

f2dd_param_table:
        db      0xCF, 0x02              ; Specify bytes (SRT/HUT, HLT/ND=DMA)
        db      0x00, 0x08, 0x00, 0x00  ; Motor/step timing
        ; N=0 (128B): EOT=16, GPL=0x07, DTL=0x80, FmtGPL=0x1B
        db      0x10, 0x07, 0x80, 0x1B
        ; N=1 (256B): EOT=16, GPL=0x0E, DTL=0xFF, FmtGPL=0x36
        db      0x10, 0x0E, 0xFF, 0x36
        ; N=2 (512B): EOT=8,  GPL=0x2A, DTL=0xFF, FmtGPL=0x50
        db      0x08, 0x2A, 0xFF, 0x50
        ; N=3 (1024B): EOT=4, GPL=0x35, DTL=0xFF, FmtGPL=0x74
        db      0x04, 0x35, 0xFF, 0x74
        times   (40 - ($ - f2dd_param_table)) db 0x00
