#!/usr/bin/env python3
"""Open-source Xilinx 7-Series (openXC7) build & packaging script for
Gamebub-MegaDrive-Core targeting Game Bub Rev 4 (xc7a100tcsg324-1).

Pipeline:
  1. Stage MegaDrive RTL (`scripts/prepare_rtl.py`).
  2. Elaborate `HandheldTop` + `megadrive.HandheldMegaDrive` via Chisel / Mill.
  3. Synthesize `top_handheld` with Yosys + slang (`synth_xilinx -flatten -family xc7`)
     using open-source behavioral XPM replacements (`hdl/openxc7/xpm_shims.sv`).
  4. Generate clean nextpnr-xilinx XDC from `framework/verilog/handheld/rev_4.xdc`
     (expanding `btn_*` pull-ups and adding clock constraints).
  5. Place & route with `nextpnr-xilinx --device xc7a100tcsg324-1` (+ hold-fix).
  6. Assemble Xilinx frames (`fasm2frames`) and bitstream (`xc7frames2bit`).
  7. Inject Game Bub Rev 4 header metadata (`;UserID=B0100004;GitRev=...;FwHash=...`),
     create Heatshrink `.bit.hs` (W=9, L=6), and validate against GemOS / stock v1.1.0
     Xilinx `.bit` header rules.
  8. Package SD-card-ready `/sdcard/cores/Maturin44.MegaDrive/` folder and `.zip`.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
FRAMEWORK_ROOT = REPO_ROOT / "framework"
DEFAULT_BUILD_DIR = REPO_ROOT / "build" / "openxc7"
DEFAULT_PACKAGE_DIR = REPO_ROOT / "build" / "package"
DEFAULT_OUTPUT_DIR = REPO_ROOT / "output"

PART = "xc7a100tcsg324-1"
CORE_CLASS = "megadrive.HandheldMegaDrive"
TOP_MODULE = "top_handheld"
BITSTREAM_NAME = "megadrive_rev4.bit"
CORE_ID = "Maturin44.MegaDrive"

FRAMEWORK_RTL_FILES = [
    "verilog/handheld/top.sv",
    "verilog/handheld/pll_reset_generator.sv",
    "verilog/handheld/clk_wiz_hdmi.v",
    "verilog/picorv32.v",
    "verilog/hdmi/src/audio_clock_regeneration_packet.sv",
    "verilog/hdmi/src/audio_info_frame.sv",
    "verilog/hdmi/src/audio_sample_packet.sv",
    "verilog/hdmi/src/auxiliary_video_information_info_frame.sv",
    "verilog/hdmi/src/hdmi.sv",
    "verilog/hdmi/src/packet_assembler.sv",
    "verilog/hdmi/src/packet_picker.sv",
    "verilog/hdmi/src/serializer.sv",
    "verilog/hdmi/src/source_product_description_info_frame.sv",
    "verilog/hdmi/src/tmds_channel.sv",
]

BTN_PORTS = [
    "btn_a",
    "btn_b",
    "btn_x",
    "btn_y",
    "btn_up",
    "btn_down",
    "btn_left",
    "btn_right",
    "btn_l",
    "btn_r",
    "btn_start",
    "btn_select",
]

EXTENSION_FILE_TYPES = {
    ".xdc", ".v", ".sv", ".vhd", ".vhdl", ".vh", ".vinc", ".inc", ".svh",
    ".mem", ".dat", ".hex",
}


def run(cmd: list[str], cwd: Path, log_path: Path | None = None) -> None:
    print(f"+ {' '.join(cmd)}", flush=True)
    if log_path is None:
        subprocess.run(cmd, cwd=cwd, check=True)
        return
    log_path.parent.mkdir(parents=True, exist_ok=True)
    with log_path.open("w", encoding="utf-8") as lf:
        proc = subprocess.Popen(
            cmd,
            cwd=cwd,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            bufsize=1,
        )
        assert proc.stdout is not None
        for line in proc.stdout:
            lf.write(line)
            lf.flush()
            if any(
                k in line
                for k in (
                    "ERROR",
                    "Error",
                    "Warning",
                    "WARNING",
                    "Number of cells",
                    "RAMB",
                    "DSP48",
                    "MMCME2",
                    "LUT",
                    "Max frequency",
                    "Info: ",
                )
            ):
                try:
                    sys.stdout.write(line)
                    sys.stdout.flush()
                except BrokenPipeError:
                    pass
        rc = proc.wait()
        if rc != 0:
            raise subprocess.CalledProcessError(rc, cmd)


def get_git_revision() -> str:
    try:
        rev = subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=REPO_ROOT, text=True
        ).strip()
        return rev[:12]
    except Exception:
        return ""


def get_framework_hash() -> str:
    files = [
        FRAMEWORK_ROOT / "package.mill",
        FRAMEWORK_ROOT / "scripts" / "build_core.py",
        *(FRAMEWORK_ROOT / "src").rglob("*.scala"),
        *(
            p
            for p in (FRAMEWORK_ROOT / "verilog").rglob("*")
            if p.suffix.lower() in EXTENSION_FILE_TYPES
        ),
    ]
    entries = sorted(
        (p.relative_to(FRAMEWORK_ROOT).as_posix(), p)
        for p in files
        if p.is_file()
    )
    digest = hashlib.sha256()
    for rel, path in entries:
        data = path.read_bytes().replace(b"\r\n", b"\n")
        digest.update(f"{rel}\0{len(data)}\0".encode() + data)
    return digest.hexdigest()[:12]


def generate_openxc7_xdc(dst_xdc: Path) -> None:
    """Convert framework rev_4.xdc into a clean nextpnr-xilinx XDC."""
    src_xdc = FRAMEWORK_ROOT / "verilog" / "handheld" / "rev_4.xdc"
    out_lines: list[str] = [
        "# Auto-generated nextpnr-xilinx constraints for Game Bub Rev 4 (xc7a100tcsg324-1)",
        "# Source: framework/verilog/handheld/rev_4.xdc",
        "",
        "create_clock -period 20.00 [get_ports { clk_50mhz }]",
        "",
    ]
    for raw in src_xdc.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        # Skip Vivado bitstream-only properties
        if "BITSTREAM." in line or "current_design" in line:
            continue
        # Expand wildcard pull-up constraint for all 12 handheld buttons
        if "PULLTYPE PULLUP" in line and "btn_*" in line:
            for btn in BTN_PORTS:
                out_lines.append(
                    f"set_property PULLTYPE PULLUP [get_ports {{ {btn} }}]"
                )
            continue
        # Strip trailing semicolons for cleanest XDC parser compatibility
        out_lines.append(line.rstrip(";"))

    dst_xdc.write_text("\n".join(out_lines) + "\n", encoding="utf-8")


def insert_bitstream_metadata(bitstream: bytearray, extra: str) -> None:
    """Inject metadata into Xilinx .bit header tag 'a' (matching framework/scripts/build_core.py)."""
    header = b"\x00\x09\x0f\xf0\x0f\xf0\x0f\xf0\x0f\xf0\x00\x00\x01a"
    if bitstream[: len(header)] != header:
        raise RuntimeError(
            f"Unexpected Xilinx .bit header prefix: {bitstream[:len(header)].hex()}"
        )
    idx = len(header)
    (length,) = struct.unpack(">H", bitstream[idx : idx + 2])
    if length < 1:
        raise RuntimeError("Empty tag 'a' in Xilinx .bit header")
    tag_start = idx + 2
    tag = bitstream[tag_start : tag_start + length]
    if tag.endswith(b"\x00"):
        new_tag = tag[:-1] + extra.encode("utf-8") + b"\x00"
    else:
        new_tag = tag + extra.encode("utf-8") + b"\x00"
    bitstream[tag_start : tag_start + length] = new_tag
    bitstream[idx : idx + 2] = struct.pack(">H", len(new_tag))


def verify_bitstream(bit_path: Path, hs_path: Path | None) -> None:
    """Validate .bit (and optional .bit.hs) with the exact parser rules in GemOS fpga_bus.cpp."""
    raw = bit_path.read_bytes()
    pos = 0

    def read_be16() -> int:
        nonlocal pos
        val = struct.unpack(">H", raw[pos : pos + 2])[0]
        pos += 2
        return val

    def read_be32() -> int:
        nonlocal pos
        val = struct.unpack(">I", raw[pos : pos + 4])[0]
        pos += 4
        return val

    hdr_len = read_be16()
    if hdr_len != 9:
        raise RuntimeError(f"Invalid .bit hdr_len={hdr_len} (expected 9)")
    pos += hdr_len
    ver = read_be16()
    if ver != 1:
        raise RuntimeError(f"Invalid .bit ver={ver} (expected 1)")

    tags: dict[str, bytes] = {}
    payload_len = 0
    while pos < len(raw):
        tag = chr(raw[pos])
        pos += 1
        if tag == "e":
            payload_len = read_be32()
            break
        tlen = read_be16()
        tags[tag] = raw[pos : pos + tlen]
        pos += tlen

    remaining = len(raw) - pos
    if payload_len == 0 or payload_len != remaining:
        raise RuntimeError(
            f"Payload length mismatch: header={payload_len}, actual={remaining}"
        )

    payload = raw[pos:]
    sync_word = b"\xaa\x99\x55\x66"
    sync_off = payload[:256].find(sync_word)
    if sync_off < 0:
        raise RuntimeError("Xilinx sync word 0xAA995566 not found in first 256 bytes of payload")

    # Verify XC7A100T IDCODE (0x03631093) appears in the config header
    idcode_bytes = struct.pack(">I", 0x03631093)
    if idcode_bytes not in payload[:512]:
        raise RuntimeError("XC7A100T IDCODE 0x03631093 not found in bitstream header")

    print(
        f"Verified {bit_path.name}: {len(raw):,} bytes, payload={payload_len:,} bytes, "
        f"sync@{sync_off}, tag_a={tags.get('a', b'').decode('utf-8', 'replace').rstrip(chr(0))}"
    )

    if hs_path is not None:
        import heatshrink2

        hs_data = hs_path.read_bytes()
        decoded = heatshrink2.decode(hs_data, window_sz2=9, lookahead_sz2=6)
        if decoded != raw:
            raise RuntimeError(f"Heatshrink round-trip mismatch for {hs_path}")
        ratio = 100.0 * len(hs_data) / len(raw)
        print(
            f"Verified {hs_path.name}: {len(hs_data):,} bytes ({ratio:.1f}% of raw, lossless round-trip)"
        )


def package_core(bit_path: Path, hs_path: Path | None, package_dir: Path, output_dir: Path) -> None:
    """Create SD-card-ready output/Maturin44.MegaDrive/ folder and downloadable zips."""
    core_dir = output_dir / CORE_ID
    if core_dir.exists():
        shutil.rmtree(core_dir)
    core_dir.mkdir(parents=True, exist_ok=True)
    package_dir.mkdir(parents=True, exist_ok=True)

    meta_dir = REPO_ROOT / "metadata"
    meta_files = ["core.json", "files.json", "settings.json"]
    if (meta_dir / "ra_map.json").exists():
        meta_files.append("ra_map.json")
    for name in meta_files:
        src = meta_dir / name
        # Validate JSON syntax before copying
        json.loads(src.read_text(encoding="utf-8"))
        shutil.copy2(src, core_dir / name)

    # Copy uncompressed .bit (works on BOTH stock Game Bub v1.1.0 and GemOS)
    shutil.copy2(bit_path, core_dir / BITSTREAM_NAME)

    # Build SD-card-ready zip archive (extract straight to SD root -> /cores/Maturin44.MegaDrive/)
    zip_path = output_dir / f"{CORE_ID}-rev4.zip"
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for file_path in sorted(core_dir.rglob("*")):
            if file_path.is_file():
                arcname = f"cores/{CORE_ID}/{file_path.relative_to(core_dir).as_posix()}"
                zf.write(file_path, arcname=arcname)

    # Also build GemOS compact Heatshrink (.bit.hs) zip archive if available
    if hs_path is not None and hs_path.exists():
        shutil.copy2(hs_path, package_dir / f"{BITSTREAM_NAME}.hs")
        hs_zip_path = output_dir / f"{CORE_ID}-rev4-gemos-hs.zip"
        with zipfile.ZipFile(hs_zip_path, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
            for name in meta_files:
                zf.write(core_dir / name, arcname=f"cores/{CORE_ID}/{name}")
            zf.write(hs_path, arcname=f"cores/{CORE_ID}/{BITSTREAM_NAME}.hs")
        print(f"Packaged GemOS HS archive:    {hs_zip_path} ({hs_zip_path.stat().st_size:,} bytes)")

    print(f"Packaged SD-card core folder: {core_dir}")
    print(f"Packaged release archive:     {zip_path} ({zip_path.stat().st_size:,} bytes)")


def main() -> int:
    parser = argparse.ArgumentParser(description="Build Gamebub-MegaDrive-Core via openXC7")
    parser.add_argument("--build-dir", type=Path, default=DEFAULT_BUILD_DIR)
    parser.add_argument("--package-dir", type=Path, default=DEFAULT_PACKAGE_DIR)
    parser.add_argument("--output-dir", type=Path, default=DEFAULT_OUTPUT_DIR)
    parser.add_argument("--skip-chisel", action="store_true")
    parser.add_argument("--skip-synth", action="store_true")
    parser.add_argument("--skip-pnr", action="store_true")
    parser.add_argument("--place-only", action="store_true")
    parser.add_argument("--route-only", action="store_true")
    parser.add_argument("--synth-only", action="store_true")
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--threads", type=int, default=max(1, (os.cpu_count() or 2)))
    parser.add_argument("--gemos-hs", action="store_true", help="Also generate Heatshrink .bit.hs archive for GemOS")
    args = parser.parse_args()

    build_dir = args.build_dir.resolve()
    package_dir = args.package_dir.resolve()
    gen_dir = build_dir / "generated"
    build_dir.mkdir(parents=True, exist_ok=True)

    prjxray_db = os.environ.get("PRJXRAY_DB_DIR")
    if not prjxray_db:
        default_db = Path.home() / "fpga-tools/openxc7/share/nextpnr/external/prjxray-db"
        prjxray_db = str(default_db)
    # Normalize PRJXRAY_DB_DIR: handle .../prjxray-db, .../prjxray-db/artix7, or .../artix7/<PART>
    db_path = Path(prjxray_db)
    if (db_path / "part.yaml").exists():
        artix7_db_root = db_path.parent
        part_yaml = db_path / "part.yaml"
    elif (db_path / PART / "part.yaml").exists():
        artix7_db_root = db_path
        part_yaml = db_path / PART / "part.yaml"
    elif (db_path / "artix7" / PART / "part.yaml").exists():
        artix7_db_root = db_path / "artix7"
        part_yaml = db_path / "artix7" / PART / "part.yaml"
    else:
        raise SystemExit(f"prjxray part.yaml for {PART} not found under {db_path}")

    # 1. Stage MegaDrive RTL
    run([sys.executable, str(REPO_ROOT / "scripts" / "prepare_rtl.py")], cwd=REPO_ROOT)

    # 2. Chisel elaboration of HandheldTop + HandheldMegaDrive (Rev 4)
    if not args.skip_chisel:
        if gen_dir.exists():
            shutil.rmtree(gen_dir)
        run(
            [
                str(FRAMEWORK_ROOT / "mill"),
                "-i",
                "--no-build-lock",
                "root.runMain",
                "platform.handheld.HandheldTop",
                CORE_CLASS,
                "4",
                f"--target-dir={gen_dir}",
            ],
            cwd=REPO_ROOT,
        )

    filelist_path = gen_dir / "filelist.f"
    if not filelist_path.exists():
        raise SystemExit(f"Missing Chisel filelist: {filelist_path}")

    # Copy 68K microcode/nanocode .mem files into build_dir so $readmemb finds them
    for mem_name in ("68k_ucode.mem", "68k_ncode.mem"):
        shutil.copy2(REPO_ROOT / "rtl" / "nuked-md" / mem_name, build_dir / mem_name)

    # Collect all HDL sources
    chisel_files = [
        (gen_dir / line.strip()).resolve()
        for line in filelist_path.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.strip().endswith(".xdc")
    ]
    # Stage clean registered-output TDP wrapper for Chisel's framebuffers_sram_*
    # so Yosys maps R0 + RW0 onto a single true dual-port RAMB36E1 array (27 each
    # instead of duplicating to 54 each), while keeping 100% identical 1-cycle timing.
    patched_dir = build_dir / "patched_rtl"
    patched_dir.mkdir(parents=True, exist_ok=True)
    patched_chisel: list[Path] = []
    for p in chisel_files:
        if p.name == "framebuffers_sram_71680x12.sv":
            dst = patched_dir / p.name
            dst.write_text(
                """// Clean registered-output TDP BRAM replacement for openXC7/Yosys
