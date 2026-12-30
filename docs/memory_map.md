# QB-BIOS Rom Set — メモリマップ・ROM 固定アドレス・ワークエリア仕様

本書は、クリーンルーム実装の PC-9801VX/UX 互換 ROM セット「QB-BIOS Rom Set」の
物理アドレス配置、ROM 内部の固定互換オフセット、および BIOS ワークエリア仕様をまとめた技術リファレンスです。

---

## 1. ROM 4 種のサイズと物理アドレス配置

| ファイル | サイズ (バイト / Hex) | PC-98 物理アドレス | 用途 |
|---|---:|---|---|
| `qb_font.rom` | 288,768 (`0x46800`) | CG-ROM ウィンドウ (`0xA4000`) / ポート `0xA1`–`0xA9` | ANK 8x8 / 8x16, JIS 第1・第2水準漢字, NEC 拡張文字 (V98 形式) |
| `qb_sound.rom` | 16,384 (`0x04000`) | `0xCC000` – `0xCFFFF` | PC-9801-26K / 86 互換 Sound BIOS (`INT D2h`) |
| `qb_itf.rom` | 32,768 (`0x08000`) | `0xF8000` – `0xFFFFF` (ITF バンク ON 時) | リセット初期化・メモリ検査・BIOS バンク切替 |
| `qb_bios.rom` | 98,304 (`0x18000`) | `0xE8000` – `0xFFFFF` (ITF バンク OFF 時) | システム BIOS 本体 (`INT 00h`–`1Fh`) + BASIC 代替領域 |

---

## 2. `qb_font.rom` (V98 形式, `0x46800` bytes)

| オフセット | サイズ | 内容 |
|---|---:|---|
| `0x00000` – `0x007FF` | 2,048 B | ANK 8x8 (`0x00`..`0xFF`, 各 8 B) — 美咲フォント + 独自 PC-98 半角記号 |
| `0x00800` – `0x00FFF` | 2,048 B | ANK 8x16 (`0x00`..`0x7F`, 各 16 B) — 東雲 8x16 |
| `0x01000` – `0x017FF` | 2,048 B | ANK 8x16 (`0x80`..`0xFF`, 各 16 B) — 東雲半角カナ + 独自 PC-98 半角罫線/記号 |
| `0x01800` – `0x467FF` | 282,624 B | 16x16 全角 (92 区 × 96 点 × 32 B; 前半 16 B=左半分 / 後半 16 B=右半分) |

- 漢字オフセット式: `0x1800 + (0x60 * 32 * (ku - 1)) + (32 * (ten - 0x20))` (`ku = 0x01..0x5C`, `ten = 0x20..0x7F`)
- 外字領域 (`ku = 0x56..0x57`) は 0 埋め（実行時は CG-RAM 外字が上書き）。

---

## 3. `qb_sound.rom` (`0xCC000` – `0xCFFFF`, `0x4000` bytes)

| ROM オフセット | セグメント:オフセット | 役割 |
|---|---|---|
| `+0x0000` | `CC00:0000` | N88-BASIC(86) 拡張初期化エントリ (`CALL FAR` 復帰: `INT D2h` 登録 + `RETF`) |
| `+0x2E00` | `CEE0:0000` | Sound BIOS ヘッダ (`01 00 00 00 D2 00 08 00`) |
| `+0x2E08` | `CEE0:0008` | `INT D2h` Sound BIOS エントリ (OPN ポート `0x0188`/`0x018A`, Timer B シーケンサ, `IRET` 復帰) |

- `+0x0009` に C-Bus 拡張 ROM の `55 AA` シグネチャは配置しません（`0xD0000`–`0xDFFFF` スキャンとは別系統）。

---

## 4. `qb_itf.rom` (`0xF8000` – `0xFFFFF`, `0x8000` bytes)

| ROM オフセット | セグメント:オフセット | 役割 |
|---|---|---|
| `+0x0000` | `F800:0000` | ITF メインエントリ (シャットダウン判定 / HW 初期化 / RAM・拡張メモリ検査 / ピポ音 / トランポリン生成) |
| `+0x7FF0` | `FFFF:0000` | ハードウェアリセットベクタ (`JMP FAR F800:0000`) |

### ITF → BIOS バンク切替トランポリン (`0000:04F8`)

