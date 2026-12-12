#!/usr/bin/env python3
"""Stage upstream MegaDrive_MiSTer Nuked-MD RTL and Game Bub glue into rtl/.

Keeps third_party/MegaDrive_MiSTer and framework submodules untouched while
applying minimal cross-toolchain compatibility cleanups (Yosys/openXC7,
Verilator 5.055, and Vivado) to staged copies inside rtl/.
"""

from pathlib import Path
import shutil
import sys

REPO_ROOT = Path(__file__).resolve().parent.parent
UPSTREAM_NUKED = REPO_ROOT / "third_party" / "MegaDrive_MiSTer" / "rtl" / "nuked-md"
HDL_DIR = REPO_ROOT / "hdl"
RTL_OUT = REPO_ROOT / "rtl"

NUKED_VERILOG_FILES = [
    "tmss.v",
    "ym_lib.v",
    "ym3438_ch.v",
    "ym3438_detune.v",
    "ym3438_eg.v",
    "ym3438_fsm.v",
    "ym3438_io.v",
    "ym3438_lfo.v",
    "ym3438_op.v",
    "ym3438_pg.v",
    "ym3438_prescaler.v",
    "ym3438_regs.v",
    "ym3438.v",
    "ym6045.v",
    "ym6046.v",
    "ym7101.v",
    "z80.v",
    "68k.v",
    "fc1004.v",
    "md_board.v",
]

NUKED_MEM_FILES = [
    ("68k_ucode.txt", "68k_ucode.mem"),
    ("68k_ncode.txt", "68k_ncode.mem"),
]

HDL_FILES = [
    "md_bram.sv",
    "md_vram.sv",
    "md_sdram.sv",
    "md_video_bridge.sv",
    "md_audio_bridge.sv",
    "md_pad_io.sv",
    "md_cartridge.sv",
    "megadrive_gamebub.sv",
    "megadrive.xdc",
]


def patch_68k(text: str) -> str:
    # 1. Remove Altera-specific (* ramstyle = "M10K" *) so Xilinx/Yosys infer BRAM cleanly
    text = text.replace('(* ramstyle = "M10K" *) ', "")

    # 2. Point $readmemb to .mem copies (recognized by framework/scripts/build_core.py for Vivado too)
    text = text.replace('$readmemb("68k_ucode.txt", ucode);', '$readmemb("68k_ucode.mem", ucode);')
    text = text.replace('$readmemb("68k_ncode.txt", ncode);', '$readmemb("68k_ncode.mem", ncode);')

    # 3. Split shared module-scope loop integer `i` across two distinct always blocks
    #    to eliminate multi-driver synthesis warnings in Yosys/slang.
    old_decl = "\tinteger i, j;"
    new_decl = "\tinteger i, i_pla, j;"
    if old_decl not in text:
        raise RuntimeError("Expected loop integer declaration not found in 68k.v")
    text = text.replace(old_decl, new_decl, 1)

    old_loop = "\t\tfor (i = 20; i <= 164; i = i + 1)\r\n\t\t\ta0_pla_mem[i] <= w450 ? 1'h1 : a0_pla[i];"
    new_loop = "\t\tfor (i_pla = 20; i_pla <= 164; i_pla = i_pla + 1)\r\n\t\t\ta0_pla_mem[i_pla] <= w450 ? 1'h1 : a0_pla[i_pla];"
    if old_loop in text:
        text = text.replace(old_loop, new_loop, 1)
    else:
        old_loop_lf = old_loop.replace("\r\n", "\n")
        new_loop_lf = new_loop.replace("\r\n", "\n")
        if old_loop_lf not in text:
            raise RuntimeError("Expected PLA loop not found in 68k.v")
        text = text.replace(old_loop_lf, new_loop_lf, 1)
    return text


def patch_ym3438_io(text: str) -> str:
    # Declare `debug_data` before its first reference for strict IEEE 1800-2023 / Verilator 5.055
    decl = "\twire [7:0] debug_data;"
    marker = "\talways @(posedge MCLK)\r\n\tbegin\r\n\t\tif (read_status)"
    if marker not in text:
        marker = marker.replace("\r\n", "\n")
    if decl not in text or marker not in text:
        raise RuntimeError("Expected debug_data pattern not found in ym3438_io.v")
    text = text.replace(decl + "\r\n", "", 1).replace(decl + "\n", "", 1)
    text = text.replace(marker, decl + "\n" + marker, 1)
    return text


def main() -> int:
    if not UPSTREAM_NUKED.is_dir():
        print(f"ERROR: Upstream submodule missing: {UPSTREAM_NUKED}", file=sys.stderr)
        return 1

    if RTL_OUT.exists():
        shutil.rmtree(RTL_OUT)
    RTL_OUT.mkdir(parents=True)

    nuked_out = RTL_OUT / "nuked-md"
    nuked_out.mkdir()

    for fname in NUKED_VERILOG_FILES:
        src = UPSTREAM_NUKED / fname
        dst = nuked_out / fname
        content = src.read_text(encoding="utf-8", errors="surrogateescape")
        if fname == "68k.v":
            content = patch_68k(content)
        elif fname == "ym3438_io.v":
            content = patch_ym3438_io(content)
        dst.write_text(content, encoding="utf-8", errors="surrogateescape")

    for src_name, dst_name in NUKED_MEM_FILES:
        shutil.copy2(UPSTREAM_NUKED / src_name, RTL_OUT / dst_name)
        shutil.copy2(UPSTREAM_NUKED / src_name, nuked_out / dst_name)

    for fname in HDL_FILES:
        shutil.copy2(HDL_DIR / fname, RTL_OUT / fname)

    print(f"Staged {len(NUKED_VERILOG_FILES)} Nuked-MD files + {len(HDL_FILES)} glue files into {RTL_OUT}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
