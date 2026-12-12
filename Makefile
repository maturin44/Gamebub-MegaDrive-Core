PYTHON ?= $(shell command -v fpga-python || command -v python3)
VERILATOR ?= verilator
IVERILOG ?= iverilog
VVP ?= vvp
MILL ?= ./framework/mill

.PHONY: all prepare check-chisel test test-unit test-boot bitstream-openxc7 synth-openxc7 bitstream-vivado clean

all: test bitstream-openxc7

prepare:
	$(PYTHON) scripts/prepare_rtl.py

check-chisel: prepare
	$(MILL) -i --no-build-lock root.runMain platform.handheld.HandheldTop megadrive.HandheldMegaDrive 4 --target-dir=build/chisel_check

test-unit:
	mkdir -p sim/out
	$(IVERILOG) -g2012 -DSIMULATION -o sim/out/tb_xpm_shims.vvp hdl/openxc7/xpm_shims.sv sim/tb_xpm_shims.sv
	timeout 30 $(VVP) sim/out/tb_xpm_shims.vvp
	$(IVERILOG) -g2012 -DSIMULATION -o sim/out/tb_md_sdram.vvp hdl/md_sdram.sv sim/tb_md_sdram.sv
	timeout 30 $(VVP) sim/out/tb_md_sdram.vvp
	sed 's/^module vram\b/module vram_ref/' third_party/MegaDrive_MiSTer/rtl/nuked-md/vram.v > sim/out/vram_ref.v
	$(IVERILOG) -g2012 -DSIMULATION -o sim/out/tb_md_vram.vvp hdl/md_bram.sv hdl/md_vram.sv sim/out/vram_ref.v sim/tb_md_vram.sv
	timeout 30 $(VVP) sim/out/tb_md_vram.vvp

test-boot: prepare
	mkdir -p sim/out
	$(PYTHON) sim/make_test_rom.py sim/out/test_boot.bin
	$(VERILATOR) --cc --exe --build -O2 -j 2 \
		-Wno-WIDTH -Wno-UNOPTFLAT -Wno-CASEINCOMPLETE -Wno-LATCH -Wno-COMBDLY \
		-Wno-MULTIDRIVEN -Wno-PINMISSING -Wno-UNUSED -Wno-IMPLICIT -Wno-BLKSEQ \
		-Wno-DECLFILENAME -Wno-LITENDIAN -Wno-UNSIGNED -Wno-CMPCONST -Wno-SELRANGE \
		-Wno-SYMRSVDWORD -Wno-EOFNEWLINE \
		--top-module megadrive_gamebub \
		-GSDRAM_INIT_WAIT=64 \
		--Mdir sim/out/obj_boot \
		-o ../tb_megadrive_boot \
		rtl/md_bram.sv rtl/md_vram.sv rtl/md_sdram.sv rtl/md_video_bridge.sv rtl/md_audio_bridge.sv \
		rtl/md_pad_io.sv rtl/md_cartridge.sv rtl/megadrive_gamebub.sv \
		rtl/nuked-md/*.v \
		sim/tb_megadrive_boot.cpp
	cd rtl/nuked-md && ../../sim/out/tb_megadrive_boot ../../sim/out/test_boot.bin ../../sim/out/frame.ppm

test: test-unit test-boot

synth-openxc7:
	$(PYTHON) scripts/build_openxc7.py --synth-only

bitstream-openxc7:
	$(PYTHON) scripts/build_openxc7.py

bitstream-vivado: prepare
	$(MILL) -i --no-build-lock root.buildCore --target gamebub_rev4 --name megadrive_rev4

clean:
	rm -rf build rtl sim/out
