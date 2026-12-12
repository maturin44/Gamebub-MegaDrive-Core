// Cycle-by-cycle equivalence testbench comparing our 16-BRAM TDP `vram`
// (hdl/md_vram.sv) against upstream MegaDrive_MiSTer `vram.v` (via vram_ref).
`timescale 1ns/1ps
`default_nettype none

module tb_md_vram;
    reg        MCLK = 1'b0;
    reg        RAS  = 1'b1;
    reg        CAS  = 1'b1;
    reg        WE   = 1'b1;
    reg        OE   = 1'b1;
    reg        SC   = 1'b0;
    reg        SE   = 1'b1;
    reg  [7:0] AD   = 8'h00;
    reg  [7:0] RD_i = 8'h00;

    wire [7:0] dut_RD_o, ref_RD_o;
    wire       dut_RD_d, ref_RD_d;
    wire [7:0] dut_SD_o, ref_SD_o;
    wire       dut_SD_d, ref_SD_d;

    always #5 MCLK = ~MCLK;

    vram dut (
        .MCLK(MCLK), .RAS(RAS), .CAS(CAS), .WE(WE), .OE(OE),
        .SC(SC), .SE(SE), .AD(AD), .RD_i(RD_i),
        .RD_o(dut_RD_o), .RD_d(dut_RD_d), .SD_o(dut_SD_o), .SD_d(dut_SD_d)
    );

    vram_ref ref_inst (
        .MCLK(MCLK), .RAS(RAS), .CAS(CAS), .WE(WE), .OE(OE),
        .SC(SC), .SE(SE), .AD(AD), .RD_i(RD_i),
        .RD_o(ref_RD_o), .RD_d(ref_RD_d), .SD_o(ref_SD_o), .SD_d(ref_SD_d)
    );

    integer errors = 0;
    integer checks = 0;
    integer i, row, col;

    task automatic step;
        begin
            @(posedge MCLK);
            #1;
            checks = checks + 1;
            if (dut_RD_d !== ref_RD_d) begin
                $display("FAIL RD_d mismatch at t=%0t: dut=%b ref=%b", $time, dut_RD_d, ref_RD_d);
                errors = errors + 1;
            end
            if (!ref_RD_d && (dut_RD_o !== ref_RD_o)) begin
                $display("FAIL RD_o mismatch at t=%0t: dut=0x%02x ref=0x%02x", $time, dut_RD_o, ref_RD_o);
                errors = errors + 1;
            end
            if (dut_SD_d !== ref_SD_d) begin
                $display("FAIL SD_d mismatch at t=%0t: dut=%b ref=%b", $time, dut_SD_d, ref_SD_d);
                errors = errors + 1;
            end
            if (!ref_SD_d && (dut_SD_o !== ref_SD_o)) begin
                $display("FAIL SD_o mismatch at t=%0t: dut=0x%02x ref=0x%02x", $time, dut_SD_o, ref_SD_o);
                errors = errors + 1;
            end
        end
    endtask

    task automatic vram_write(input [7:0] r, input [7:0] c, input [7:0] val);
        begin
            // Idle
            RAS = 1; CAS = 1; WE = 1; OE = 1; AD = r; RD_i = r;
            step();
            // RAS low (latch row)
            RAS = 0; AD = r; RD_i = r;
            step();
            step();
            // CAS low (latch col)
            CAS = 0; AD = c; RD_i = c;
            step();
            // WE low (write data)
            WE = 0; AD = val; RD_i = val;
            step();
            step();
            // End cycle
            WE = 1; CAS = 1; RAS = 1;
            step();
        end
    endtask

    task automatic vram_read(input [7:0] r, input [7:0] c, input [7:0] expected);
        begin
            RAS = 1; CAS = 1; WE = 1; OE = 1; AD = r;
            step();
            RAS = 0; AD = r;
            step();
            step();
            CAS = 0; AD = c;
            step();
            OE = 0;
            step();
            step();
            if (dut_RD_d !== 1'b0 || dut_RD_o !== expected) begin
                $display("FAIL vram_read(0x%02x%02x): got RD_d=%b RD_o=0x%02x expected=0x%02x",
                         r, c, dut_RD_d, dut_RD_o, expected);
                errors = errors + 1;
            end
            OE = 1; CAS = 1; RAS = 1;
            step();
        end
    endtask

    task automatic vram_serial_transfer(input [7:0] r, input [7:0] start_c, input integer count);
        integer k;
        reg [7:0] exp_byte;
        begin
            // DT/OE low BEFORE RAS falls -> Read Transfer cycle
            RAS = 1; CAS = 1; WE = 1; OE = 0; SE = 1; SC = 0; AD = r;
            step();
            RAS = 0; OE = 0; AD = r;
            step();
            step();
            CAS = 0; AD = start_c;
            step();
            // OE rises -> triggers serial load!
            OE = 1;
            step();
            CAS = 1; RAS = 1; SE = 0;
            step();
            // Shift out `count` bytes with SC rising edges
            for (k = 0; k < count; k = k + 1) begin
                SC = 1;
                step();
                exp_byte = r ^ (start_c + k[7:0]);
                if (dut_SD_o !== exp_byte) begin
                    $display("FAIL serial(row=0x%02x col=0x%02x): got 0x%02x expected 0x%02x",
                             r, (start_c + k[7:0]), dut_SD_o, exp_byte);
                    errors = errors + 1;
                end
                SC = 0;
                step();
            end
            SE = 1;
            step();
        end
    endtask

    initial begin
        // Pre-clear both memories so unused rows don't start X
        for (i = 0; i < 65536; i = i + 1)
            dut.mem[i] = 8'h00;

        // Warmup cycles
        repeat (4) step();

        // 1. Write 4 rows x 32 bytes each with known pattern (row ^ col)
        for (row = 0; row < 4; row = row + 1) begin
            for (col = 0; col < 32; col = col + 1) begin
                vram_write(row[7:0], col[7:0], row[7:0] ^ col[7:0]);
            end
        end
        // Also write near end of a row to test 8-bit wrap-around on serial shift
        for (col = 252; col < 256; col = col + 1) begin
            vram_write(8'h02, col[7:0], 8'h02 ^ col[7:0]);
        end

        // 2. Random reads across all written addresses (checked cycle-by-cycle vs ref)
        for (row = 0; row < 4; row = row + 1) begin
            for (col = 0; col < 32; col = col + 1) begin
                vram_read(row[7:0], col[7:0], row[7:0] ^ col[7:0]);
            end
        end

        // 3. Serial transfers (including row wrap-around from 0xFC -> 0x03)
        vram_serial_transfer(8'h00, 8'h00, 16);
        vram_serial_transfer(8'h01, 8'h08, 16);
        vram_serial_transfer(8'h02, 8'hFC, 8);
        vram_serial_transfer(8'h03, 8'h10, 16);

        // 4. Tight back-to-back SC immediately 1 cycle after OE rise
        RAS = 1; CAS = 1; WE = 1; OE = 0; SE = 1; SC = 0; AD = 8'h01;
        step();
        RAS = 0; step();
        CAS = 0; AD = 8'h05; step();
        OE = 1; step();        // ser_load on this posedge
        SC = 1; SE = 0; step(); // immediate SC rising edge on very next cycle!
        if (dut_SD_o !== (8'h01 ^ 8'h05)) begin
            $display("FAIL tight SC after OE: got 0x%02x expected 0x%02x", dut_SD_o, (8'h01 ^ 8'h05));
            errors = errors + 1;
        end
        SC = 0; CAS = 1; RAS = 1; step();
        SC = 1; step();
        if (dut_SD_o !== (8'h01 ^ 8'h06)) begin
            $display("FAIL tight SC #2: got 0x%02x expected 0x%02x", dut_SD_o, (8'h01 ^ 8'h06));
            errors = errors + 1;
        end
        SC = 0; SE = 1; step();

        // 5. Copy-on-Write snapshot verification: load row 0x00 into serial port,
        //    then overwrite cols 0..15 via Port A while shifting out SC!
        //    Both dut and ref MUST shift out the original snapshotted values (0x00 ^ col),
        //    while subsequent random reads return the newly written values (0xA0 ^ col).
        RAS = 1; CAS = 1; WE = 1; OE = 0; SE = 1; SC = 0; AD = 8'h00;
        step();
        RAS = 0; step();
        CAS = 0; AD = 8'h00; step();
        OE = 1; step(); // ser_load row 0x00, col 0x00
        CAS = 1; RAS = 1; SE = 0; step();

        // Overwrite cols 0..7 BEFORE shifting them out
        for (col = 0; col < 8; col = col + 1) begin
            vram_write(8'h00, col[7:0], 8'hA0 ^ col[7:0]);
            // Also rewrite col 0 a second time to verify dirty[] protects original snapshot
            if (col == 0)
                vram_write(8'h00, 8'h00, 8'h55);
        end

        // Shift out cols 0..15; also write col 9 on the same cycle SC steps col 8!
        for (col = 0; col < 16; col = col + 1) begin
            if (col == 8) begin
                // Prepare write to row 0x00, col 0x09 while shifting col 8
                RAS = 0; AD = 8'h00; step();
                CAS = 0; AD = 8'h09; step();
                WE = 0; AD = 8'hEE; RD_i = 8'hEE; SC = 1; step(); // simultaneous wr + ser_step!
                WE = 1; CAS = 1; RAS = 1; SC = 0; step();
            end else begin
                SC = 1; step();
                SC = 0; step();
            end
            if (dut_SD_o !== (8'h00 ^ col[7:0])) begin
                $display("FAIL CoW snapshot col=%0d: got 0x%02x expected 0x%02x", col, dut_SD_o, (8'h00 ^ col[7:0]));
                errors = errors + 1;
            end
        end
        SE = 1; step();

        // Verify random reads see the NEW written bytes
        vram_read(8'h00, 8'h00, 8'h55);
        for (col = 1; col < 8; col = col + 1) begin
            vram_read(8'h00, col[7:0], 8'hA0 ^ col[7:0]);
        end
        vram_read(8'h00, 8'h09, 8'hEE);

        if (errors == 0)
            $display("PASS: tb_md_vram (0 errors across %0d cycle-exact comparisons)", checks);
        else
            $display("FAIL: tb_md_vram (%0d errors)", errors);
        $finish;
    end
endmodule

`default_nettype wire
