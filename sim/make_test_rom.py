#!/usr/bin/env python3
"""Assemble a self-contained 68000 Sega Mega Drive / Genesis hardware test ROM.

What the 68000 test ROM does on boot:
  1. Writes a 4-byte signature (0x5A, 0xC3, 0x12, 0x34) to cartridge SRAM at
     $200001/$200003/$200005/$200007 (odd bytes, standard Mega Drive SRAM).
  2. Programs all 24 VDP registers for Mode 5, H40 (320x224), Display ON,
     Plane A @ $C000, Plane B @ $E000, auto-increment = 2.
  3. Loads CRAM palette entries 0..5 (Dark Blue, Red, Green, Blue, Yellow, White).
  4. Writes 6 8x8 tile patterns into VRAM ($0000..$00BF): solid colors + checker.
  5. Fills visible Plane A nametable ($C000, 40x28 tiles) with 5 vertical color
     stripes across the 320-pixel screen (8 tiles = 64 px each: Red, Green,
     Blue, Yellow, White/Blue checker).
  6. Enables SN76489 PSG channel 0 audible square-wave tone at $C00011.
  7. Loops reading Controller Port 1 ($A10003) forever.
"""

from pathlib import Path
import struct
import sys


class M68kAsm:
    def __init__(self, base: int = 0x200):
        self.base = base
        self.buf = bytearray()
        self.labels: dict[str, int] = {}
        self.fixups: list[tuple[int, str, str]] = []

    @property
    def pc(self) -> int:
        return self.base + len(self.buf)

    def label(self, name: str) -> None:
        self.labels[name] = self.pc

    def w(self, *words: int) -> None:
        for val in words:
            self.buf.extend(struct.pack(">H", val & 0xFFFF))

    def l(self, val: int) -> None:
        self.buf.extend(struct.pack(">I", val & 0xFFFFFFFF))

    def movea_l_imm(self, an: int, imm: int) -> None:
        # MOVEA.L #imm, An: 0010 an 001 111 100
        self.w(0x207C | (an << 9))
        self.l(imm)

    def move_l_imm_dn(self, dn: int, imm: int) -> None:
        # MOVE.L #imm, Dn: 0010 dn 000 111 100
        self.w(0x203C | (dn << 9))
        self.l(imm)

    def move_w_imm_dn(self, dn: int, imm: int) -> None:
        # MOVE.W #imm, Dn: 0011 dn 000 111 100
        self.w(0x303C | (dn << 9), imm)

    def move_w_imm_an(self, an: int, imm: int) -> None:
        # MOVE.W #imm, (An): 0011 an 010 111 100
        self.w(0x30BC | (an << 9), imm)

    def move_l_imm_an(self, an: int, imm: int) -> None:
        # MOVE.L #imm, (An): 0010 an 010 111 100
        self.w(0x20BC | (an << 9))
        self.l(imm)

    def move_l_dn_an(self, dn: int, an: int) -> None:
        # MOVE.L Dn, (An): 0010 an 010 000 dn
        self.w(0x2080 | (an << 9) | dn)

    def move_w_dn_an(self, dn: int, an: int) -> None:
        # MOVE.W Dn, (An): 0011 an 010 000 dn
        self.w(0x3080 | (an << 9) | dn)

    def move_b_imm_abs_l(self, imm: int, addr: int) -> None:
        # MOVE.B #imm, (addr).L: 0001 111 001 111 100
        self.w(0x13FC, imm & 0xFF)
        self.l(addr)

    def move_b_abs_l_dn(self, addr: int, dn: int) -> None:
        # MOVE.B (addr).L, Dn: 0001 dn 000 111 001
        self.w(0x1039 | (dn << 9))
        self.l(addr)

    def dbf(self, dn: int, target: str) -> None:
        # DBF Dn, target: 0101 0001 1100 1 dn
        self.w(0x51C8 | dn)
        self.fixups.append((len(self.buf), target, "rel16"))
        self.w(0)

    def bra_w(self, target: str) -> None:
        # BRA.W target: 0x6000 + disp16
        self.w(0x6000)
        self.fixups.append((len(self.buf), target, "rel16"))
        self.w(0)

    def rte(self) -> None:
        self.w(0x4E73)

    def finalize(self) -> bytes:
        for off, target, kind in self.fixups:
            assert kind == "rel16"
            disp = self.labels[target] - (self.base + off)
            struct.pack_into(">h", self.buf, off, disp)
        return bytes(self.buf)