`qb_itf.rom` は `0000:04F8` に以下を書き込み、FAR JMP で ITF バンクを閉じて `qb_bios.rom` へ遷移します:

- 通常起動時: `OUT DX, AL` (`DX=043Dh, AL=12h`) → `JMP FAR FD80:0002`
- 外部からの `SHUT0=0` シャットダウン復帰パススルー時: `OUT DX, AL` (`DX=043Dh, AL=12h`) → `JMP FAR FFFF:0000`

---

## 5. `qb_bios.rom` (`0xE8000` – `0xFFFFF`, `0x18000` bytes)

### セクション構成

| セクション | ROM オフセット | 物理アドレス | CS 基準 | 内容 |
|---|---|---|---|---|
| `.basic_area` | `0x00000` – `0x00FFF` | `0xE8000` – `0xE8FFF` | `E800h` | `INT 1Eh` ブート失敗画面 / クリーンヘッダ / 55B プレースホルダ |
| `.lio_area` | `0x01000` – `0x07FFF` | `0xE9000` – `0xEFFFF` | `E900h` | クリーンルーム PC-9801 グラフィック LIO 本体 (`INT A0h`–`AFh`, `INT CEh`, 28 KB 枠) |
| `.basic_tail` | `0x08000` – `0x0FFFF` | `0xF0000` – `0xF7FFF` | `F000h` | 4 KB 擬似乱数テーブル (`F000:0000`) / 未使用 `0xFF` (`F400:0000`, `F520:018E` 保護) |
| `.bios_f800` | `0x10000` – `0x157FF` | `0xF8000` – `0xFD7FF` | `F800h` | IRQ ハンドラ, `INT 18h/19h/1Ah/1Bh/1Ch/1Fh`, 拡張 ROM スキャン, ブートローダ, LIO ベクタテーブル + トランポリン |
| `.bios_fd80` | `0x15800` – `0x17FFF` | `0xFD800` – `0xFFFFF` | `FD80h` | BIOS エントリ, IVT/ワークエリア初期化, キーテーブル, FDD パラメータテーブル, リセットベクタ |

### 固定互換オフセット一覧

| ROM オフセット | セグメント:オフセット | 物理アドレス | 仕様 / 互換理由 |
|---|---|---|---|
| `0x00000` | `E800:0000` | `0xE8000` | `INT 1Eh` ブート失敗メッセージ表示ルーチン (MSW 保護付き) |
| `0x00200` | `E800:0200` | `0xE8200` | クリーンルーム識別文字列 `"QB-BIOS ROM SET"` |
| `0x00DD8` | `E800:0DD8` | `0xE8DD8` | 55 文字プレースホルダ (`<-- Copyright is here ...>` + CRLF + NUL)。NEC 著作権文字列は非収録 |
| `0x01000` – `0x07FFF` | `E900:0000` – `E900:6FFF` | `0xE9000` – `0xEFFFF` | グラフィック LIO 本体 (`bios/lio_common.asm`, `lio_core.asm`, `lio_circle_paint.asm`, `lio_bitblt.asm`)。ワークエリアは呼び出し側 `DS:0620h..063Fh` |
| `0x08000` – `0x08FFF` | `F000:0000` – `F000:0FFF` | `0xF0000` – `0xF0FFF` | 4 KB クリーンルーム決定論的 xorshift32 擬似乱数テーブル（非実行データ）。ROM バイト列を乱数/BEEP ノイズ源として読むゲーム（例: 獣神ローガス）互換用。コード非配置のため外部パッチ上書きとも衝突しない |
| `0x0C000` / `0x0D38E` / `0x16FC0` | `F400:0000` / `F520:018E` / `FD80:17C0` | 各左記 | 既存チェック対象オフセット。コード衝突を避けるため未使用 `0xFF` 予約 |
| `0x11900` | `F800:1900` (`F990:0000`) | `0xF9900` | PC-98 LIO ベクタテーブルヘッダ (件数 17: `INT A0h`–`AFh`, `INT CEh`) + 17 本の 5B `JMP FAR E900:lio_xxx` トランポリン (`+0x48..0x9C`) |
| `0x15800` | `FD80:0000` | `0xFD800` | 2 バイト `NOP` フォールスルー (`FD80:0000` / `FD80:0002` 両対応) |
| `0x15802` | `FD80:0002` | `0xFD802` | 標準 ITF → BIOS 起動エントリ & 80286 `SHUT0=0` 復帰判定 |
| `0x16600` | `FD80:0E00` | `0xFE600` | 8 レイヤ × 96 キー変換テーブル (`0x300` bytes) |
| `0x172AF` | `FD80:1AAF` | `0xFF2AF` | FDD 2HD (1 MB) パラメータテーブル (40 bytes) |
| `0x172D7` | `FD80:1AD7` | `0xFF2D7` | FDD 2DD (640 KB) パラメータテーブル (40 bytes) |
| `0x17FC0` | `FD80:27C0` | `0xFFFC0` | `"QB-BIOS SYSTEM ROM v0.1 (CLEAN-ROOM)"` |
| `0x17FF0` | `FFFF:0000` | `0xFFFF0` | `JMP FAR FD80:0000` + ビルド日付 |