// Matches Chisel framebuffers_sram_71680x12 1-cycle read latency without duplicating BRAMs.
module framebuffers_sram_71680x12(
  input  [16:0] R0_addr,
  input         R0_en,
  input         R0_clk,
  output reg [11:0] R0_data,
  input  [16:0] RW0_addr,
  input         RW0_en,
  input         RW0_clk,
  input         RW0_wmode,
  input  [11:0] RW0_wdata,
  output reg [11:0] RW0_rdata
);
  (* ram_style = "block" *) reg [11:0] Memory[0:71679];
  always @(posedge R0_clk) begin
    if (R0_en)
      R0_data <= Memory[R0_addr];
  end
  always @(posedge RW0_clk) begin
    if (RW0_en) begin
      if (RW0_wmode)
        Memory[RW0_addr] <= RW0_wdata;
      RW0_rdata <= Memory[RW0_addr];
    end
  end
endmodule
""",
                encoding="utf-8",
            )
            patched_chisel.append(dst.resolve())
        else:
            patched_chisel.append(p)
    chisel_files = patched_chisel

    # Stage minimal yosys-slang fixes for upstream HDMI files inside build_dir
    # (keeping the framework/ submodule 100% unmodified).
    patched_hdmi_dir = build_dir / "patched_hdmi"
    patched_hdmi_dir.mkdir(parents=True, exist_ok=True)
    framework_files: list[Path] = []
    for rel in FRAMEWORK_RTL_FILES:
        src = (FRAMEWORK_ROOT / rel).resolve()
        if rel.endswith("handheld/top.sv"):
            dst = patched_hdmi_dir / "top.sv"
            txt = src.read_text(encoding="utf-8")
            old_bufh = (
                "    BUFH bufh_av_hdmi (\n"
                "        .O(clk_hdmi_bufh),\n"
                "        .I(clk_hdmi)\n"
                "    );"
            )
            new_bufh = "    assign clk_hdmi_bufh = clk_hdmi;"
            assert old_bufh in txt, "Expected BUFH bufh_av_hdmi in framework/verilog/handheld/top.sv"
            dst.write_text(txt.replace(old_bufh, new_bufh, 1), encoding="utf-8")
            framework_files.append(dst.resolve())
        elif rel.endswith("hdmi/src/hdmi.sv"):
            dst = patched_hdmi_dir / "hdmi.sv"
            txt = src.read_text(encoding="utf-8")
            old_line = "                control_data = 6'd0;"
            new_line = "                control_data <= 6'd0;"
            assert old_line in txt
            dst.write_text(txt.replace(old_line, new_line, 1), encoding="utf-8")
            framework_files.append(dst.resolve())
        elif rel.endswith("hdmi/src/packet_picker.sv"):
            dst = patched_hdmi_dir / "packet_picker.sv"
            txt = src.read_text(encoding="utf-8")
            old_blk = (
                "        frame_counter = frame_counter + 8'd4;\n"
                "        if (frame_counter >= 8'd192)\n"
                "            frame_counter = frame_counter - 8'd192;"
            )
            new_blk = (
                "        if (frame_counter + 8'd4 >= 8'd192)\n"
                "            frame_counter <= frame_counter + 8'd4 - 8'd192;\n"
                "        else\n"
                "            frame_counter <= frame_counter + 8'd4;"
            )
            txt_lf = txt.replace("\r\n", "\n")
            assert old_blk in txt_lf
            dst.write_text(txt_lf.replace(old_blk, new_blk, 1), encoding="utf-8")
            framework_files.append(dst.resolve())
        elif rel.endswith("hdmi/src/serializer.sv"):
            dst = patched_hdmi_dir / "serializer.sv"
            txt = src.read_text(encoding="utf-8")
            old_assign = "assign tmds_plus_clock = '{tmds_clock, tmds[2], tmds[1], tmds[0]};"
            new_assign = "assign {tmds_clock, tmds[2], tmds[1], tmds[0]} = {tmds_plus_clock[3], tmds_plus_clock[2], tmds_plus_clock[1], tmds_plus_clock[0]};"
            assert old_assign in txt
            dst.write_text(txt.replace(old_assign, new_assign, 1), encoding="utf-8")
            framework_files.append(dst.resolve())
        else:
            framework_files.append(src)

    xpm_shim = (REPO_ROOT / "hdl" / "openxc7" / "xpm_shims.sv").resolve()
    md_glue_files = sorted(
        p.resolve() for p in (REPO_ROOT / "rtl").glob("*.sv")
    )
    nuked_files = sorted(
        p.resolve() for p in (REPO_ROOT / "rtl" / "nuked-md").glob("*.v")
    )

    # Separate the two MMCM wrappers (which pass `real` parameters to MMCME2_ADV)
    # so Yosys native `read_verilog` preserves real parameter values while `read_slang`
    # elaborates all SystemVerilog modules cleanly and links them via extern-modules.
    mmcm_verilog_files = [
        p for p in (chisel_files + framework_files)
        if p.name in ("Mmcm.sv", "clk_wiz_hdmi.v")
    ]
    slang_hdl = [
        p for p in (chisel_files + framework_files)
        if p.name not in ("Mmcm.sv", "clk_wiz_hdmi.v")
    ] + [xpm_shim] + md_glue_files + nuked_files

    json_path = build_dir / f"{TOP_MODULE}.json"
    if not args.skip_synth:
        yosys_datdir = Path(
            subprocess.check_output(["yosys-config", "--datdir"], text=True).strip()
        )
        cells_sim = yosys_datdir / "xilinx" / "cells_sim.v"
        cells_xtra = yosys_datdir / "xilinx" / "cells_xtra.v"
        synth_ys = build_dir / "synth.ys"
        mmcm_str = " ".join(str(p) for p in mmcm_verilog_files)
        file_list_str = " \\\n    ".join(str(p) for p in slang_hdl)
        synth_ys.write_text(
            f"""# Auto-generated Yosys + slang synthesis script for {TOP_MODULE} ({PART})
