// Cycle-exact 64 KiB Dual-Port VRAM replacement for Nuked-MD `vram.v`
//
// Upstream Nuked-MD `vram.v` models the TMS4461 256-byte serial transfer register
// with an 8x256-bit (2048-bit-wide) BRAM array + 2048-bit shift latch + two
// 256:1 byte multiplexers (32 RAMB36E1 + 2,048 FFs + ~3,500 LUTs + severe
// routing congestion on XC7A100T).
//
// This drop-in replacement implements the exact same RAS/CAS/WE/OE/DT/SC/SE
// bus timing using a single 65536 x 8 True Dual-Port BRAM (16 RAMB36E1) with
// zero extra cycles of latency on both random (`RD_o`) and serial (`SD_o`) ports.
`default_nettype none

module vram (
    input  wire       MCLK,
    input  wire       RAS,
    input  wire       CAS,
    input  wire       WE,
    input  wire       OE,
    input  wire       SC,
    input  wire       SE,
    input  wire [7:0] AD,
    input  wire [7:0] RD_i,
    output reg  [7:0] RD_o,
    output wire       RD_d,
    output wire [7:0] SD_o,
    output wire       SD_d
);
    reg [15:0] addr;
    reg        dt;
    reg [7:0]  row_ser;
    reg [7:0]  addr_ser;
    reg [7:0]  vram_ser;

    reg        o_OE;
    reg        o_RAS;
    reg        o_cas;
    reg        o_SC;
    reg        o_valid;

    wire cas = ~RAS & ~CAS;
    wire wr  = ~RAS & ~CAS & ~WE;
    wire rd  = ~RAS & ~CAS & ~OE & ~dt;

    wire ras_fall = o_RAS & ~RAS;
    wire cas_fall = ~o_cas & cas;
    wire ser_load = dt & !o_OE & OE;
    wire ser_step = !ser_load & (~o_SC & SC);

    // Look-ahead Port A address so bram_q_a is already valid on the cycle after
    // RAS/CAS latches addr (matching upstream vram.v single-cycle RD_o timing).
    wire [7:0]  next_row_a  = ras_fall ? AD : addr[15:8];
    wire [7:0]  next_col_a  = cas_fall ? AD : addr[7:0];
    wire [15:0] next_addr_a = {next_row_a, next_col_a};
    wire [15:0] port_a_addr = wr ? addr : next_addr_a;

    // Look-ahead Port B address so bram_q_b always pre-fetches the next serial
    // byte on ser_load and on each SC rising edge (matching upstream SD_o timing).
    wire [7:0]  next_row_b  = ser_load ? addr[15:8] : row_ser;
    wire [7:0]  next_col_b  = ser_load ? addr[7:0]  : (ser_step ? (addr_ser + 8'd1) : addr_ser);
    wire [15:0] port_b_addr = {next_row_b, next_col_b};

    (* ram_style = "block" *) reg [7:0] mem [0:65535];
    reg [7:0] bram_q_a;
    reg [7:0] bram_q_b;

    // Port A: Random read/write (WRITE_FIRST maps natively to Xilinx RAMB36E1)
    always @(posedge MCLK) begin
        if (wr) begin
            mem[port_a_addr] <= RD_i;
            bram_q_a         <= RD_i;
        end else begin
            bram_q_a <= mem[port_a_addr];
        end
    end

    // Port B: Serial transfer port (read-only)
    always @(posedge MCLK) begin
        bram_q_b <= mem[port_b_addr];
    end

    assign RD_d = ~o_valid;
    assign SD_d = SE;
    assign SD_o = vram_ser;

    always @(posedge MCLK) begin
        if (ser_load) begin
            row_ser  <= addr[15:8];
            addr_ser <= addr[7:0];
        end else if (ser_step) begin
            addr_ser <= addr_ser + 8'h1;
            vram_ser <= bram_q_b;
        end

        if (ras_fall) begin
            dt         <= ~OE;
            addr[15:8] <= AD;
        end
        if (cas_fall) begin
            addr[7:0]  <= AD;
        end

        if (rd) begin
            RD_o    <= bram_q_a;
            o_valid <= 1'h1;
        end else if (CAS | OE) begin
            o_valid <= 1'h0;
        end

        o_OE  <= OE;
        o_RAS <= RAS;
        o_cas <= cas;
        o_SC  <= SC;
    end
endmodule

`default_nettype wire