def build_rom() -> bytes:
    rom = bytearray(0x10000)  # 64 KiB test ROM (clean power of 2)

    # 68000 Vector table ($000000..$0000FF)
    struct.pack_into(">I", rom, 0x00, 0x00FFFE00)  # Initial SSP (top of 68K WRAM)
    struct.pack_into(">I", rom, 0x04, 0x00000200)  # Initial PC
    for vec in range(2, 64):
        struct.pack_into(">I", rom, vec * 4, 0x000001F8)  # Point interrupts/exceptions to RTE

    # Mega Drive ROM header ($000100..$0001FF)
    rom[0x100:0x110] = b"SEGA MEGA DRIVE "
    rom[0x110:0x120] = b"(C)GBUB 2026.DEC"
    rom[0x120:0x150] = b"GAME BUB MEGADRIVE CORE BOOT TEST ROM           "
    rom[0x150:0x180] = b"GAME BUB MEGADRIVE CORE BOOT TEST ROM           "
    rom[0x180:0x18E] = b"GM 00000001-00"
    rom[0x190:0x1A0] = b"J6              "
    struct.pack_into(">II", rom, 0x1A0, 0x00000000, 0x0000FFFF)  # ROM start/end
    struct.pack_into(">II", rom, 0x1A8, 0x00FF0000, 0x00FFFFFF)  # RAM start/end
    rom[0x1B0:0x1BC] = b"RA\xF8\x20\x00\x20\x00\x01\x00\x20\xFF\xFF"  # SRAM header
    rom[0x1F0:0x1F8] = b"JUE     "  # Region header (J/U/E)

    # Tiny RTE stub at $01F8
    struct.pack_into(">H", rom, 0x1F8, 0x4E73)

    # Main 68000 boot program at $0200
    a = M68kAsm(0x200)

    # 1. Write 4-byte signature to Battery SRAM ($200001..$200007 odd bytes)
    a.move_b_imm_abs_l(0x5A, 0x00200001)
    a.move_b_imm_abs_l(0xC3, 0x00200003)
    a.move_b_imm_abs_l(0x12, 0x00200005)
    a.move_b_imm_abs_l(0x34, 0x00200007)

    # 1b. Write 68K WRAM test signatures for RetroAchievements RAM tap verification:
    #   $FF0000..$FF0003 (A14=0): words 0x1234, 0x5678 -> RA LE u32 = 0x56781234
    #   $FF4000..$FF4003 (A14=1): words 0xABCD, 0xEF01 -> RA LE u32 = 0xEF01ABCD
    #   $FFFE12 (even 68K byte, Sonic lives): 0x99 -> RA addr 0x00FE13 (byte 3 of 0x00FE10)
    a.movea_l_imm(2, 0x00FF0000)
    a.move_l_imm_an(2, 0x12345678)
    a.movea_l_imm(2, 0x00FF4000)
    a.move_l_imm_an(2, 0xABCDEF01)
    a.move_b_imm_abs_l(0x99, 0x00FFFE12)

    # 2. Setup A0 = VDP_DATA ($C00000), A1 = VDP_CTRL ($C00004)
    a.movea_l_imm(0, 0x00C00000)
    a.movea_l_imm(1, 0x00C00004)

    # VDP Register initialization (Mode 5, H40 320x224, Display ON)
    vdp_regs = [
        0x04,  # R00: Mode Set 1 (H-int off, palette select on)
        0x74,  # R01: Mode Set 2 (Display ON=0x40 | V-int=0x20? Keep V-int OFF -> 0x54: Display ON + DMA + Mode 5)
        0x30,  # R02: Plane A nametable = $C000
        0x28,  # R03: Window nametable  = $A000
        0x07,  # R04: Plane B nametable = $E000
        0x5C,  # R05: Sprite table      = $B800
        0x00,  # R06: Unused
        0x00,  # R07: Background color  = palette 0, index 0
        0x00,  # R08: Unused
        0x00,  # R09: Unused
        0xFF,  # R10: H-int counter
        0x00,  # R11: Mode Set 3 (full screen scroll)
        0x81,  # R12: Mode Set 4 (H40 = 320 px, no interlace, no S/H)
        0x2E,  # R13: H-scroll table    = $B800
        0x00,  # R14: Unused
        0x02,  # R15: Auto-increment    = 2 bytes
        0x01,  # R16: Plane size        = 64 x 32 tiles
        0x00,  # R17: Window H pos
        0x00,  # R18: Window V pos
    ]
    vdp_regs[1] = 0x14  # Display OFF during VRAM bulk load (full VDP FIFO bandwidth), Mode 5 ON
    for idx, val in enumerate(vdp_regs):
        a.move_w_imm_an(1, 0x8000 | (idx << 8) | val)

    # 3. Load CRAM colors 0..5 (command = $C0000000 -> CRAM write at $00)
    # Genesis CRAM format: 0000 BBB0 GGG0 RRR0
    a.move_l_imm_an(1, 0xC0000000)
    cram_colors = [
        0x0800,  # 0: Dark Blue (backdrop)
        0x000E,  # 1: Bright Red
        0x00E0,  # 2: Bright Green
        0x0E00,  # 3: Bright Blue
        0x00EE,  # 4: Bright Yellow
        0x0EEE,  # 5: White
    ]
    for c in cram_colors:
        a.move_w_imm_an(0, c)

    # 4. Load 6 tiles into VRAM starting at $0000 (command = $40000000)
    a.move_l_imm_an(1, 0x40000000)
    # Tile 0: color 0 (backdrop), Tile 1: color 1 (red), Tile 2: color 2 (green),
    # Tile 3: color 3 (blue), Tile 4: color 4 (yellow)
    for color_idx in range(5):
        nibble = color_idx & 0xF
        long_row = (nibble << 28) | (nibble << 24) | (nibble << 20) | (nibble << 16) | \
                   (nibble << 12) | (nibble << 8)  | (nibble << 4)  | nibble
        a.move_l_imm_dn(0, long_row)
        for _ in range(8):
            a.move_l_dn_an(0, 0)

    # Tile 5: White/Dark-Blue checkerboard (0x50505050 / 0x05050505)
    for row in range(8):
        pat = 0x50505050 if (row % 2 == 0) else 0x05050505
        a.move_l_imm_an(0, pat)

    # 5. Clear Plane B ($E000 -> cmd $60000003) and H-scroll ($B800 -> cmd $78000002)
    a.move_l_imm_an(1, 0x60000003)
    a.move_w_imm_dn(1, 64 * 32 - 1)
    a.move_w_imm_dn(0, 0x0000)
    a.label("clr_plane_b")
    a.move_w_dn_an(0, 0)
    a.dbf(1, "clr_plane_b")

    a.move_l_imm_an(1, 0x78000002)
    a.move_l_imm_an(0, 0x00000000)

    # 6. Fill Plane A ($C000 -> cmd $40000003): 28 rows x 64 columns
    #    Cols 0..7 = Tile 1 (Red), 8..15 = Tile 2 (Green), 16..23 = Tile 3 (Blue),
    #    24..31 = Tile 4 (Yellow), 32..39 = Tile 5 (Checkerboard), 40..63 = Tile 0
    a.move_l_imm_an(1, 0x40000003)
    a.move_w_imm_dn(2, 27)  # 28 rows (DBF counts down to -1)
    a.label("row_loop")
    for tile_id, count in [(1, 8), (2, 8), (3, 8), (4, 8), (5, 8), (0, 24)]:
        a.move_w_imm_dn(0, tile_id)
        for _ in range(count):
            a.move_w_dn_an(0, 0)
    a.dbf(2, "row_loop")

    # Turn VDP Display ON (R01 = 0x54: DISP=1, DMA=1, V28, Mode 5)
    a.move_w_imm_an(1, 0x8154)

    # 7. Play audible SN76489 PSG Ch0 tone ($C00011)
    a.move_b_imm_abs_l(0x88, 0x00C00011)  # Ch0 tone low nibble = 8
    a.move_b_imm_abs_l(0x0A, 0x00C00011)  # Ch0 tone high 6 bits = 0x0A -> ~660 Hz
    a.move_b_imm_abs_l(0x90, 0x00C00011)  # Ch0 volume = max (attenuation 0)

    # 8. Configure Controller Port 1 TH as output ($A10009 = $40) and poll forever
    a.move_b_imm_abs_l(0x40, 0x00A10009)
    a.move_b_imm_abs_l(0x40, 0x00A10003)
    a.label("main_loop")
    a.move_b_abs_l_dn(0x00A10003, 3)
    a.bra_w("main_loop")

    code = a.finalize()
    rom[0x200 : 0x200 + len(code)] = code
    return bytes(rom)


def main() -> int:
    out_path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("sim/out/test_boot.bin")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    data = build_rom()
    out_path.write_bytes(data)
    print(f"Wrote 68000 Mega Drive test ROM: {out_path} ({len(data)} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