---

## 6. 重要 ABI 規約

1. **`INT 1Ah` フック互換 (`bios/int1a_prt_cmt.asm`)**:
   - `MEMB_BIOS_FLAG0` (`0000:0500`) bit 0 が 1 の場合、NEC MS-DOS 3.3D / 5.00A の `IO.SYS` は
     `STI; PUSH DS; PUSH DX; JMP FAR orig_seg:(orig_off + 0x19)` でプリンタ BIOS へ直接フックします。
   - そのため `int1a_handler + 0x00` は `FB 1E 52` (`STI; PUSH DS; PUSH DX`) で開始し、
     `int1a_handler + 0x19` にプリンタ BIOS エントリを配置しています。
2. **`INT 1Bh` 拡張 ROM 委譲 (`bios/int1b_disk.asm`)**:
   - `0000:04B0 + (AL >> 4)` が非 0 のデバイス (例: `0x80` SASI HDD → `0xD0`) に対しては、
     PC-98 標準の 9 ワードスタックフレーム (`DS, SI, DI, ES, BP, DX, CX, BX, AX`) を積み、
     `BP == SP` で `JMP FAR seg:0018` へ委譲します。
   - FDD 単一セクタ転送が 64 KB DMA 境界をまたぐ場合は、ポート `0x29` を Mode 3 (`ch | 0x0C`, 1 MB リニアキャリー) に切り替えて転送し、完了後に 64 KB モードへ復帰します。
3. **`INT 1Fh AH=90h` プロテクトモード転送 (`bios/int1f_ext.asm`)**:
   - 80286 `OUT 0xF0, 0` リセット復帰時は汎用レジスタ (`BP` 含む) が 0 化されるため、
     `.pm_resume` 先頭で `MOV BP, SP` によりフレームポインタを再構築します。
   - 復帰時は PC-98 実機仕様に従い A20 は OFF (マスク状態) のまま返ります。

---

## 7. BIOS ワークエリア (`0000:0400` – `0000:05FF`) & メモリスイッチ

