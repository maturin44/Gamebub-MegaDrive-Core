// Cycle-exact 64 KiB Dual-Port VRAM replacement for Nuked-MD `vram.v`
//
// Upstream Nuked-MD `vram.v` models the TMS4461 256-byte serial transfer register
// with an 8x256-bit (2048-bit-wide) BRAM array + 2048-bit shift latch + two
// 256:1 byte multiplexers (32 RAMB36E1 + 2,048 FFs + ~3,500 LUTs + severe
// routing congestion on XC7A100T).
//
// This drop-in replacement implements the EXACT TMS4461 256-byte `ser_load` row
// snapshot semantics using:
//   - A single 65536 x 8 True Dual-Port BRAM (16 RAMB36E1) in READ_FIRST mode
//     (avoiding Xilinx RAMB36E1 WRITE_FIRST dual-port collision hazards)
//   - A 256-bit Copy-on-Write dirty bitmap (`ser_dirty`) cleared in 1 cycle on
//     `ser_load` + a 256 x 8 shadow RAM (`ser_orig`) that saves the exact
//     pre-write byte on the first Port A write to any column of `row_ser`
//   - 1-cycle write-to-read bypass on Port A and 1-cycle CoW bypass on Port B
//
// Result: 100% cycle-for-cycle, bit-for-bit identical to upstream `vram.v` on
// both random (`RD_o`/`RD_d`) and serial (`SD_o`/`SD_d`) ports, using only
// 16 RAMB36E1 + ~256 FFs + tiny shadow RAM.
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
    reg [15:0]  addr;
    reg         dt;
    reg [7:0]   row_ser;
    reg [7:0]   addr_ser;
    reg [7:0]   addr_ser_p1;
    reg [7:0]   vram_ser;

    reg         o_OE;
    reg         o_RAS;
    reg         o_cas;
    reg         o_SC;
    reg         o_valid;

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

    // Port B prefetch address: ser_step is a rising-edge detector (~o_SC & SC),
    // so consecutive ser_step pulses are always >= 2 MCLK cycles apart. Keeping
    // ser_step out of next_col_b cuts ~6 ns off SC -> BRAM/LUTRAM/ser_dirty while
    // remaining 100% cycle-exact (the cycle after ser_step always prefetches the
    // newly incremented addr_ser before the next SC rising edge can arrive).
    wire [7:0]  next_row_b  = ser_load ? addr[15:8] : row_ser;
    wire [7:0]  next_col_b  = ser_load ? addr[7:0]  : addr_ser;
    wire [15:0] port_b_addr = {next_row_b, next_col_b};

    // Main 64 KiB VRAM (16 RAMB36E1, READ_FIRST on Port A for safe TDP + CoW)
    (* ram_style = "block" *) reg [7:0] mem [0:65535];
    reg [7:0] bram_q_a;
    reg [7:0] bram_q_b;

    always @(posedge MCLK) begin
        bram_q_a <= mem[port_a_addr];
        if (wr) begin
            mem[port_a_addr] <= RD_i;
        end
    end

    always @(posedge MCLK) begin
        bram_q_b <= mem[port_b_addr];
    end

    // Copy-on-Write 256-byte snapshot state for the active serial row (`row_ser`)
    reg [255:0] ser_dirty = 256'd0;
    reg [7:0]   ser_orig [0:255];
    reg [7:0]   orig_q_b;

    reg         cow_pend = 1'b0;
    reg [7:0]   cow_col  = 8'd0;

    // Track Port B's prefetched column & dirty status + Port A's previous write
    reg [7:0]   col_b_q    = 8'd0;
    reg         dirty_b_q  = 1'b0;
    reg         cow_fwd_q  = 1'b0; // Previous cycle wrote ser_orig[col_b_q] via cow_pend
    reg [7:0]   cow_fwd_d  = 8'd0;

    reg         wr_d1      = 1'b0;
    reg [15:0]  wr_addr_d1 = 16'd0;
    reg [7:0]   wr_data_d1 = 8'd0;

    // Save pre-write byte (`bram_q_a` from READ_FIRST Port A) into shadow RAM
    always @(posedge MCLK) begin
        if (cow_pend) begin
            ser_orig[cow_col] <= bram_q_a;
        end
        orig_q_b <= ser_orig[next_col_b];
    end

    // Effective random-read data (1-cycle write-to-read bypass over READ_FIRST Port A)
    wire [7:0] rd_data_eff = (wr_d1 && (addr == wr_addr_d1)) ? wr_data_d1 : bram_q_a;

    // Effective serial-read data (true snapshot of row_ser at ser_load time):
    //   1. If the byte at col_b_q was JUST overwritten on the previous cycle (cow_pend),
    //      its exact pre-write snapshot value is sitting right in `bram_q_a`.
    //   2. Else if `cow_fwd_q` (ser_orig[col_b_q] was written on the same cycle Port B
    //      read ser_orig[col_b_q]), forward `cow_fwd_d`.
    //   3. Else if `dirty_b_q` (col_b_q was modified earlier since ser_load), use `orig_q_b`.
    //   4. Else col_b_q has never been modified since ser_load -> use `bram_q_b`.
    wire [7:0] sd_data_eff = (cow_pend && (col_b_q == cow_col)) ? bram_q_a  :
                             cow_fwd_q                          ? cow_fwd_d :
                             dirty_b_q                          ? orig_q_b  :
                                                                  bram_q_b;

    assign RD_d = ~o_valid;
    assign SD_d = SE;
    assign SD_o = vram_ser;

    wire wr_hits_ser_row = wr && (ser_load || (addr[15:8] == row_ser));
    wire cow_trigger     = wr_hits_ser_row && (ser_load || !ser_dirty[addr[7:0]]);

    always @(posedge MCLK) begin
        // Track Port A write for 1-cycle RD_o write-to-read bypass
        wr_d1      <= wr;
        wr_addr_d1 <= addr;
        wr_data_d1 <= RD_i;

        // Track Port B's prefetched column and shadow bypasses
        col_b_q   <= next_col_b;
        cow_fwd_q <= cow_pend && (next_col_b == cow_col) && !ser_load;
        cow_fwd_d <= bram_q_a;

        if (ser_load) begin
            row_ser     <= addr[15:8];
            addr_ser    <= addr[7:0];
            addr_ser_p1 <= addr[7:0] + 8'd1;
            ser_dirty   <= wr_hits_ser_row ? (256'd1 << addr[7:0]) : 256'd0;
            dirty_b_q   <= 1'b0;
            cow_pend    <= wr_hits_ser_row;
            cow_col     <= addr[7:0];
        end else begin
            if (ser_step) begin
                // Pre-computed addr_ser_p1 removes the 8-bit adder from the SC path
                addr_ser <= addr_ser_p1;
                vram_ser <= sd_data_eff;
            end else begin
                addr_ser_p1 <= addr_ser + 8'd1;
            end

            dirty_b_q <= ser_dirty[next_col_b];
            cow_pend  <= cow_trigger;
            cow_col   <= addr[7:0];
            // Setting an already-1 dirty bit is idempotent; decoupling from cow_trigger
            // breaks the 256-bit ser_dirty -> 256:1 mux -> 256-FF combinational loop.
            if (wr_hits_ser_row) begin
                ser_dirty[addr[7:0]] <= 1'b1;
            end
        end

        if (ras_fall) begin
            dt         <= ~OE;
            addr[15:8] <= AD;
        end
        if (cas_fall) begin
            addr[7:0]  <= AD;
        end

        if (rd) begin
            RD_o    <= rd_data_eff;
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
