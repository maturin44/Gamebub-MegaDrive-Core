// Portable Xilinx/Yosys/Vivado Block RAM replacements for MegaDrive_MiSTer's
// Altera-specific rtl/bram.vhd (spram, spram_sz, dpram, dpram_dif, dpram_difclk).
`default_nettype none

module spram #(
    parameter integer addr_width    = 8,
    parameter integer data_width    = 8,
    parameter         mem_init_file = " ",
    parameter         mem_name      = "MEM"
) (
    input  wire                        clock,
    input  wire [addr_width-1:0]       address,
    input  wire [data_width-1:0]       data,
    input  wire                        enable,
    input  wire                        wren,
    input  wire [(data_width/8)-1:0]   byteena,
    output wire [data_width-1:0]       q,
    input  wire                        cs
);
    localparam integer NUM_BYTES = (data_width >= 8) ? (data_width / 8) : 1;
    localparam integer DEPTH     = (1 << addr_width);

    wire [data_width-1:0] q_reg;

    genvar b;
    generate
        for (b = 0; b < NUM_BYTES; b = b + 1) begin : gen_byte
            (* ram_style = "block" *) reg [7:0] mem [0:DEPTH-1];
            reg [7:0] q_lane;
            always @(posedge clock) begin
                if (wren && cs && byteena[b]) begin
                    mem[address] <= data[b*8 +: 8];
                    q_lane       <= data[b*8 +: 8];
                end else begin
                    q_lane       <= mem[address];
                end
            end
            assign q_reg[b*8 +: 8] = q_lane;
        end
    endgenerate

    assign q = cs ? q_reg : {data_width{1'b1}};
endmodule

// Single-port RAM wrapper matching MegaDrive_MiSTer rtl/ram_md.v instantiation
// (which omits optional enable/cs ports on spram #(8,256)).
module vram_ip (
    input  wire [7:0]   address,
    input  wire [31:0]  byteena,
    input  wire         clock,
    input  wire [255:0] data,
    input  wire         wren,
    output wire [255:0] q
);
    spram #(
        .addr_width (8),
        .data_width (256)
    ) ram (
        .clock   (clock),
        .address (address),
        .data    (data),
        .enable  (1'b1),
        .wren    (wren),
        .byteena (byteena),
        .q       (q),
        .cs      (1'b1)
    );
endmodule

// True dual-port RAM (same clock, per-byte-lane WRITE_FIRST matching upstream
// MegaDrive_MiSTer bram.vhd NEW_DATA_NO_NBE_READ; each 8-bit lane infers
// clean native Xilinx RAMB36E1 blocks in both Yosys and Vivado).
// Used for 68K 64 KiB WRAM (15x16) and Z80 8 KiB RAM (13x8).
module dpram #(
    parameter integer addr_width    = 8,
    parameter integer data_width    = 8,
    parameter         mem_init_file = " "
) (
    input  wire                      clock,

    input  wire [addr_width-1:0]     address_a,
    input  wire [data_width-1:0]     data_a,
    input  wire                      enable_a,
    input  wire                      wren_a,
    input  wire [(data_width/8)-1:0] byteena_a,
    output wire [data_width-1:0]     q_a,

    input  wire [addr_width-1:0]     address_b,
    input  wire [data_width-1:0]     data_b,
    input  wire                      enable_b,
    input  wire                      wren_b,
    output wire [data_width-1:0]     q_b
);
    localparam integer NUM_BYTES = (data_width >= 8) ? (data_width / 8) : 1;
    localparam integer DEPTH     = (1 << addr_width);

    genvar b;
    generate
        for (b = 0; b < NUM_BYTES; b = b + 1) begin : gen_byte
            (* ram_style = "block" *) reg [7:0] mem [0:DEPTH-1];
            reg [7:0] qa_lane;
            reg [7:0] qb_lane;

            always @(posedge clock) begin
                if (enable_a) begin
                    if (wren_a && byteena_a[b]) begin
                        mem[address_a] <= data_a[b*8 +: 8];
                        qa_lane        <= data_a[b*8 +: 8];
                    end else begin
                        qa_lane        <= mem[address_a];
                    end
                end
            end

            always @(posedge clock) begin
                if (enable_b) begin
                    if (wren_b) begin
                        mem[address_b] <= data_b[b*8 +: 8];
                        qb_lane        <= data_b[b*8 +: 8];
                    end else begin
                        qb_lane        <= mem[address_b];
                    end
                end
            end

            assign q_a[b*8 +: 8] = qa_lane;
            assign q_b[b*8 +: 8] = qb_lane;
        end
    endgenerate
endmodule

// 64 KiB Cartridge Battery Save RAM with 8-bit core port (Port A) and
// 32-bit Game Bub HostV0 port (Port B) built from 4 x 16K x 8 byte lanes
// so both Vivado and Yosys infer exactly 16 RAMB36E1 blocks cleanly.
module md_sram_64k (
    input  wire        clk_core,
    input  wire        clk_host,

    // Port A: 8-bit cartridge SRAM / EEPROM backing store (64 KiB)
    input  wire [15:0] core_addr,
    input  wire [7:0]  core_din,
    input  wire        core_we,
    output wire [7:0]  core_dout,

    // Port B: 32-bit Game Bub host memory interface (0x4000_0000..0x4000_FFFF)
    input  wire [13:0] host_word_addr,
    input  wire [31:0] host_din,
    input  wire        host_we,
    output wire [31:0] host_dout
);
    reg [7:0] lane_core_q [0:3];
    reg [1:0] core_lane_sel_d;

    always @(posedge clk_core) begin
        core_lane_sel_d <= core_addr[1:0];
    end

    genvar lane;
    generate
        for (lane = 0; lane < 4; lane = lane + 1) begin : gen_lane
            reg [7:0] mem [0:16383];
            reg [7:0] q_a;
            reg [7:0] q_b;

            always @(posedge clk_core) begin
                if (core_we && (core_addr[1:0] == lane[1:0])) begin
                    mem[core_addr[15:2]] <= core_din;
                end
                q_a <= mem[core_addr[15:2]];
            end

            always @(posedge clk_host) begin
                if (host_we) begin
                    mem[host_word_addr] <= host_din[lane*8 +: 8];
                end
                q_b <= mem[host_word_addr];
            end

            always @(*) lane_core_q[lane] = q_a;
            assign host_dout[lane*8 +: 8] = q_b;
        end
    endgenerate

    assign core_dout = lane_core_q[core_lane_sel_d];
endmodule

`default_nettype wire