| アドレス | サイズ | シンボル | 内容 |
|---|---:|---|---|
| `0000:0401` | 1 B | `MEMB_EXPMMSZ` | 拡張メモリ容量 (128 KB ブロック数, 最大 `0x75` = 14.6 MB) |
| `0000:0404` | 4 B | `WA_SHUT_SP/SS` | 80286 シャットダウン復帰用 `SS:SP` (`SP`, `SS` の順) |
| `0000:0480` | 1 B | `MEMB_SYS_TYPE` | 機種/CPU フラグ (bit0: 0=V30/1=286+, bit3: 1MB FDD, bit6: VM/VX) |
| `0000:0493` | 1 B | `MEMB_F2HD_MODE` | 2HD モードフラグ (`0xFF`) |
| `0000:04B0` | 16 B | `MEMX_DISK_XROM` | `INT 1Bh` 拡張 ROM セグメント上位バイト (`AL >> 4` 索引) |
| `0000:04D0` | 16 B | `WA_EXT_ROM_ID` | C-Bus 拡張 ROM ID テーブル (`D000h`..`DF00h`, SASI=`0xD9`) |
| `0000:04F8` | 8 B | `WA_TRAMPOLINE` | ITF → BIOS バンク切替トランポリン (BIOS 起動後 0 クリア) |
| `0000:0500` | 1 B | `MEMB_BIOS_FLAG0` | BIOS フラグ 0 (`0x03`: 標準初期化済 + 1MB FDD 優先) |
| `0000:0501` | 1 B | `MEMB_BIOS_FLAG1` | bit7: 8MHz 系, bit6: V30, bit5: 640KB, bit2..0: SW3 基本メモリ |
| `0000:0502` | 32 B | `MEMW_KB_BUF` | キーボードリングバッファ (16 エントリ × 2 B) |
| `0000:0524` | 2 B | `MEMW_KB_BUF_HEAD` | リングバッファ読み出しポインタ |
| `0000:0526` | 2 B | `MEMW_KB_BUF_TAIL` | リングバッファ書き込みポインタ |
| `0000:0528` | 1 B | `MEMB_KB_COUNT` | リングバッファ内キー数 |
| `0000:052A` | 16 B | `MEMX_KB_KY_STS` | 128 ビットキー押下状態ビットマップ |
| `0000:053A` | 1 B | `MEMB_SHIFT_STS` | 修飾キー状態 (bit0:SHIFT, 1:CAPS, 2:KANA, 3:GRPH, 4:CTRL) |
| `0000:053B` | 1 B | `MEMB_CRT_RASTER` | 文字ラスタ数 - 1 (`0x0F`) |
| `0000:053C` | 1 B | `MEMB_CRT_STS_FLAG` | `INT 18h AH=0Ah/0Bh` CRT モードバイト (`0x84` / `0x04`) |
| `0000:054C` | 1 B | `MEMB_PRXCRT` | CRT 構成フラグ (bit6: 24kHz, bit3: 80桁, bit1: 表示 ON) |
| `0000:054D` | 1 B | `MEMB_PRXDUPD` | 表示・GDC 状態フラグ (`0x10`) |
| `0000:055C` | 2 B | `MEMW_DISK_EQUIP` | 接続ディスクビットマップ (bit0-3:1MB FDD, bit4-7:640K, bit8-11:SASI) |
| `0000:055E` | 1 B | `MEMB_DISK_INTL` | FDC 完了割り込みフラグ (bit3:1MB, bit2:640KB) |
| `0000:055F` | 1 B | `MEMB_DISK_INTH` | SASI 完了割り込みフラグ |
| `0000:0564` | 16 B | `MEMX_DISK_RESULT` | FDC リザルト格納 (1MB: `0564h`, 640KB: `056Ch`) |
| `0000:0584` | 1 B | `MEMB_DISK_BOOT` | 起動デバイス DA/UA (`0x90`, `0x91`, `0x70`, `0x80` 等) |
| `0000:058A` | 2 B | `MEMW_CA_TIM_CNT` | インターバルタイマ残カウント (`0` = 65536 カウント) |
| `0000:058C` | 2 B | `WA_TIMER_RELOAD` | 連続タイマリロード値 |
| `0000:0590` | 4 B | `WA_CSR_*` | カーソル表示/点滅/形状/高さ状態 |
| `0000:0594` | 1 B | `WA_IRQ_GUARD` | 割り込み再入防止フラグ (bit0: `INT 05h` COPY 実行中) |
| `0000:0595` | 1 B | `WA_TIMER_FLAGS` | タイマ制御フラグ (bit0: 有効, bit1: 連続, bit2: `INT 07h` 実行中) |
| `0000:05C6` | 4 B | `MEMW_KB_CODE_*` | キー変換テーブル far ポインタ (`FD80:0E00`) |
| `0000:05CC` | 4 B | `MEMD_F2DD_POINTER` | 2DD パラメータテーブル far ポインタ (`FD80:1AD7`) |
| `0000:05F8` | 4 B | `MEMD_F2HD_POINTER` | 2HD パラメータテーブル far ポインタ (`FD80:1AAF`) |

- **メモリスイッチ (`A000:3FE2` – `A000:3FFE`, 4 バイト間隔 8 個)**:
  ITF・BIOS (`INT 18h AH=16h`, `INT 1Eh`) の TVRAM クリアは `A000:3FDF` で停止し、バッテリバックアップ領域 `A3FE0`–`A3FFF` を保護します。未初期化・破損時のみデフォルト値 `[0x48, 0x05, 0x04, 0x00, 0x01, 0x00, 0x00, 0x6E]` を書き込みます。
