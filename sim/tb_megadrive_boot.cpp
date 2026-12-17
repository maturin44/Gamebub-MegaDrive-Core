// Full-Core Verilator Boot & Video/Audio/SRAM Verification Harness
//
// Instantiates `megadrive_gamebub` (Nuked-MD + md_cartridge + md_sdram +
// md_video_bridge + md_audio_bridge + md_pad_io) with a cycle-accurate
// behavioral SDR SDRAM model (CL=2, BL=1, 270 deg phase), uploads a real
// 68000 Mega Drive ROM via HostV0 32-bit little-endian transactions, runs
// full frames, validates exact 320x224 VideoV0 framing + color bars +
// non-zero audio + 68000 battery SRAM persistence, and writes frame.ppm.

#include "Vmegadrive_gamebub.h"
#include "Vmegadrive_gamebub___024root.h"
#include "verilated.h"

#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <vector>

// Behavioral SDR SDRAM chip (32 MiB = 16M x 16-bit, CL=2, BL=1)
struct SdrSdramModel {
    static constexpr size_t NUM_WORDS = 8 * 1024 * 1024; // 16 MiB backed in sim (ROM @ 0..8 MiB, Save @ 8 MiB)
    std::vector<uint16_t> mem;
    uint16_t active_row[4]{};
    bool bank_open[4]{};
    bool mode_loaded = false;
    int refreshes = 0;

    // CL=2 read pipeline
    uint16_t rd_pipe0 = 0xFFFF, rd_pipe1 = 0xFFFF;
    bool rd_v0 = false, rd_v1 = false;
    uint16_t dq_out = 0xFFFF;

    SdrSdramModel() : mem(NUM_WORDS, 0xFFFF) {}

    void on_sdram_posedge(bool cke, bool ncs, bool nras, bool ncas, bool nwe,
                          uint8_t ba, uint16_t a, uint8_t dqm,
                          uint16_t dq_in, bool dq_oe) {
        if (!cke || ncs) return;

        // Output CL=2 data from 2 SDRAM cycles ago
        dq_out = rd_v1 ? rd_pipe1 : 0xFFFF;
        rd_v1 = rd_v0;
        rd_pipe1 = rd_pipe0;
        rd_v0 = false;

        uint8_t cmd = ((nras ? 1 : 0) << 2) | ((ncas ? 1 : 0) << 1) | (nwe ? 1 : 0);
        ba &= 3;
        switch (cmd) {
            case 2: // PRECHARGE
                if (a & (1u << 10)) {
                    for (int b = 0; b < 4; ++b) bank_open[b] = false;
                } else {
                    bank_open[ba] = false;
                }
                break;
            case 1: // AUTO REFRESH
                refreshes++;
                break;
            case 0: // LOAD MODE
                mode_loaded = true;
                break;
            case 3: // ACTIVE
                active_row[ba] = a & 0x1FFF;
                bank_open[ba] = true;
                break;
            case 4: { // WRITE
                uint32_t addr = (uint32_t(ba) << 22) | (uint32_t(active_row[ba]) << 9) | (a & 0x1FF);
                if (addr < NUM_WORDS && dq_oe) {
                    uint16_t cur = mem[addr];
                    if (!(dqm & 1)) cur = (cur & 0xFF00u) | (dq_in & 0x00FFu);
                    if (!(dqm & 2)) cur = (cur & 0x00FFu) | (dq_in & 0xFF00u);
                    mem[addr] = cur;
                }
                if (a & (1u << 10)) bank_open[ba] = false;
                break;
            }
            case 5: { // READ
                uint32_t addr = (uint32_t(ba) << 22) | (uint32_t(active_row[ba]) << 9) | (a & 0x1FF);
                rd_pipe0 = (addr < NUM_WORDS) ? mem[addr] : 0xFFFF;
                rd_v0 = true;
                if (a & (1u << 10)) bank_open[ba] = false;
                break;
            }
            default:
                break;
        }
    }
};

struct FrameCapture {
    static constexpr int W = 320;
    static constexpr int H = 224;
    uint8_t fb[H][W][3]{};
    int x = 0, y = 0;
    bool prev_vblank = true;
    bool prev_hblank = true;
    int pixels_in_frame = 0;
    int frames_completed = 0;
    int last_frame_pixels = 0;
    int last_frame_lines = 0;

