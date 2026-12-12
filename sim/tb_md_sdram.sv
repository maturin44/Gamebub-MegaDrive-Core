`timescale 1ns/1ps
`default_nettype none

// Behavioral MT48LC16M16A2 / IS42S16160 SDR SDRAM model (CL=2, BL=1)
module sdr_sdram_model #(
    parameter integer MEM_WORDS = 65536 // Backed window for fast unit simulation
) (
    input  wire        CLK,
    input  wire        CKE,
    input  wire        nCS,
    input  wire        nRAS,
    input  wire        nCAS,
    input  wire        nWE,
    input  wire [1:0]  BA,
    input  wire [12:0] A,
    input  wire [1:0]  DQM,
    input  wire [15:0] DQ_IN,
    input  wire        DQ_OE,
    output reg  [15:0] DQ_OUT
);
    reg [15:0] mem [0:MEM_WORDS-1];
    reg [12:0] active_row [0:3];
    reg [3:0]  bank_open = 4'b0000;
    reg        mode_loaded = 1'b0;
    integer    init_refreshes = 0;

    // CL=2 read pipeline
    reg [15:0] rd_pipe0 = 16'hFFFF;
    reg [15:0] rd_pipe1 = 16'hFFFF;
    reg        rd_v0 = 1'b0;
    reg        rd_v1 = 1'b0;

    wire [2:0] cmd = {nRAS, nCAS, nWE};
    integer k;
    initial begin
        for (k = 0; k < MEM_WORDS; k = k + 1) mem[k] = 16'h0000;
        DQ_OUT = 16'hZZZZ;
    end

    wire [15:0] idx = {BA, active_row[BA][4:0], A[8:0]};

    always @(posedge CLK) begin
        if (CKE && !nCS) begin
            rd_v1    <= rd_v0;
            rd_pipe1 <= rd_pipe0;
            rd_v0    <= 1'b0;

            case (cmd)
                3'b010: begin // PRECHARGE
                    if (A[10]) bank_open <= 4'b0000;
                    else       bank_open[BA] <= 1'b0;
                end
                3'b001: begin // AUTO REFRESH
                    if (bank_open != 4'b0000) $display("SDRAM ERROR: refresh with open bank %b", bank_open);
                    init_refreshes <= init_refreshes + 1;
                end
                3'b000: begin // LOAD MODE
                    mode_loaded <= 1'b1;
                end
                3'b011: begin // ACTIVE
                    active_row[BA] <= A;
                    bank_open[BA]  <= 1'b1;
                end
                3'b100: begin // WRITE
                    if (!bank_open[BA]) $display("SDRAM ERROR: write to closed bank %0d", BA);
                    if (!DQ_OE)         $display("SDRAM ERROR: write without DQ_OE");
                    if (!DQM[0]) mem[idx][7:0]  <= DQ_IN[7:0];
                    if (!DQM[1]) mem[idx][15:8] <= DQ_IN[15:8];
                    if (A[10])   bank_open[BA]  <= 1'b0; // auto-precharge
                end
                3'b101: begin // READ
                    if (!bank_open[BA]) $display("SDRAM ERROR: read from closed bank %0d", BA);
                    rd_pipe0 <= mem[idx];
                    rd_v0    <= 1'b1;
                    if (A[10]) bank_open[BA] <= 1'b0; // auto-precharge
                end
                default: begin end
            endcase
        end
    end

    // True JEDEC CL=2 timing:
    //   T0: READ latched -> rd_v0 <= 1
    //   T1: rd_v0==1 -> DQ driven valid after tAC (5.4 ns), valid throughout T2!
    //   T2: rd_v0==0 -> DQ held for tOH (2.5 ns), then returns to Hi-Z.
    always @(posedge CLK) begin
        if (rd_v0)
            DQ_OUT <= #5.4 rd_pipe0;
        else
            DQ_OUT <= #2.5 16'hZZZZ;
    end
endmodule

module tb_md_sdram;
    // 107.366 MHz clock (T = 9.314 ns) + 270 deg phase-shifted SDRAM output clock (+6.985 ns)
    reg clk = 1'b0;
    reg clk_out = 1'b0;
    always #4.657 clk = ~clk;
    initial begin
        #6.985;
        forever #4.657 clk_out = ~clk_out;
    end

    initial begin
        #2_000_000;
        $display("FAIL: tb_md_sdram watchdog timeout!");
        $fatal(1);
    end

    reg         init = 1'b1;
    wire        ready;
    wire [15:0] dq_in, dq_out;
    wire        dq_oe;
    wire [12:0] sd_a;
    wire [1:0]  sd_dqm, sd_ba;
    wire        sd_ncs, sd_nwe, sd_nras, sd_ncas, sd_clk, sd_cke;

    reg  [24:1] addr0 = 24'd0;
    reg         wrl0 = 1'b0, wrh0 = 1'b0, req0 = 1'b0;
    reg  [15:0] din0 = 16'd0;
    wire [15:0] dout0;
    wire        ack0;

    reg  [24:1] addr1 = 24'd0;
    reg         wrl1 = 1'b0, wrh1 = 1'b0, req1 = 1'b0;
    reg  [15:0] din1 = 16'd0;
    wire [15:0] dout1;
    wire        ack1;

    md_sdram #(.INIT_WAIT_CYCLES(64), .REFRESH_CYCLES(120)) dut (
        .clk(clk), .clk_out(clk_out), .init(init), .ready(ready),
        .SDRAM_DQ_IN(dq_in), .SDRAM_DQ_OUT(dq_out), .SDRAM_DQ_OE(dq_oe),
        .SDRAM_A(sd_a), .SDRAM_DQM(sd_dqm), .SDRAM_BA(sd_ba),
        .SDRAM_nCS(sd_ncs), .SDRAM_nWE(sd_nwe), .SDRAM_nRAS(sd_nras),
        .SDRAM_nCAS(sd_ncas), .SDRAM_CLK(sd_clk), .SDRAM_CKE(sd_cke),
        .addr0(addr0), .wrl0(wrl0), .wrh0(wrh0), .din0(din0), .dout0(dout0), .req0(req0), .ack0(ack0),
        .addr1(addr1), .wrl1(wrl1), .wrh1(wrh1), .din1(din1), .dout1(dout1), .req1(req1), .ack1(ack1)
    );

    sdr_sdram_model u_mem (
        .CLK(sd_clk), .CKE(sd_cke), .nCS(sd_ncs), .nRAS(sd_nras), .nCAS(sd_ncas), .nWE(sd_nwe),
        .BA(sd_ba), .A(sd_a), .DQM(sd_dqm), .DQ_IN(dq_out), .DQ_OE(dq_oe), .DQ_OUT(dq_in)
    );

    integer i, errors = 0;
    reg [15:0] expect_mem [0:255];

    task p0_write(input [24:1] a, input [15:0] d);
        begin
            @(posedge clk);
            addr0 <= a; din0 <= d; wrl0 <= 1'b1; wrh0 <= 1'b1; req0 <= ~req0;
            @(posedge clk);
            while (ack0 !== req0) @(posedge clk);
        end
    endtask

    task p0_read(input [24:1] a, output [15:0] d);
        begin
            @(posedge clk);
            addr0 <= a; wrl0 <= 1'b0; wrh0 <= 1'b0; req0 <= ~req0;
            @(posedge clk);
            while (ack0 !== req0) @(posedge clk);
            d = dout0;
        end
    endtask

    task p1_read(input [24:1] a, output [15:0] d);
        begin
            @(posedge clk);
            addr1 <= a; wrl1 <= 1'b0; wrh1 <= 1'b0; req1 <= ~req1;
            @(posedge clk);
            while (ack1 !== req1) @(posedge clk);
            d = dout1;
        end
    endtask

    task p1_write_masked(input [24:1] a, input [15:0] d, input wl, input wh);
        begin
            @(posedge clk);
            addr1 <= a; din1 <= d; wrl1 <= wl; wrh1 <= wh; req1 <= ~req1;
            @(posedge clk);
            while (ack1 !== req1) @(posedge clk);
        end
    endtask

    reg [15:0] rval;

    initial begin
        repeat (5) @(posedge clk);
        init <= 1'b0;

        // Wait for JEDEC init completion
        while (!ready) @(posedge clk);
        if (!u_mem.mode_loaded || u_mem.init_refreshes < 8) begin
            $display("FAIL: JEDEC init incomplete: mode=%b refs=%0d", u_mem.mode_loaded, u_mem.init_refreshes);
            errors = errors + 1;
        end

        // Write 256 words via Port 0 across multiple rows/banks
        for (i = 0; i < 256; i = i + 1) begin
            expect_mem[i] = 16'hA500 ^ (i[15:0] * 16'h0103);
            p0_write({i[7:6], 14'd0, i[5:0], 2'b00}, expect_mem[i]);
        end

        // Read back via Port 1 (Mega Drive cartridge side) and verify exact match
        for (i = 0; i < 256; i = i + 1) begin
            p1_read({i[7:6], 14'd0, i[5:0], 2'b00}, rval);
            if (rval !== expect_mem[i]) begin
                $display("FAIL: word %0d mismatch: exp=%04h got=%04h", i, expect_mem[i], rval);
                errors = errors + 1;
            end
        end

        // Verify byte-masked writes via Port 1 (low byte only, then high byte only)
        p0_write(24'h000100, 16'h1234);
        p1_write_masked(24'h000100, 16'hABCD, 1'b1, 1'b0); // low byte -> 0x12CD
        p0_read(24'h000100, rval);
        if (rval !== 16'h12CD) begin
            $display("FAIL: low-byte masked write exp=12CD got=%04h", rval);
            errors = errors + 1;
        end
        p1_write_masked(24'h000100, 16'hEF99, 1'b0, 1'b1); // high byte -> 0xEFCD
        p1_read(24'h000100, rval);
        if (rval !== 16'hEFCD) begin
            $display("FAIL: high-byte masked write exp=EFCD got=%04h", rval);
            errors = errors + 1;
        end

        if (errors == 0)
            $display("PASS: tb_md_sdram (0 errors, total refreshes=%0d)", u_mem.init_refreshes);
        else begin
            $display("FAIL: tb_md_sdram (%0d errors)", errors);
            $fatal(1);
        end
        $finish;
    end
endmodule
`default_nettype wire
