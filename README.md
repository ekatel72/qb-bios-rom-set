# QB-BIOS Rom Set

**QB-BIOS Rom Set** は、NEC PC-9801VX21 / UX21 互換エミュレータ（**QuteBee / QuteBee-Debug** 
純 16-bit x86 (LLE: ハードウェア I/O 直接制御) でクリーンルーム実装された代替 ROM 4 種セットです。

FreeDOS(98) に加えて**パッチ済み** NEC MS-DOS (3.30D / 5.00A / 5.00A-H, `HIMEM.SYS` 含む)・SASI HDDが動作します。

---

## 生成される ROM ファイル

| ファイル | サイズ | 配置アドレス | ソース |
|---|---:|---|---|
| `build/qb_font.rom` | 288,768 B (`0x46800`) | CG-ROM (V98 形式) | `font/` |
| `build/qb_sound.rom` | 16,384 B (`0x04000`) | `0xCC000`–`0xCFFFF` | `sound/` |
| `build/qb_itf.rom` | 32,768 B (`0x08000`) | `0xF8000`–`0xFFFFF` (ITF バンク) | `itf/` |
| `build/qb_bios.rom` | 98,304 B (`0x18000`) | `0xE8000`–`0xFFFFF` | `bios/` |

---

## ビルド方法

必要ツール: **NASM** (2.15+ / 3.x) および **Python 3**

```bash
# Makefile を使う場合
make              # 4 ROM の一括ビルド + サイズ検証
make test         # ビルド + 全自動テストスイート実行
make clean        # 生成物削除

# Python スクリプトを使う場合 (Windows / macOS / Linux 共通)
python3 build.py
python3 build.py --test
```

---

## QuteBee / QuteBee-Debug での設定例 (`config.toml`)

```toml
[machine]
clock_mhz = 20.0

[machine.pc98]
bios_rom  = "build/qb_bios.rom"
itf_rom   = "build/qb_itf.rom"
font_rom  = "build/qb_font.rom"
sound_rom = "build/qb_sound.rom"

cpu = "i286"           # "v30" または "i286"
ext_mem_kb = 4096      # 0 〜 14976 KB (i286 時)
enable_sound86 = true
sound86_irq = 12
dipsw = [62, 227, 123]
memsw = [72, 5, 4, 8, 1, 0, 0, 110]

fd0 = "path/to/your_boot_disk.img"
# hd0 = "path/to/your_sasi_hdd.thd"
```

---

## NEC MS-DOS イメージ用チェック解除ツール (`tools/qb_dospatch.py`)

`qb_bios.rom` には NEC の著作権文字列が含まれないため、NEC 機チェックを持つ NEC MS-DOS の
起動ディスク／HDD イメージを使用する場合は、事前に `tools/qb_dospatch.py` で**別ファイルへコピーしつつ**
チェックをバイパスしてください（入力イメージは一切書き換えません）。

```bash
# 1. イメージの検査のみ (非破壊)
python3 tools/qb_dospatch.py --check path/to/dos33d.img

# 2. パッチ済みコピーの作成 (原本は変更されない)
python3 tools/qb_dospatch.py path/to/dos33d.img -o path/to/dos33d_patched.img
```

対応フォーマット: Raw `.img` (FDD/HDD), Anex86 `.fdi` / `.hdi`, T98-Next `.nhd`, T98 `.thd`, Virtual98 `.vhd`, 単体バイナリ (`.exe` / `.com` / `.lib` / `.sys`)
対応対象: NEC MS-DOS 3.10–3.30C, 3.30D, 5.00A, 5.00A-H (`IO.SYS`), MS-DOS版 N88-BASIC(86) (`N88BASIC.EXE` / `BASICC.COM` / `N88BASIC.LIB`)

---

## ドキュメント・ライセンス

- メモリマップ・固定アドレス・ワークエリア仕様: [docs/memory_map.md](docs/memory_map.md)
- 同梱フリーフォントのライセンス表記: [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)

## 追記

QuteBee-Debugがどの程度役に立つのか、AIエージェントにどれくらい任せられるのかを検証することも、
これの開発動機でした。
実際、私はPICマイコンのアセンブリを少し触れたことのある程度で、x86アセンブリはほとんど知りません。
それでも出来上がってしまいました。既知の古いマシンだからかもしれませんが、驚きです。