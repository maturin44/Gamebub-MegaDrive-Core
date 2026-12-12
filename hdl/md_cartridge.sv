// Mega Drive Cartridge Controller + Game Bub Host ROM/Save Bridge
//
// Features:
//  - Up to 8 MiB linear ROM in Game Bub SDRAM (Chip 0)
//  - Super Street Fighter II / Mega EverDrive 512 KiB bank mapper ($A130F1-$A130FF)
//  - 64 KiB battery-backed SRAM ($200000-$3FFFFF) mapped to dual-clock BRAM
//    for zero-copy Game Bub HostV0 load/save at 0x4000_0000
//  - Automatic ROM header region detection ($01F0-$01F2)
//  - Big-endian 68000 word byte-swapping on HostV0 32-bit ROM upload/readback
`default_nettype none

module md_cartridge #(
    parameter integer SDRAM_INIT_WAIT = 22000
) (
    input  wire        clk_sys,       // 53.683 MHz (HostV0 / Framework clock)
    input  wire        clk_md,        // 107.366 MHz (md_board + SDRAM clock)
    input  wire        clk_sdram_out, // 107.366 MHz @ 270 deg
    input  wire        reset_sdram,   // Active-high reset for SDRAM controller
    input  wire        reset_core,    // Active-high reset for cartridge mapper state

    // Host ROM interface (clk_sys, 0x3000_0000)
    input  wire        rom_loading,
    input  wire        rom_enable,
    input  wire        rom_write,
    input  wire [23:0] rom_address,
    input  wire [31:0] rom_data_write,
    output reg  [31:0] rom_data_read,
    output reg         rom_done,
    output wire        sdram_ready,

    // Host Save RAM interface (clk_sys, 0x4000_0000, 64 KiB)
    input  wire        save_enable,
    input  wire        save_write,
    input  wire [15:0] save_address,
    input  wire [31:0] save_data_write,
    output wire [31:0] save_data_read,
    output reg         save_done,

    // Auto-detected ROM header region flags (clk_sys)
    output reg         hdr_j,
    output reg         hdr_u,
    output reg         hdr_e,

    // Mega Drive cartridge bus (clk_md)
    input  wire [23:1] cart_addr,
    output reg  [15:0] cart_data,
    input  wire [15:0] cart_data_wr,
    input  wire        cart_cs,
    input  wire        cart_oe,
    input  wire        cart_lwr,
    input  wire        cart_uwr,
    input  wire        cart_time,
    output wire        cart_data_en,

    // Physical SDRAM pins (Chip 0)
    output wire        sdram_clk,
    output wire        sdram_cke,
    output wire        sdram_cs,
    output wire        sdram_ras,
    output wire        sdram_cas,
    output wire        sdram_we,
    output wire [1:0]  sdram_dqm,
    output wire [1:0]  sdram_bank,
    output wire [12:0] sdram_address,
    input  wire [15:0] sdram_data_in,
    output wire [15:0] sdram_data_out,
    output wire        sdram_data_dir
);
    // -------------------------------------------------------------------------
    // SDRAM Controller (clk_md)
    // Memory map in 32 MiB SDRAM Chip 0 (word addresses [24:1]):
    //   0x000000 .. 0x3FFFFF : Cartridge ROM (up to 8 MiB, 68K big-endian words)
    //   0x400000 .. 0x407FFF : 64 KiB Battery Save RAM (packed 2 odd bytes/word)
    // -------------------------------------------------------------------------
    reg  [24:1] host_sd_addr;
    reg  [15:0] host_sd_din;
    reg         host_sd_wr;
    reg         host_sd_req;
    wire        host_sd_ack;
    wire [15:0] host_sd_dout;

    reg  [24:1] cart_sd_addr;
    reg  [15:0] cart_sd_din;
    reg         cart_sd_wrl;
    reg         cart_sd_wrh;
    reg         cart_sd_req;
    wire        cart_sd_ack;
    wire [15:0] cart_sd_dout;
    wire        sdram_ready_md;

    md_sdram #(
        .INIT_WAIT_CYCLES (SDRAM_INIT_WAIT)
    ) u_sdram (
        .clk          (clk_md),
        .clk_out      (clk_sdram_out),
        .init         (reset_sdram),
        .ready        (sdram_ready_md),

        .SDRAM_DQ_IN  (sdram_data_in),
        .SDRAM_DQ_OUT (sdram_data_out),
        .SDRAM_DQ_OE  (sdram_data_dir),
        .SDRAM_A      (sdram_address),
        .SDRAM_DQM    (sdram_dqm),
        .SDRAM_BA     (sdram_bank),
        .SDRAM_nCS    (sdram_cs),
        .SDRAM_nWE    (sdram_we),
        .SDRAM_nRAS   (sdram_ras),
        .SDRAM_nCAS   (sdram_cas),
        .SDRAM_CLK    (sdram_clk),
        .SDRAM_CKE    (sdram_cke),

        .addr0        (host_sd_addr),
        .wrl0         (host_sd_wr),
        .wrh0         (host_sd_wr),
        .din0         (host_sd_din),
        .dout0        (host_sd_dout),
        .req0         (host_sd_req),
        .ack0         (host_sd_ack),

        .addr1        (cart_sd_addr),
        .wrl1         (cart_sd_wrl),
        .wrh1         (cart_sd_wrh),
        .din1         (cart_sd_din),
        .dout1        (cart_sd_dout),
        .req1         (cart_sd_req),
        .ack1         (cart_sd_ack)
    );

    reg sdram_ready_sys;
    always @(posedge clk_sys) sdram_ready_sys <= sdram_ready_md;
    assign sdram_ready = sdram_ready_sys;

    // -------------------------------------------------------------------------
    // Host ROM (0x3000_0000) & Save RAM (0x4000_0000) FSM (clk_sys -> SDRAM Port 0)
    //
    // SpiReceiverFifo delivers 32-bit little-endian file bytes:
    //   ROM:  byte-swap each 16-bit halfword into 68K big-endian word order.
    //   Save: store raw little-endian bytes (word0={b1,b0}, word1={b3,b2}) at
    //         SDRAM word base 24'h400000 (byte offset 8 MiB).
    // -------------------------------------------------------------------------
    localparam [2:0]
        H_IDLE   = 3'd0,
        H_WORD0  = 3'd1,
        H_WORD1  = 3'd2,
        H_DONE   = 3'd3;

    reg [2:0]  h_state = H_IDLE;
    reg        h_is_save;
    reg        h_is_write;
    reg [23:2] h_word32_addr;
    reg [31:0] h_wdata;
    reg [15:0] h_rdata0;
    reg        rom_loading_d;
    reg [31:0] save_rdata_reg;

    assign save_data_read = save_rdata_reg;

    // Track ROM size & address mirror mask (in 16-bit words)
    reg [24:1] rom_mask     = 24'h0;
    reg [24:1] rom_sz_words = 24'h0;

    // Helper: parse single Mega Drive ROM header region ASCII character
    function automatic [2:0] parse_region_char(input [7:0] ch);
        reg [3:0] hex_nib;
        begin
            parse_region_char = 3'b000; // {E, U, J}
            if (ch == 8'h4A)      parse_region_char = 3'b001; // 'J'
            else if (ch == 8'h55) parse_region_char = 3'b010; // 'U'
            else if (ch == 8'h45) parse_region_char = 3'b100; // 'E'
            else if (ch >= 8'h30 && ch <= 8'h39) begin        // '0'..'9' hex region bitmask
                hex_nib = ch[3:0];
                parse_region_char = {hex_nib[3], hex_nib[2], hex_nib[0]};
            end else if (ch >= 8'h41 && ch <= 8'h46) begin    // 'A'..'F' hex region bitmask
                hex_nib = ch[3:0] + 4'd9;
                parse_region_char = {hex_nib[3], hex_nib[2], hex_nib[0]};
            end
        end
    endfunction

    wire [2:0] r_b0 = parse_region_char(rom_data_write[7:0]);
    wire [2:0] r_b1 = parse_region_char(rom_data_write[15:8]);
    wire [2:0] r_b2 = parse_region_char(rom_data_write[23:16]);

    always @(posedge clk_sys) begin
        if (reset_sdram) begin
            h_state        <= H_IDLE;
            h_is_save      <= 1'b0;
            h_is_write     <= 1'b0;
            host_sd_req    <= 1'b0;
            host_sd_wr     <= 1'b0;
            host_sd_addr   <= 24'd0;
            host_sd_din    <= 16'd0;
            rom_done       <= 1'b0;
            rom_data_read  <= 32'd0;
            save_done      <= 1'b0;
            save_rdata_reg <= 32'd0;
            rom_mask       <= 24'd0;
            rom_sz_words   <= 24'd0;
            rom_loading_d  <= 1'b0;
            hdr_j          <= 1'b0;
            hdr_u          <= 1'b0;
            hdr_e          <= 1'b0;
        end else begin
            rom_loading_d <= rom_loading;
            if (!rom_loading_d && rom_loading) begin
                rom_mask     <= 24'd0;
                rom_sz_words <= 24'd0;
                hdr_j        <= 1'b0;
                hdr_u        <= 1'b0;
                hdr_e        <= 1'b0;
            end

            case (h_state)
                H_IDLE: begin
                    rom_done  <= 1'b0;
                    save_done <= 1'b0;
                    if (rom_enable && sdram_ready_sys) begin
                        h_is_save     <= 1'b0;
                        h_is_write    <= rom_write;
                        h_word32_addr <= rom_address[23:2];
                        h_wdata       <= rom_data_write;

                        // Issue ROM word 0 (68K big-endian byte-swapped)
                        host_sd_addr  <= {1'b0, rom_address[23:2], 1'b0};
                        host_sd_din   <= {rom_data_write[7:0], rom_data_write[15:8]};
                        host_sd_wr    <= rom_write;
                        host_sd_req   <= ~host_sd_req;
                        h_state       <= H_WORD0;

                        if (rom_write && rom_loading) begin
                            rom_mask <= rom_mask | {1'b0, rom_address[23:2], 1'b1};
                            if ({1'b0, rom_address[23:2], 1'b1} >= rom_sz_words)
                                rom_sz_words <= {1'b0, rom_address[23:2], 1'b0} + 24'd2;

                            // Capture Mega Drive header region bytes at $01F0..$01F2
                            if (rom_address[23:2] == 22'h00007C) begin // byte 0x1F0..0x1F3
                                {hdr_e, hdr_u, hdr_j} <= {hdr_e, hdr_u, hdr_j} | r_b0 | r_b1 | r_b2;
                            end
                        end
                    end else if (save_enable && sdram_ready_sys) begin
                        h_is_save     <= 1'b1;
                        h_is_write    <= save_write;
                        h_word32_addr <= {8'd0, save_address[15:2]};
                        h_wdata       <= save_data_write;

                        // Issue Save RAM word 0 at SDRAM word base 24'h400000
                        host_sd_addr  <= {9'b0100_0000_0, save_address[15:2], 1'b0};
                        host_sd_din   <= save_data_write[15:0];
                        host_sd_wr    <= save_write;
                        host_sd_req   <= ~host_sd_req;
                        h_state       <= H_WORD0;
                    end
                end

                H_WORD0: begin
                    if (host_sd_ack == host_sd_req) begin
                        h_rdata0 <= host_sd_dout;
                        if (h_is_save) begin
                            host_sd_addr <= {9'b0100_0000_0, h_word32_addr[15:2], 1'b1};
                            host_sd_din  <= h_wdata[31:16];
                        end else begin
                            host_sd_addr <= {1'b0, h_word32_addr, 1'b1};
                            host_sd_din  <= {h_wdata[23:16], h_wdata[31:24]};
                        end
                        host_sd_wr  <= h_is_write;
                        host_sd_req <= ~host_sd_req;
                        h_state     <= H_WORD1;
                    end
                end

                H_WORD1: begin
                    if (host_sd_ack == host_sd_req) begin
                        if (h_is_save) begin
                            save_rdata_reg <= {host_sd_dout, h_rdata0};
                            save_done      <= 1'b1;
                        end else begin
                            rom_data_read  <= {
                                host_sd_dout[7:0], host_sd_dout[15:8],
                                h_rdata0[7:0],     h_rdata0[15:8]
                            };
                            rom_done       <= 1'b1;
                        end
                        h_state <= H_DONE;
                    end
                end

                H_DONE: begin
                    rom_done  <= 1'b0;
                    save_done <= 1'b0;
                    if ((!h_is_save && !rom_enable) || (h_is_save && !save_enable)) begin
                        h_state <= H_IDLE;
                    end
                end

                default: h_state <= H_IDLE;
            endcase
        end
    end

    // -------------------------------------------------------------------------
    // Mega Drive Cartridge Mapper & SDRAM Read/Write Interface (clk_md)
    // -------------------------------------------------------------------------
    reg [5:0] md_bank [0:7];
    reg       md_bank_sram;
    reg       md_bank_use;
    reg       cart_time_wr_d;

    integer bi;
    always @(posedge clk_md) begin
        if (reset_core) begin
            for (bi = 0; bi < 8; bi = bi + 1)
                md_bank[bi] <= bi[5:0];
            md_bank_sram   <= 1'b0;
            md_bank_use    <= 1'b0;
            cart_time_wr_d <= 1'b0;
        end else begin
            cart_time_wr_d <= cart_lwr & cart_time;
            // Edge-detect writes to $A130F1..$A130FF
            if ((cart_lwr & cart_time) && !cart_time_wr_d) begin
                if (rom_mask[24:22] != 3'b000) begin
                    // > 4 MiB ROM: SSF2 mapper banks ($A130F3..$A130FF) + SRAM ($A130F1)
                    if (cart_addr[3:1] != 3'd0) begin
                        md_bank_use             <= 1'b1;
                        md_bank[cart_addr[3:1]] <= cart_data_wr[5:0];
                    end else begin
                        md_bank_sram <= cart_data_wr[0];
                    end
                end else begin
                    // Standard <= 4 MiB ROM: $A130F1 bit 0 enables SRAM overlay at $200000
                    if (cart_addr[3:1] == 3'd0)
                        md_bank_sram <= cart_data_wr[0];
                end
            end
        end
    end

    wire [24:1] md_cart_addr = md_bank_use
                               ? {md_bank[cart_addr[21:19]], cart_addr[18:1]}
                               : {1'b0, cart_addr[23:1]};

    // SRAM occupies $200000..$3FFFFF when banked in OR above ROM end (except $380000..$3FFFFF)
    wire md_sram_cs = (cart_addr[23:21] == 3'd1) &&
                      (md_bank_sram || ({1'b0, cart_addr[23:1]} >= rom_sz_words && !(&cart_addr[20:19])));

    assign cart_data_en = cart_oe && cart_cs;

    reg        cart_rd_old;
    reg        cart_wr_old;
    reg        cart_rd_pending;
    reg        cart_rd_is_sram;
    reg        cart_rd_sram_hi;
    reg [24:1] rom_mask_md;

    wire       cart_sram_wr = md_sram_cs && cart_lwr && !reset_core;

    always @(posedge clk_md) begin
        rom_mask_md <= rom_mask;
        if (reset_core) begin
            cart_sd_req     <= 1'b0;
            cart_sd_addr    <= 24'd0;
            cart_sd_din     <= 16'd0;
            cart_sd_wrl     <= 1'b0;
            cart_sd_wrh     <= 1'b0;
            cart_rd_old     <= 1'b0;
            cart_wr_old     <= 1'b0;
            cart_rd_pending <= 1'b0;
            cart_rd_is_sram <= 1'b0;
            cart_rd_sram_hi <= 1'b0;
            cart_data       <= 16'hFFFF;
        end else begin
            if (cart_sd_req == cart_sd_ack) begin
                if (cart_rd_pending) begin
                    if (cart_rd_is_sram) begin
                        cart_data <= cart_rd_sram_hi
                                     ? {cart_sd_dout[15:8], cart_sd_dout[15:8]}
                                     : {cart_sd_dout[7:0],  cart_sd_dout[7:0]};
                    end else begin
                        cart_data <= cart_sd_dout;
                    end
                    cart_rd_pending <= 1'b0;
                end
            end

            cart_rd_old <= cart_oe && cart_cs;
            cart_wr_old <= cart_sram_wr;

            if (!cart_rd_old && cart_oe && cart_cs) begin
                if (md_sram_cs) begin
                    cart_sd_addr    <= {9'b0100_0000_0, cart_addr[16:2]};
                    cart_rd_is_sram <= 1'b1;
                    cart_rd_sram_hi <= cart_addr[1];
                end else begin
                    cart_sd_addr    <= md_cart_addr & rom_mask_md;
                    cart_rd_is_sram <= 1'b0;
                end
                cart_sd_wrl     <= 1'b0;
                cart_sd_wrh     <= 1'b0;
                cart_sd_req     <= ~cart_sd_req;
                cart_rd_pending <= 1'b1;
            end else if (!cart_wr_old && cart_sram_wr) begin
                // 68000 odd-byte SRAM write: pack into low/high byte of SDRAM word @ 24'h400000
                cart_sd_addr    <= {9'b0100_0000_0, cart_addr[16:2]};
                cart_sd_din     <= {cart_data_wr[7:0], cart_data_wr[7:0]};
                cart_sd_wrl     <= ~cart_addr[1];
                cart_sd_wrh     <=  cart_addr[1];
                cart_sd_req     <= ~cart_sd_req;
                cart_rd_pending <= 1'b0;
            end
        end
    end
endmodule

`default_nettype wire