read_verilog -sv {mmcm_str}
read_slang --top {TOP_MODULE} \\
    -DBOARD_REV_4 \\
    -DXILINX \\
    --ignore-timing \\
    --ignore-assertions \\
    -Wno-unconnected-output-port \\
    --blackboxed-module OSERDESE2 \\
    --blackboxed-module ODDR \\
    --blackboxed-module OBUFDS \\
    --blackboxed-module IBUF \\
    --blackboxed-module OBUF \\
    --blackboxed-module IOBUF \\
    --blackboxed-module BUFG \\
    --blackboxed-module BUFH \\
    --blackboxed-module BUFGMUX_CTRL \\
    -j {args.threads} \\
    -v {cells_sim} \\
    -v {cells_xtra} \\
    {file_list_str}
# Disable DSP48E1 packing (-nodsp): Yosys XILINX_DSP miscompiles the
# HandheldTop.framebufferY feedback pre-adder (framebufferY * 320),
# collapsing framebufferY into a constant 1 so all 224 lines overwrite row 1.
# All 5 multiplies in HandheldTop are constant *320/*360 shift-adds (~60 LUTs).
synth_xilinx -flatten -nodsp -family xc7 -top {TOP_MODULE}
delete t:$scopeinfo
stat -tech xilinx
write_json {json_path}
""",
            encoding="utf-8",
        )
        run(
            ["yosys", "-m", "slang", "-s", str(synth_ys)],
            cwd=build_dir,
            log_path=build_dir / "yosys.log",
        )

    if args.synth_only:
        print(f"Synthesis complete: {json_path}")
        return 0

    # 3. Generate openXC7 XDC
    xdc_path = build_dir / "gamebub_rev4.xdc"
    generate_openxc7_xdc(xdc_path)

    # 4. Place & Route via nextpnr-xilinx (checkpointed Place -> Route + Hold-Fix)
    placed_json = build_dir / f"{TOP_MODULE}_placed.json"
    fasm_path = build_dir / f"{TOP_MODULE}.fasm"
    report_path = build_dir / "pnr_report.json"
    delay_cache = build_dir / "delay_matrix.cache"
    if not args.skip_pnr:
        if not args.route_only:
            run(
                [
                    "nextpnr-xilinx",
                    "--device",
                    PART,
                    "--json",
                    str(json_path),
                    "--top",
                    TOP_MODULE,
                    "--seed",
                    str(args.seed),
                    "--threads",
                    str(args.threads),
                    "--placer-heap-alpha",
                    "0.55",
                    "--placer-heap-beta",
                    "0.80",
                    "--parallel-refine",
                    "--timing-allow-fail",
                    "--no-route",
                    "--write",
                    str(placed_json),
                    "--vopt",
                    f"xdc={xdc_path}",
                    "--vopt",
                    f"delay-matrix={delay_cache}",
                    "--vopt",
                    "bram-place=off",
                ],
                cwd=build_dir,
                log_path=build_dir / "nextpnr_place.log",
            )
        if args.place_only:
            print(f"Placement complete: {placed_json}")
            return 0
        # Explicitly constrain MMCM-derived clock nets when resuming from placed JSON
        # (--no-pack skips XDC PLL propagation, so --sdc ensures router2 + hold-fix are
        # fully timing-driven at real hardware frequencies).
        route_sdc = build_dir / "route_clocks.sdc"
        route_sdc.write_text(
            "\n".join([
                "create_clock -period 20.000 [get_nets clk_in_50mhz]",
                "create_clock -period 18.628 [get_nets clk_sys]",
                "create_clock -period  9.314 [get_nets {handheld_top.core._mmcm_io_clockOuts[1]}]",
                "create_clock -period  9.314 [get_nets {handheld_top.core._mmcm_io_clockOuts[2]}]",
                "create_clock -period  6.653 [get_nets handheld_top._core_io_clocks_clockOutSpi]",
                "create_clock -period 34.595 [get_nets clk_dpi]",
                "create_clock -period 34.595 [get_nets clk_av]",
                "create_clock -period 36.994 [get_nets clk_hdmi]",
                "create_clock -period  7.399 [get_nets clk_hdmi_x5]",
                "",
            ]),
            encoding="utf-8",
        )
        run(
            [
                "nextpnr-xilinx",
                "--device",
                PART,
                "--json",
                str(placed_json),
                "--top",
                "top",
                "--seed",
                str(args.seed),
                "--threads",
                str(args.threads),
                "--no-pack",
                "--no-place",
                "--sdc",
                str(route_sdc),
                "--router2-cong-mult",
                "1.4",
                "--timing-allow-fail",
                "--vopt",
                f"xdc={xdc_path}",
                "--vopt",
                f"fasm={fasm_path}",
                "--vopt",
                f"delay-matrix={delay_cache}",
                "--vopt",
                "hold-fix=8",
                "--report",
                str(report_path),
                "--detailed-timing-report",
            ],
            cwd=build_dir,
            log_path=build_dir / "nextpnr_route.log",
        )

    # 5. FASM -> frames -> Xilinx .bit
    # Stage a local prjxray-db overlay adding the two RIOI3_TBYTESRC OSERDES DDR.W10
    # entries omitted from upstream prjxray-db (silicon-verified bit-for-bit identical
    # to RIOI3/LIOI3_TBYTESRC and Vivado's Game Bub Rev 4 bitstream).
    overlay_db = build_dir / "prjxray-artix7"
    if overlay_db.exists():
        shutil.rmtree(overlay_db)
    overlay_db.mkdir(parents=True)
    for entry in artix7_db_root.iterdir():
        dst_entry = overlay_db / entry.name
        if entry.name == "segbits_rioi3_tbytesrc.db":
            txt = entry.read_text(encoding="utf-8")
            extra_lines = [
                "RIOI3_TBYTESRC.OLOGIC_Y0.OSERDES.DATA_WIDTH.DDR.W10 !30_121 !30_123 !30_127 !30_95 !31_100 !31_116 !31_120 !31_124 !31_126 30_115 30_99 31_98 33_73",
                "RIOI3_TBYTESRC.OLOGIC_Y0.OSERDES.DATA_WIDTH.DDR.W14 !30_121 !30_123 !30_127 !30_95 !30_99 !31_116 !31_120 !31_124 !31_126 30_101 31_100 31_98 33_73",
                "RIOI3_TBYTESRC.OLOGIC_Y1.OSERDES.DATA_WIDTH.DDR.W10 !30_01 !30_03 !30_07 !30_11 !30_27 !31_00 !31_04 !31_06 !31_32 30_29 31_12 31_28 32_54",
                "RIOI3_TBYTESRC.OLOGIC_Y1.OSERDES.DATA_WIDTH.DDR.W14 !30_01 !30_03 !30_07 !30_11 !31_00 !31_04 !31_06 !31_28 !31_32 30_27 30_29 31_26 32_54",
            ]
            for line in extra_lines:
                key = line.split()[0]
                if key not in txt:
                    txt += ("\n" if not txt.endswith("\n") else "") + line + "\n"
            dst_entry.write_text(txt, encoding="utf-8")
        else:
            dst_entry.symlink_to(entry)

    frm_path = build_dir / f"{TOP_MODULE}.frames"
    bit_path = build_dir / BITSTREAM_NAME
    run(
        [
            "fasm2frames",
            "--db-root",
            str(overlay_db),
            "--part",
            PART,
            str(fasm_path),
            str(frm_path),
        ],
        cwd=build_dir,
    )
    run(
        [
            "xc7frames2bit",
            f"--part_file={part_yaml}",
            f"--part_name={PART}",
            f"--frm_file={frm_path.name}",
            f"--output_file={bit_path.name}",
        ],
        cwd=build_dir,
    )

    # 6. Inject Game Bub Rev 4 metadata into tag 'a'
    bitstream = bytearray(bit_path.read_bytes())
    git_rev = get_git_revision()
    fw_hash = get_framework_hash()
    extra = ";UserID=B0100004"
    if git_rev:
        extra += f";GitRev={git_rev}"
    extra += f";FwHash={fw_hash}"
    insert_bitstream_metadata(bitstream, extra)
    bit_path.write_bytes(bitstream)

    # 7. Optional Heatshrink (W=9, L=6) compression for GemOS (--gemos-hs)
    hs_path: Path | None = None
    if args.gemos_hs:
        try:
            import heatshrink2

            hs_path = build_dir / f"{BITSTREAM_NAME}.hs"
            compressed = heatshrink2.encode(bytes(bitstream), window_sz2=9, lookahead_sz2=6)
            hs_path.write_bytes(compressed)
        except ImportError:
            print("WARNING: heatshrink2 not installed; skipping .bit.hs compression")

    # 8. Validate generated bitstreams
    verify_bitstream(bit_path, hs_path)

    # 9. Package SD-card-ready core bundle (stock v1.1.0 uncompressed .bit works on both stock & GemOS)
    package_core(bit_path, hs_path, package_dir, args.output_dir.resolve())
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