    // Exact replica of Game Bub HandheldTop.scala lines 920-980
    void on_sys_posedge(bool vblank, bool hblank, bool de, uint8_t r4, uint8_t g4, uint8_t b4) {
        bool vblank_edge = vblank && !prev_vblank;
        bool hblank_edge = hblank && !prev_hblank;

        if (de && !vblank && !hblank) {
            if (x >= 0 && x < W && y >= 0 && y < H) {
                fb[y][x][0] = uint8_t((r4 << 4) | r4);
                fb[y][x][1] = uint8_t((g4 << 4) | g4);
                fb[y][x][2] = uint8_t((b4 << 4) | b4);
            }
            pixels_in_frame++;
        }

        if (vblank_edge) {
            frames_completed++;
            last_frame_pixels = pixels_in_frame;
            last_frame_lines = y;
            pixels_in_frame = 0;
        }

        if (vblank) {
            x = 0;
            y = 0;
        } else if (hblank) {
            if (hblank_edge) {
                x = 0;
                y++;
            }
        } else if (de) {
            x++;
        }

        prev_vblank = vblank;
        prev_hblank = hblank;
    }

    void write_ppm(const char* path) const {
        std::ofstream f(path, std::ios::binary);
        f << "P6\n" << W << " " << H << "\n255\n";
        f.write(reinterpret_cast<const char*>(fb), sizeof(fb));
    }
};

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    const char* rom_path = (argc > 1) ? argv[1] : "sim/out/test_boot.bin";
    const char* ppm_path = (argc > 2) ? argv[2] : "sim/out/frame.ppm";

    std::ifstream rf(rom_path, std::ios::binary);
    if (!rf) {
        std::cerr << "ERROR: cannot open ROM " << rom_path << "\n";
        return 1;
    }
    std::vector<uint8_t> rom((std::istreambuf_iterator<char>(rf)), std::istreambuf_iterator<char>());
    if (rom.empty() || (rom.size() % 4) != 0) {
        std::cerr << "ERROR: ROM size must be non-empty multiple of 4\n";
        return 1;
    }

    Vmegadrive_gamebub dut;
    SdrSdramModel sdram;
    FrameCapture cap;

    // Initial pin states
    dut.clock = 0;
    dut.clockMd = 0;
    dut.clockSdramOut = 0;
    dut.reset = 1;
    dut.coreReset = 1;
    dut.softReset = 0;
    dut.corePause = 0;
    dut.cfgRegion = 0;      // Auto from header
    dut.cfgSixBtn = 1;      // 6-button
    dut.cfgFmMode = 0;      // YM2612
    dut.cfgAudioFilter = 1; // Filter on
    dut.romLoading = 0;
    dut.romEnable = 0;
    dut.romWrite = 0;
    dut.romAddress = 0;
    dut.romDataWrite = 0;
    dut.saveEnable = 0;
    dut.saveWrite = 0;
    dut.saveAddress = 0;
    dut.saveDataWrite = 0;
    dut.raEnable = 0;
    dut.raWrite = 0;
    dut.raAddress = 0;
    dut.p1Buttons = 0;
    dut.p2Buttons = 0;
    dut.sdramDataIn = 0xFFFF;
    dut.eval();

    uint64_t md_cycles = 0;
    int64_t audio_nonzero_samples = 0;
    int16_t audio_min = 0, audio_max = 0;

    // Advance one full clk_md cycle (with clk_sys = clk_md / 2, and SDRAM sampling at 270 deg)
    auto tick_md = [&]() {
        bool sys_rise = ((md_cycles & 1) == 0);
        // Phase 0 deg: rising edge of clk_md (and clk_sys on even md_cycles)
        dut.sdramDataIn = sdram.dq_out;
        dut.clockMd = 1;
        dut.clock = sys_rise ? 1 : 0;
        dut.eval();

        if (sys_rise) {
            cap.on_sys_posedge(dut.videoVblank, dut.videoHblank, dut.videoDataEnable,
                               dut.videoR, dut.videoG, dut.videoB);
            int16_t al = static_cast<int16_t>(dut.audioLeft);
            if (al != 0) audio_nonzero_samples++;
            if (al < audio_min) audio_min = al;
            if (al > audio_max) audio_max = al;
        }

        // Phase 180 deg: falling edge of clk_md
        dut.clockMd = 0;
        dut.eval();

        // Phase 270 deg: rising edge of clockSdramOut -> SDRAM samples outputs driven at phase 0
        dut.clockSdramOut = 1;
        sdram.on_sdram_posedge(dut.sdramCke, dut.sdramCs, dut.sdramRas, dut.sdramCas, dut.sdramWe,
                               dut.sdramBank, dut.sdramAddress, dut.sdramDqm,
                               dut.sdramDataOut, dut.sdramDataDir);
        dut.eval();

        dut.clockSdramOut = 0;
        dut.eval();
        md_cycles++;
    };

    auto tick_sys = [&]() {
        // Ensure we align to a full clk_sys period (2 clk_md cycles)
        tick_md();
        tick_md();
    };

    // 1. Release framework reset and wait for SDRAM JEDEC initialization
    for (int i = 0; i < 10; ++i) tick_sys();
    dut.reset = 0;
    int wait_sd = 0;
    while (!dut.sdramReady && wait_sd < 50000) {
        tick_sys();
        wait_sd++;
    }
    if (!dut.sdramReady) {
        std::cerr << "FAIL: SDRAM never became ready\n";
        return 1;
    }
    std::cout << "SDRAM ready after " << wait_sd << " sys cycles (refreshes=" << sdram.refreshes << ")\n";

    // 2. Upload ROM via HostV0 32-bit little-endian interface (exact Game Bub QSPI protocol)
    dut.romLoading = 1;
    tick_sys();
    for (size_t off = 0; off < rom.size(); off += 4) {
        uint32_t w = uint32_t(rom[off]) | (uint32_t(rom[off + 1]) << 8) |
                     (uint32_t(rom[off + 2]) << 16) | (uint32_t(rom[off + 3]) << 24);
        dut.romAddress = uint32_t(off);
        dut.romDataWrite = w;
        dut.romWrite = 1;
        dut.romEnable = 1;
        int t = 0;
        do {
            tick_sys();
            t++;
        } while (!dut.romDone && t < 200);
        if (!dut.romDone) {
            std::cerr << "FAIL: ROM write timeout at offset " << off << "\n";
            return 1;
        }
        dut.romEnable = 0;
        dut.romWrite = 0;
        tick_sys();
    }
    dut.romLoading = 0;
    tick_sys();

    // 3. Verify HostV0 ROM readback on first 16 bytes + header at 0x100
    for (uint32_t off : {0x000u, 0x004u, 0x100u, 0x1F0u, 0x200u}) {
        uint32_t exp = uint32_t(rom[off]) | (uint32_t(rom[off + 1]) << 8) |
                       (uint32_t(rom[off + 2]) << 16) | (uint32_t(rom[off + 3]) << 24);
        dut.romAddress = off;
        dut.romWrite = 0;
        dut.romEnable = 1;
        int t = 0;
        do {
            tick_sys();
            t++;
        } while (!dut.romDone && t < 200);
        uint32_t got = dut.romDataRead;
        dut.romEnable = 0;
        tick_sys();
        if (got != exp) {
            std::cerr << "FAIL: ROM readback mismatch at 0x" << std::hex << off
                      << " exp=0x" << exp << " got=0x" << got << std::dec << "\n";
            return 1;
        }
    }
    std::cout << "HostV0 ROM upload & readback verified (" << rom.size() << " bytes)\n";

    // 4. Release coreReset -> boot 68000 & run until 2 full frames have completed
    dut.coreReset = 0;
    const uint64_t max_md_cycles = 5'500'000; // ~3 NTSC frames at 107.37 MHz
    uint64_t start_cyc = md_cycles;
    while (cap.frames_completed < 2 && (md_cycles - start_cyc) < max_md_cycles) {
        tick_md();
    }

    std::cout << "Simulated " << (md_cycles - start_cyc) << " clk_md cycles: "
              << "frames=" << cap.frames_completed
              << " last_pixels=" << cap.last_frame_pixels
              << " last_lines=" << cap.last_frame_lines
              << " audio_nonzero=" << audio_nonzero_samples
              << " audio_range=[" << audio_min << ", " << audio_max << "]\n";

    if (cap.frames_completed < 2) {
        std::cerr << "FAIL: expected >= 2 completed video frames, got " << cap.frames_completed << "\n";
        return 1;
    }
    if (cap.last_frame_pixels != 320 * 224 || cap.last_frame_lines != 224) {
        std::cerr << "FAIL: expected exact 320x224=71680 pixels & 224 lines, got "
                  << cap.last_frame_pixels << " pixels, " << cap.last_frame_lines << " lines\n";
        return 1;
    }

    // 5. Save rendered frame and check the 5 vertical color bars at row y=112:
    //    x=32  -> Red   (R>180, G<30,  B<30)
    //    x=96  -> Green (R<30,  G>180, B<30)
    //    x=160 -> Blue  (R<30,  G<30,  B>180)
    //    x=224 -> Yellow(R>180, G>180, B<30)
    //    x=288 -> White (R>180, G>180, B>180) (even row, even pixel of checker)
    cap.write_ppm(ppm_path);
    auto px = [&](int x, int y) {
        printf("  pixel(%3d,%3d) = RGB(%3d, %3d, %3d)\n", x, y, cap.fb[y][x][0], cap.fb[y][x][1], cap.fb[y][x][2]);
    };
    px(32, 112);
    px(96, 112);
    px(160, 112);
    px(224, 112);
    px(288, 112);

    bool color_ok =
        (cap.fb[112][32][0]  > 180 && cap.fb[112][32][1]  < 30  && cap.fb[112][32][2]  < 30)  &&
        (cap.fb[112][96][0]  < 30  && cap.fb[112][96][1]  > 180 && cap.fb[112][96][2]  < 30)  &&
        (cap.fb[112][160][0] < 30  && cap.fb[112][160][1] < 30  && cap.fb[112][160][2] > 180) &&
        (cap.fb[112][224][0] > 180 && cap.fb[112][224][1] > 180 && cap.fb[112][224][2] < 30)  &&
        (cap.fb[112][288][0] > 180 && cap.fb[112][288][1] > 180 && cap.fb[112][288][2] > 180);

    // Also verify final scanline y=223 rendered (not black padded)
    if (cap.fb[223][32][0] < 180) {
        std::cerr << "FAIL: bottom scanline y=223 was not flushed (R=" << int(cap.fb[223][32][0]) << ")\n";
        return 1;
    }

    // 6. Read back Battery Save RAM via HostV0 (0x4000_0000) and verify 68000 wrote 5A C3 12 34!
    dut.saveAddress = 0;
    dut.saveWrite = 0;
    dut.saveEnable = 1;
    int st = 0;
    do {
        tick_sys();
        st++;
    } while (!dut.saveDone && st < 200);
    if (!dut.saveDone) {
        std::cerr << "FAIL: HostV0 Save RAM read timeout!\n";
        return 1;
    }
    uint32_t sav0 = dut.saveDataRead;
    dut.saveEnable = 0;
    tick_sys();
    printf("  HostV0 Save RAM word[0] = 0x%08X (expected 0x3412C35A)\n", sav0);

    if (!color_ok) {
        std::cerr << "FAIL: rendered VDP colorbar pixels did not match expected RGB values!\n";
        return 1;
    }

    if (audio_nonzero_samples < 100 || (audio_max - audio_min) < 100) {
        std::cerr << "FAIL: expected non-zero PSG audio output!\n";
        return 1;
    }

    if (sav0 != 0x3412C35Au) {
        std::cerr << "FAIL: 68000 SRAM write / HostV0 readback mismatch!\n";
        return 1;
    }

    // 7. Verify RetroAchievements Read-Only 68K WRAM Tap (0x6000_0000) & RAMD magic
    auto ra_read32 = [&](uint32_t off) -> uint32_t {
        dut.raAddress = off & 0xFFFFFu;
        dut.raWrite = 0;
        dut.raEnable = 1;
        int rt = 0;
        do {
            tick_sys();
            rt++;
        } while (!dut.raDone && rt < 200);
        if (!dut.raDone) {
            std::cerr << "FAIL: RA tap read timeout at 0x" << std::hex << off << std::dec << "\n";
            std::exit(1);
        }
        uint32_t v = dut.raDataRead;
        dut.raEnable = 0;
        tick_sys();
        return v;
    };
    const uint32_t ra_magic = ra_read32(0xFFFFCu);
    const uint32_t ra_w0    = ra_read32(0x00000u);
    const uint32_t ra_w4k   = ra_read32(0x04000u);
    const uint32_t ra_lives = ra_read32(0x0FE10u);
    printf("  RA Tap magic=0x%08X (exp 0x52414D44), WRAM[0]=0x%08X (exp 0x56781234), WRAM[0x4000]=0x%08X (exp 0xEF01ABCD), WRAM[0xFE10]=0x%08X (byte3 exp 0x99)\n",
           ra_magic, ra_w0, ra_w4k, ra_lives);
    if (ra_magic != 0x52414D44u || ra_w0 != 0x56781234u || ra_w4k != 0xEF01ABCDu || ((ra_lives >> 24) & 0xFFu) != 0x99u) {
        std::cerr << "FAIL: RetroAchievements 68K WRAM tap verification mismatch!\n";
        return 1;
    }

    std::cout << "PASS: Full 68000 MegaDrive boot, 320x224 VDP colorbars, PSG audio, SRAM, and RA 68K WRAM tap verified!\n";
    return 0;
}
