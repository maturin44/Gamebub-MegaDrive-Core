// Top-level Verilog wrapper connecting Nuked-MD (MegaDrive_MiSTer) to the
// Game Bub Framework v1.1.0 Chisel core (`HandheldMegaDrive`).
`default_nettype none

module megadrive_gamebub #(
    parameter integer SDRAM_INIT_WAIT = 22000
) (
    input  wire               clock,          // 53.683 MHz (clk_sys)
    input  wire               reset,          // Framework reset (active high)
    input  wire               clockMd,        // 107.366 MHz (clk_md / SDRAM)
    input  wire               clockSdramOut,  // 107.366 MHz @ 270 deg

    input  wire               coreReset,
    input  wire               softReset,
    input  wire               corePause,

    input  wire        [1:0]  cfgRegion,      // 0=Auto, 1=USA, 2=Japan, 3=Europe
    input  wire               cfgSixBtn,      // 1=6-button, 0=3-button
    input  wire               cfgFmMode,      // 0=YM2612, 1=YM3438
    input  wire               cfgAudioFilter, // 1=on, 0=off

    // Host ROM interface (0x3000_0000)
    input  wire               romLoading,
    input  wire               romEnable,
    input  wire               romWrite,
    input  wire        [23:0] romAddress,
    input  wire        [31:0] romDataWrite,
    output wire        [31:0] romDataRead,
    output wire               romDone,
    output wire               sdramReady,

    // Host Save RAM interface (0x4000_0000, 64 KiB)
    input  wire               saveEnable,
    input  wire               saveWrite,
    input  wire        [15:0] saveAddress,
    input  wire        [31:0] saveDataWrite,
    output wire        [31:0] saveDataRead,
    output wire               saveDone,

    // Host RetroAchievements read-only RAM tap (0x6000_0000: 64 KiB 68K WRAM + magic @ 0x600F_FFFC)
    input  wire               raEnable,
    input  wire               raWrite,
    input  wire        [19:0] raAddress,
    output reg         [31:0] raDataRead,
    output reg                raDone,

    // Controls: {z, y, x, mode, start, c, b, a, up, down, left, right}
    input  wire        [11:0] p1Buttons,
    input  wire        [11:0] p2Buttons,

    // VideoV0 (320 x 224, 4:4:4 RGB)
    output wire        [3:0]  videoR,
    output wire        [3:0]  videoG,
    output wire        [3:0]  videoB,
    output wire               videoDataEnable,
    output wire               videoHblank,
    output wire               videoVblank,

    // AudioV0 (signed 16-bit stereo)
    output wire signed [15:0] audioLeft,
    output wire signed [15:0] audioRight,

    // SDRAM (Chip 0, 16-bit)
    output wire               sdramClock,
    output wire               sdramCke,
    output wire               sdramCs,
    output wire               sdramRas,
    output wire               sdramCas,
    output wire               sdramWe,
    output wire        [1:0]  sdramDqm,
    output wire        [1:0]  sdramBank,
    output wire        [12:0] sdramAddress,
    input  wire        [15:0] sdramDataIn,
    output wire        [15:0] sdramDataOut,
    output wire               sdramDataDir
);
    wire clk_sys = clock;
    wire clk_md  = clockMd;

    // -------------------------------------------------------------------------
    // Reset & RAM Clearing FSM (matches MegaDrive_MiSTer MegaDrive.sv:350-378)
    // Clears 64 KiB 68K WRAM to 0x0000 and 8 KiB Z80 RAM to 0xC7 while holding
    // md_board in reset, and stretches softReset for md_board's reset_button.
    // -------------------------------------------------------------------------
    reg        md_reset   = 1'b1;
    reg        btn_reset  = 1'b0;
    reg        s_reset    = 1'b1;
    reg [14:0] ram_rst_a  = 15'd0;
    reg [4:0]  rst_cnt    = 5'd0;
    reg        soft_rst_d = 1'b0;

    reg reset_md = 1'b1;
    always @(posedge clk_md) reset_md <= reset;

    wire any_hard_reset = reset_md || coreReset || romLoading;

    always @(posedge clk_md) begin
        ram_rst_a  <= ram_rst_a + 15'd1;
        soft_rst_d <= softReset;

        if (any_hard_reset) begin
            rst_cnt   <= 5'd0;
            md_reset  <= 1'b1;
            btn_reset <= 1'b0;
            s_reset   <= 1'b1;
        end else if (!soft_rst_d && softReset) begin
            rst_cnt   <= 5'd0;
            btn_reset <= 1'b1;
            s_reset   <= 1'b1;
        end else begin
            if (&ram_rst_a && !(&rst_cnt))
                rst_cnt <= rst_cnt + 5'd1;

            s_reset <= (rst_cnt < 5'd3);
            if (rst_cnt >= 5'd3)
                md_reset <= 1'b0;
            if (&rst_cnt)
                btn_reset <= 1'b0;
        end
    end

    reg [1:0] sys_rst_sync = 2'b11;
    reg       sys_reset    = 1'b1;
    always @(posedge clk_sys) begin
        sys_rst_sync <= {sys_rst_sync[0], s_reset};
        if (sys_rst_sync == 2'b00) sys_reset <= 1'b0;
        if (sys_rst_sync == 2'b11) sys_reset <= 1'b1;
    end

    // -------------------------------------------------------------------------
    // Bus-Safe Pause when Game Bub Menu / Overlay Has Focus
    // (Matches MegaDrive_MiSTer MegaDrive.sv:393-406)
    // -------------------------------------------------------------------------
    reg  dma_68k_req = 1'b0;
    reg  dma_z80_req = 1'b0;
    wire dma_z80_ack;
    wire res_z80;
    wire cart_dma;

    always @(posedge clk_md) begin
        if (corePause && !md_reset && !btn_reset && !romLoading) begin
            dma_z80_req <= 1'b1;
            if ((dma_z80_ack || res_z80) && !cart_dma)
                dma_68k_req <= 1'b1;
        end else begin
            dma_68k_req <= 1'b0;
            dma_z80_req <= 1'b0;
        end
    end

    // -------------------------------------------------------------------------
    // Region Resolution (Auto from ROM Header $01F0-$01F2 or Manual Setting)
    //   cfgRegion: 0=Auto (prefer USA -> Japan -> Europe), 1=USA, 2=Japan, 3=Europe
    // -------------------------------------------------------------------------
    wire hdr_j, hdr_u, hdr_e;
    reg  region_pal = 1'b0;
    reg  region_jap = 1'b0;

    always @(posedge clk_sys) begin
        case (cfgRegion)
            2'd1: begin region_pal <= 1'b0; region_jap <= 1'b0; end // USA (NTSC, Export)
            2'd2: begin region_pal <= 1'b0; region_jap <= 1'b1; end // Japan (NTSC, Domestic)
            2'd3: begin region_pal <= 1'b1; region_jap <= 1'b0; end // Europe (PAL, Export)
            default: begin // Auto from header (prefer USA, then Europe, then Japan)
                if (hdr_u)      begin region_pal <= 1'b0; region_jap <= 1'b0; end
                else if (hdr_j) begin region_pal <= 1'b0; region_jap <= 1'b1; end
                else if (hdr_e) begin region_pal <= 1'b1; region_jap <= 1'b0; end
                else            begin region_pal <= 1'b0; region_jap <= 1'b0; end
            end
        endcase
    end

    // -------------------------------------------------------------------------
    // Nuked-MD Board (`md_board`) + 68K WRAM (64 KiB) + Z80 RAM (8 KiB)
    // -------------------------------------------------------------------------
    wire [14:0] ram_68k_address;
    wire [1:0]  ram_68k_byteena;
    wire [15:0] ram_68k_data;
    wire        ram_68k_wren;
    wire [15:0] ram_68k_o;

    wire [12:0] ram_z80_address;
    wire [7:0]  ram_z80_data;
    wire        ram_z80_wren;
    wire [7:0]  ram_z80_o;

    wire [22:0] cart_addr_22;
    wire [15:0] cart_data;
    wire        cart_data_en;
    wire [15:0] cart_data_wr;
    wire        cart_cs, cart_oe, cart_lwr, cart_uwr, cart_time;

    wire [7:0]  vdp_r, vdp_g, vdp_b;
    wire        vdp_hs_n, vdp_vs_n;
    wire        vdp_hclk1, vdp_de_h, vdp_de_v, vdp_rs1, vdp_m2;

    wire [8:0]  fm_mol, fm_mor;
    wire [9:0]  fm_mol_2612, fm_mor_2612;
    wire [15:0] psg_out;
    wire        fm_clk1, fm_sel23;

    wire [6:0]  pa_i, pa_o, pa_d;
    wire [6:0]  pb_i, pb_o, pb_d;
    wire [6:0]  pc_o, pc_d;

    md_board u_md_board (
        .MCLK2               (clk_md),
        .ext_reset           (md_reset),
        .reset_button        (btn_reset),
        .ext_vres            (1'b0),
        .ext_zres            (1'b0),

        // 68K & Z80 RAM
        .ram_68k_address     (ram_68k_address),
        .ram_68k_byteena     (ram_68k_byteena),
        .ram_68k_data        (ram_68k_data),
        .ram_68k_wren        (ram_68k_wren),
        .ram_68k_o           (ram_68k_o),
        .ram_z80_address     (ram_z80_address),
        .ram_z80_data        (ram_z80_data),
        .ram_z80_wren        (ram_z80_wren),
        .ram_z80_o           (ram_z80_o),

        // Cartridge bus (M3=1 -> Mega Drive mode)
        .M3                  (1'b1),
        .cart_data           (cart_data),
        .cart_data_en        (cart_data_en),
        .cart_address        (cart_addr_22),
        .cart_cs             (cart_cs),
        .cart_oe             (),
        .vdp_dma_oe_early    (cart_oe),
        .cart_lwr            (cart_lwr),
        .cart_uwr            (cart_uwr),
        .cart_time           (cart_time),
        .cart_cas2           (),
        .cart_data_wr        (cart_data_wr),
        .cart_dma            (),
        .vdp_dma             (cart_dma),
        .cart_m3_pause       (1'b0),
        .ext_dtack           (1'b0),
        .pal                 (region_pal),
        .jap                 (region_jap),

        // TMSS disabled (boots directly to cartridge without copyrighted BIOS)
        .tmss_enable         (1'b0),
        .tmss_data           (16'd0),
        .tmss_address        (),

        // Video
        .V_R                 (vdp_r),
        .V_G                 (vdp_g),
        .V_B                 (vdp_b),
        .V_HS                (vdp_hs_n),
        .V_VS                (),
        .V_CS                (),
        .vdp_hsync2          (),
        .vdp_vsync2          (vdp_vs_n),
        .vdp_hclk1           (vdp_hclk1),
        .vdp_intfield        (),
        .vdp_de_h            (vdp_de_h),
        .vdp_de_v            (vdp_de_v),
        .vdp_m5              (),
        .vdp_rs1             (vdp_rs1),
        .vdp_m2              (vdp_m2),
        .vdp_lcb             (),
        .vdp_psg_clk1        (),
        .vdp_cramdot_dis     (1'b1),

        // Audio
        .A_L                 (),
        .A_R                 (),
        .A_L_2612            (),
        .A_R_2612            (),
        .MOL                 (fm_mol),
        .MOR                 (fm_mor),
        .MOL_2612            (fm_mol_2612),
        .MOR_2612            (fm_mor_2612),
        .PSG                 (psg_out),
        .DAC_ch_index        (),
        .fm_sel23            (fm_sel23),
        .fm_clk1             (fm_clk1),
        .ym2612_status_enable(1'b0),

        // Controllers
        .PA_i                (pa_i),
        .PA_o                (pa_o),
        .PA_d                (pa_d),
        .PB_i                (pb_i),
        .PB_o                (pb_o),
        .PB_d                (pb_d),
        .PC_i                (pc_d | pc_o),
        .PC_o                (pc_o),
        .PC_d                (pc_d),

        // Pause / DMA
        .dma_68k_req         (dma_68k_req),
        .dma_z80_req         (dma_z80_req),
        .dma_z80_ack         (dma_z80_ack),
        .res_z80             (res_z80)
    );

    // -------------------------------------------------------------------------
    // RetroAchievements Read-Only 68K WRAM Tap (0x6000_0000, zero CPU stalls)
    // Uses idle Port B of u_ram_68k whenever !md_reset:
    //   0x00000..0x0FFFF: 64 KiB 68K WRAM with Nuked-MD IA14 un-inverted and
    //                     words packed {w1, w0} matching RA Mega Drive LE order.
    //   0xFFFFC:          Capability magic 32'h52414D44 ("RAMD").
    // -------------------------------------------------------------------------
    reg        ra_req_sys    = 1'b0;
    reg        ra_busy_sys   = 1'b0;
    reg [13:0] ra_wbase_sys  = 14'd0;
    reg        ra_ack_sys_d1 = 1'b0;
    reg        ra_ack_sys    = 1'b0;

    reg        ra_req_md_d1  = 1'b0;
    reg        ra_req_md     = 1'b0;
    reg        ra_ack_md     = 1'b0;
    reg [1:0]  ra_md_state   = 2'd0;
    reg [13:0] ra_wbase_md   = 14'd0;
    reg        ra_md_hi      = 1'b0;
    reg [15:0] ra_w0_md      = 16'd0;
    reg [31:0] ra_rdata_md   = 32'd0;

    wire [14:0] ram_68k_b_addr = md_reset ? ram_rst_a : {ra_wbase_md, ra_md_hi};
    wire [15:0] ram_68k_b_q;

    always @(posedge clk_sys) begin
        if (reset) begin
            ra_req_sys    <= 1'b0;
            ra_busy_sys   <= 1'b0;
            ra_wbase_sys  <= 14'd0;
            ra_ack_sys_d1 <= 1'b0;
            ra_ack_sys    <= 1'b0;
            raDataRead    <= 32'd0;
            raDone        <= 1'b0;
        end else begin
            ra_ack_sys_d1 <= ra_ack_md;
            ra_ack_sys    <= ra_ack_sys_d1;
            raDone        <= 1'b0;

            if (ra_busy_sys) begin
                if (ra_ack_sys == ra_req_sys) begin
                    raDataRead  <= ra_rdata_md;
                    raDone      <= 1'b1;
                    ra_busy_sys <= 1'b0;
                end
            end else if (raEnable && !raDone) begin
                if (!raWrite && (raAddress[19:2] == 18'h3FFFF)) begin
                    raDataRead <= 32'h52414D44; // "RAMD"
                    raDone     <= 1'b1;
                end else if (raWrite || (raAddress[19:16] != 4'h0)) begin
                    raDataRead <= 32'd0;
                    raDone     <= 1'b1;
                end else begin
                    // Un-invert Nuked-MD IA14 (VA[13] = byte address bit 14)
                    ra_wbase_sys <= {raAddress[15], ~raAddress[14], raAddress[13:2]};
                    ra_req_sys   <= ~ra_req_sys;
                    ra_busy_sys  <= 1'b1;
                end
            end
        end
    end

    always @(posedge clk_md) begin
        if (reset) begin
            ra_req_md_d1 <= 1'b0;
            ra_req_md    <= 1'b0;
            ra_ack_md    <= 1'b0;
            ra_md_state  <= 2'd0;
            ra_wbase_md  <= 14'd0;
            ra_md_hi     <= 1'b0;
            ra_w0_md     <= 16'd0;
            ra_rdata_md  <= 32'd0;
        end else begin
            ra_req_md_d1 <= ra_req_sys;
            ra_req_md    <= ra_req_md_d1;

            case (ra_md_state)
                2'd0: begin // IDLE
                    if (ra_req_md != ra_ack_md) begin
                        if (md_reset) begin
                            ra_rdata_md <= 32'd0;
                            ra_ack_md   <= ra_req_md;
                        end else begin
                            ra_wbase_md <= ra_wbase_sys;
                            ra_md_hi    <= 1'b0;
                            ra_md_state <= 2'd1;
                        end
                    end
                end
                2'd1: begin // BRAM reading w0; advance address to w1
                    ra_md_hi    <= 1'b1;
                    ra_md_state <= 2'd2;
                end
                2'd2: begin // ram_68k_b_q holds w0; BRAM reading w1
                    ra_w0_md    <= ram_68k_b_q;
                    ra_md_state <= 2'd3;
                end
                default: begin // ram_68k_b_q holds w1
                    ra_rdata_md <= {ram_68k_b_q, ra_w0_md};
                    ra_ack_md   <= ra_req_md;
                    ra_md_state <= 2'd0;
                end
            endcase
        end
    end

    dpram #(
        .addr_width (15),
        .data_width (16)
    ) u_ram_68k (
        .clock     (clk_md),
        .address_a (ram_68k_address),
        .data_a    (ram_68k_data),
        .enable_a  (1'b1),
        .wren_a    (ram_68k_wren),
        .byteena_a (ram_68k_byteena),
        .q_a       (ram_68k_o),
        .address_b (ram_68k_b_addr),
        .data_b    (16'h0000),
        .enable_b  (1'b1),
        .wren_b    (md_reset),
        .q_b       (ram_68k_b_q)
    );

    dpram #(
        .addr_width (13),
        .data_width (8)
    ) u_ram_z80 (
        .clock     (clk_md),
        .address_a (ram_z80_address),
        .data_a    (ram_z80_data),
        .enable_a  (1'b1),
        .wren_a    (ram_z80_wren),
        .byteena_a (1'b1),
        .q_a       (ram_z80_o),
        .address_b (ram_rst_a[12:0]),
        .data_b    (8'hC7),
        .enable_b  (1'b1),
        .wren_b    (md_reset),
        .q_b       ()
    );

    // -------------------------------------------------------------------------
    // Cartridge, SDRAM, and 64 KiB Battery Save RAM
    // -------------------------------------------------------------------------
    md_cartridge #(
        .SDRAM_INIT_WAIT (SDRAM_INIT_WAIT)
    ) u_cartridge (
        .clk_sys         (clk_sys),
        .clk_md          (clk_md),
        .clk_sdram_out   (clockSdramOut),
        .reset_sdram     (reset),
        .reset_core      (md_reset),

        .rom_loading     (romLoading),
        .rom_enable      (romEnable),
        .rom_write       (romWrite),
        .rom_address     (romAddress),
        .rom_data_write  (romDataWrite),
        .rom_data_read   (romDataRead),
        .rom_done        (romDone),
        .sdram_ready     (sdramReady),

        .save_enable     (saveEnable),
        .save_write      (saveWrite),
        .save_address    (saveAddress),
        .save_data_write (saveDataWrite),
        .save_data_read  (saveDataRead),
        .save_done       (saveDone),

        .hdr_j           (hdr_j),
        .hdr_u           (hdr_u),
        .hdr_e           (hdr_e),

        .cart_addr       (cart_addr_22),
        .cart_data       (cart_data),
        .cart_data_wr    (cart_data_wr),
        .cart_cs         (cart_cs),
        .cart_oe         (cart_oe),
        .cart_lwr        (cart_lwr),
        .cart_uwr        (cart_uwr),
        .cart_time       (cart_time),
        .cart_data_en    (cart_data_en),

        .sdram_clk       (sdramClock),
        .sdram_cke       (sdramCke),
        .sdram_cs        (sdramCs),
        .sdram_ras       (sdramRas),
        .sdram_cas       (sdramCas),
        .sdram_we        (sdramWe),
        .sdram_dqm       (sdramDqm),
        .sdram_bank      (sdramBank),
        .sdram_address   (sdramAddress),
        .sdram_data_in   (sdramDataIn),
        .sdram_data_out  (sdramDataOut),
        .sdram_data_dir  (sdramDataDir)
    );

    // -------------------------------------------------------------------------
    // Video Bridge (320 x 224, 4:4:4 RGB -> Game Bub VideoV0)
    // -------------------------------------------------------------------------
    md_video_bridge u_video_bridge (
        .clk_md       (clk_md),
        .clk_sys      (clk_sys),
        .reset        (sys_reset || coreReset),
        .pause        (corePause),
        .vdp_r        (vdp_r),
        .vdp_g        (vdp_g),
        .vdp_b        (vdp_b),
        .vdp_hs_n     (vdp_hs_n),
        .vdp_vs_n     (vdp_vs_n),
        .vdp_hclk1    (vdp_hclk1),
        .vdp_de_h     (vdp_de_h),
        .vdp_de_v     (vdp_de_v),
        .vdp_rs1      (vdp_rs1),
        .vdp_m2       (vdp_m2),
        .video_r      (videoR),
        .video_g      (videoG),
        .video_b      (videoB),
        .video_de     (videoDataEnable),
        .video_hblank (videoHblank),
        .video_vblank (videoVblank)
    );

    // -------------------------------------------------------------------------
    // Audio Bridge (YM2612/YM3438 FM + PSG -> Game Bub AudioV0)
    // -------------------------------------------------------------------------
    md_audio_bridge u_audio_bridge (
        .clk        (clk_sys),
        .reset      (sys_reset),
        .mute       (coreReset || corePause || dma_z80_req),
        .fm_mode    (cfgFmMode),
        .lpf_enable (cfgAudioFilter),
        .fm_clk1    (fm_clk1),
        .fm_sel23   (fm_sel23),
        .MOL        (fm_mol),
        .MOR        (fm_mor),
        .MOL_2612   (fm_mol_2612),
        .MOR_2612   (fm_mor_2612),
        .PSG        (psg_out),
        .audio_l    (audioLeft),
        .audio_r    (audioRight)
    );

    // -------------------------------------------------------------------------
    // Player 1 & Player 2 Mega Drive Controllers (3-Button / 6-Button)
    // -------------------------------------------------------------------------
    md_pad_io u_pad1 (
        .clk       (clk_sys),
        .reset     (sys_reset),
        .mode_6btn (cfgSixBtn),
        .buttons   (p1Buttons),
        .port_in   (pa_o),
        .port_dir  (pa_d),
        .port_out  (pa_i)
    );

    md_pad_io u_pad2 (
        .clk       (clk_sys),
        .reset     (sys_reset),
        .mode_6btn (cfgSixBtn),
        .buttons   (p2Buttons),
        .port_in   (pb_o),
        .port_dir  (pb_d),
        .port_out  (pb_i)
    );
endmodule

`default_nettype wire
