# QB-BIOS Rom Set - Master Build & Verification Makefile
#
# Builds all 4 clean-room PC-9801VX/UX compatible ROM images:
#   build/qb_font.rom  (288,768 bytes / 0x46800 / V98 format)
#   build/qb_sound.rom ( 16,384 bytes / 0x04000 / 0xCC000-0xCFFFF)
#   build/qb_itf.rom   ( 32,768 bytes / 0x08000 / 0xF8000-0xFFFFF ITF bank)
#   build/qb_bios.rom  ( 98,304 bytes / 0x18000 / 0xE8000-0xFFFFF System BIOS)

PYTHON ?= python3
NASM   ?= nasm
BUILD_DIR := build

FONT_ROM  := $(BUILD_DIR)/qb_font.rom
SOUND_ROM := $(BUILD_DIR)/qb_sound.rom
ITF_ROM   := $(BUILD_DIR)/qb_itf.rom
BIOS_ROM  := $(BUILD_DIR)/qb_bios.rom

ALL_ROMS := $(FONT_ROM) $(SOUND_ROM) $(ITF_ROM) $(BIOS_ROM)

FONT_DEPS  := font/gen_font_rom.py font/pc98_ext_glyphs.py
SOUND_DEPS := $(wildcard sound/*.asm)
ITF_DEPS   := $(wildcard itf/*.asm)
BIOS_DEPS  := $(wildcard bios/*.asm)

.PHONY: all font sound itf bios verify test test-msdos clean

all: $(ALL_ROMS) verify

font: $(FONT_ROM)
sound: $(SOUND_ROM)
itf: $(ITF_ROM)
bios: $(BIOS_ROM)

$(BUILD_DIR):
	@mkdir -p $(BUILD_DIR)

$(FONT_ROM): $(FONT_DEPS) | $(BUILD_DIR)
	$(PYTHON) font/gen_font_rom.py

$(SOUND_ROM): $(SOUND_DEPS) | $(BUILD_DIR)
	$(NASM) -f bin -I sound/ sound/sound.asm -o $@

$(ITF_ROM): $(ITF_DEPS) | $(BUILD_DIR)
	$(NASM) -f bin -I itf/ itf/itf.asm -o $@

$(BIOS_ROM): $(BIOS_DEPS) | $(BUILD_DIR)
	$(NASM) -f bin -I bios/ bios/bios.asm -o $@

verify: $(ALL_ROMS)
	$(PYTHON) tools/verify_rom_sizes.py

test: all
	$(PYTHON) tests/test_font.py
	$(PYTHON) tests/test_sound.py
	$(PYTHON) tests/test_dospatch.py
	$(PYTHON) tests/test_itf.py
	$(PYTHON) tests/test_bios_boot.py
	$(PYTHON) tests/test_bios_int.py
	$(PYTHON) tests/test_lio.py
	$(PYTHON) tests/test_boot_freedos.py --bios $(BIOS_ROM) --itf $(ITF_ROM) --font $(FONT_ROM) --sound $(SOUND_ROM) --cpu i286 --ext-mem-kb 4096
	$(PYTHON) tests/test_boot_msdos.py
	$(PYTHON) tests/test_n88basic.py

test-msdos: all
	$(PYTHON) tests/test_boot_msdos.py

clean:
	rm -f $(ALL_ROMS)
