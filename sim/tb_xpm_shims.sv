`timescale 1ns/1ps
`default_nettype none

module tb_xpm_shims;
    // Mismatched async clocks matching Game Bub Rev 4 SPI (150.31 MHz) & Sys (53.68 MHz)
    reg clk_fast = 1'b0;
    reg clk_slow = 1'b0;
    always #3.326 clk_fast = ~clk_fast; // ~150.3 MHz
    always #9.314 clk_slow = ~clk_slow; // ~53.68 MHz

    // 1. xpm_cdc_single
    reg  cdc_s_in = 1'b0;
    wire cdc_s_out;
    xpm_cdc_single #(.DEST_SYNC_FF(4), .SRC_INPUT_REG(1)) u_cdc_single (
        .src_clk(clk_fast), .src_in(cdc_s_in),
        .dest_clk(clk_slow), .dest_out(cdc_s_out)
    );

    // 2. xpm_cdc_sync_rst
    reg  rst_src = 1'b1;
    wire rst_dst;
    xpm_cdc_sync_rst #(.DEST_SYNC_FF(4), .INIT(1)) u_cdc_rst (
        .dest_clk(clk_slow), .src_rst(rst_src), .dest_rst(rst_dst)
    );

    // 3. xpm_cdc_handshake (continuous auto-ack mode, DEST_EXT_HSK=0)
    reg  [31:0] hsk_in = 32'h0;
    wire        hsk_rcv;
    wire [31:0] hsk_out;
    wire        hsk_req;
    xpm_cdc_handshake #(.WIDTH(32), .DEST_EXT_HSK(0), .DEST_SYNC_FF(2), .SRC_SYNC_FF(2)) u_cdc_hsk (
        .src_clk(clk_slow), .src_in(hsk_in), .src_send(~hsk_rcv), .src_rcv(hsk_rcv),
        .dest_clk(clk_fast), .dest_out(hsk_out), .dest_req(hsk_req), .dest_ack(1'b0)
    );

    // 4. xpm_fifo_async (FWFT, 512 x 36, matching SpiReceiverFifo)
    reg         f_rst   = 1'b0;
    reg         f_wr_en = 1'b0;
    reg  [35:0] f_din   = 36'd0;
    wire        f_full, f_wr_rst_busy;
    reg         f_rd_en = 1'b0;
    wire [35:0] f_dout;
    wire        f_empty, f_rd_rst_busy;

    xpm_fifo_async #(
        .FIFO_WRITE_DEPTH(512),
        .WRITE_DATA_WIDTH(36),
        .READ_DATA_WIDTH(36),
        .READ_MODE("fwft"),
        .CDC_SYNC_STAGES(2)
    ) u_fifo (
        .rst(f_rst), .sleep(1'b0), .injectdbiterr(1'b0), .injectsbiterr(1'b0),
        .wr_clk(clk_fast), .wr_en(f_wr_en), .din(f_din), .full(f_full),
        .almost_full(), .prog_full(), .wr_ack(), .overflow(), .wr_data_count(), .wr_rst_busy(f_wr_rst_busy),
        .rd_clk(clk_slow), .rd_en(f_rd_en), .dout(f_dout), .empty(f_empty),
        .almost_empty(), .prog_empty(), .data_valid(), .underflow(), .rd_data_count(), .rd_rst_busy(f_rd_rst_busy),
        .sbiterr(), .dbiterr()
    );

    integer errors = 0;
    integer i, wr_idx, rd_idx, timeout;

    // Watchdog to ensure testbench never hangs
    initial begin
        #5_000_000;
        $display("FAIL: tb_xpm_shims watchdog timeout!");
        $fatal(1);
    end

    // Helper tasks driving signals on negedge so setup/hold before posedge is exact
    task automatic push_word(input [35:0] val);
        begin
            @(negedge clk_fast);
            while (f_full || f_wr_rst_busy) @(negedge clk_fast);
            f_wr_en = 1'b1;
            f_din   = val;
            @(posedge clk_fast);
            #0.5;
        end
    endtask

    task automatic push_idle;
        begin
            @(negedge clk_fast);
            f_wr_en = 1'b0;
        end
    endtask

    task automatic pop_and_check(input [35:0] expected, input integer idx);
        begin
            @(negedge clk_slow);
            while (f_empty || f_rd_rst_busy) @(negedge clk_slow);
            if (f_dout !== expected) begin
                $display("FAIL: word %0d expected %09h, got %09h", idx, expected, f_dout);
                errors = errors + 1;
            end
            f_rd_en = 1'b1;
            @(posedge clk_slow);
            #0.5;
        end
    endtask

    task automatic pop_idle;
        begin
            @(negedge clk_slow);
            f_rd_en = 1'b0;
        end
    endtask

    initial begin
        // Check sync_rst initializes to 1
        #1;
        if (rst_dst !== 1'b1) begin
            $display("FAIL: xpm_cdc_sync_rst INIT=1 failed (got %b)", rst_dst);
            errors = errors + 1;
        end
        rst_src = 1'b0;
        repeat (10) @(posedge clk_slow);
        if (rst_dst !== 1'b0) begin
            $display("FAIL: xpm_cdc_sync_rst did not deassert");
            errors = errors + 1;
        end

        // Check xpm_cdc_single
        @(negedge clk_fast); cdc_s_in = 1'b1;
        repeat (8) @(posedge clk_slow);
        if (cdc_s_out !== 1'b1) begin
            $display("FAIL: xpm_cdc_single failed to propagate 1");
            errors = errors + 1;
        end
        @(negedge clk_fast); cdc_s_in = 1'b0;
        repeat (8) @(posedge clk_slow);
        if (cdc_s_out !== 1'b0) begin
            $display("FAIL: xpm_cdc_single failed to propagate 0");
            errors = errors + 1;
        end

        // Check xpm_cdc_handshake continuous updates
        @(negedge clk_slow); hsk_in = 32'hCAFE_BABE;
        repeat (20) @(posedge clk_slow);
        if (hsk_out !== 32'hCAFE_BABE) begin
            $display("FAIL: xpm_cdc_handshake expected CAFE_BABE, got %08h", hsk_out);
            errors = errors + 1;
        end
        @(negedge clk_slow); hsk_in = 32'h1234_5678;
        repeat (20) @(posedge clk_slow);
        if (hsk_out !== 32'h1234_5678) begin
            $display("FAIL: xpm_cdc_handshake expected 1234_5678, got %08h", hsk_out);
            errors = errors + 1;
        end

        // Check xpm_fifo_async FWFT single-word latency & data visible before rd_en
        push_word(36'hA_55AA_1234);
        push_idle();

        timeout = 0;
        while (f_empty && timeout < 50) begin
            @(posedge clk_slow);
            timeout = timeout + 1;
        end
        if (f_empty || f_dout !== 36'hA_55AA_1234) begin
            $display("FAIL: FWFT single word failed: empty=%b dout=%09h", f_empty, f_dout);
            errors = errors + 1;
        end
        pop_and_check(36'hA_55AA_1234, 0);
        pop_idle();
        @(posedge clk_slow); #0.5;
        if (!f_empty) begin
            $display("FAIL: FIFO should be empty after popping single word");
            errors = errors + 1;
        end

        // Burst fill 512 words -> back-to-back drain 512 words (1 word/cycle, zero bubbles)
        for (i = 0; i < 512; i = i + 1) begin
            push_word({4'h5, i[31:0]});
        end
        push_idle();
        repeat (8) @(posedge clk_slow);

        // Drain all 512 words back-to-back every single clk_slow cycle
        for (rd_idx = 0; rd_idx < 512; rd_idx = rd_idx + 1) begin
            @(negedge clk_slow);
            if (f_empty) begin
                $display("FAIL: unexpected bubble on back-to-back FWFT read %0d", rd_idx);
                errors = errors + 1;
            end
            if (f_dout !== {4'h5, rd_idx[31:0]}) begin
                $display("FAIL: burst word %0d expected %09h, got %09h", rd_idx, {4'h5, rd_idx[31:0]}, f_dout);
                errors = errors + 1;
            end
            f_rd_en = 1'b1;
            @(posedge clk_slow);
            #0.5;
        end
        pop_idle();
        repeat (4) @(posedge clk_slow);
        if (!f_empty) begin
            $display("FAIL: FIFO not empty after draining 512 words");
            errors = errors + 1;
        end

        // Concurrent streaming of 3000 words with full backpressure (150 MHz wr -> 53.68 MHz rd)
        fork
            begin : writer
                for (wr_idx = 0; wr_idx < 3000; wr_idx = wr_idx + 1) begin
                    @(negedge clk_fast);
                    while (f_full || f_wr_rst_busy) begin
                        f_wr_en = 1'b0;
                        @(negedge clk_fast);
                    end
                    f_wr_en = 1'b1;
                    f_din   = {4'hC, wr_idx[31:0] ^ 32'hA5A5_0000};
                    @(posedge clk_fast);
                    #0.5;
                end
                @(negedge clk_fast);
                f_wr_en = 1'b0;
            end
            begin : reader
                for (rd_idx = 0; rd_idx < 3000; rd_idx = rd_idx + 1) begin
                    @(negedge clk_slow);
                    while (f_empty || f_rd_rst_busy) begin
                        f_rd_en = 1'b0;
                        @(negedge clk_slow);
                    end
                    if (f_dout !== {4'hC, rd_idx[31:0] ^ 32'hA5A5_0000}) begin
                        $display("FAIL: stream word %0d expected %09h, got %09h",
                                 rd_idx, {4'hC, rd_idx[31:0] ^ 32'hA5A5_0000}, f_dout);
                        errors = errors + 1;
                    end
                    f_rd_en = 1'b1;
                    @(posedge clk_slow);
                    #0.5;
                end
                @(negedge clk_slow);
                f_rd_en = 1'b0;
            end
        join

        // Mid-flight reset check (push 10 words, reset FIFO, verify empty and clean post-reset transfer)
        for (i = 0; i < 10; i = i + 1) begin
            push_word(36'hDEAD_BEEF0 + i);
        end
        push_idle();
        repeat (6) @(posedge clk_slow); // let words prefetch into FWFT stage too

        @(negedge clk_fast); f_rst = 1'b1;
        @(posedge clk_fast);
        @(negedge clk_fast); f_rst = 1'b0;
        repeat (2) @(posedge clk_fast);
        while (f_wr_rst_busy) @(posedge clk_fast);
        while (f_rd_rst_busy) @(posedge clk_slow);
        if (!f_empty) begin
            $display("FAIL: FIFO not empty after reset");
            errors = errors + 1;
        end

        // Post-reset verification
        for (i = 0; i < 64; i = i + 1) begin
            push_word({4'h9, i[31:0]});
        end
        push_idle();
        for (rd_idx = 0; rd_idx < 64; rd_idx = rd_idx + 1) begin
            pop_and_check({4'h9, rd_idx[31:0]}, rd_idx);
        end
        pop_idle();
        repeat (4) @(posedge clk_slow);
        if (!f_empty) begin
            $display("FAIL: FIFO not empty after post-reset drain");
            errors = errors + 1;
        end

        if (errors == 0)
            $display("PASS: tb_xpm_shims (0 errors)");
        else begin
            $display("FAIL: tb_xpm_shims (%0d errors)", errors);
            $fatal(1);
        end
        $finish;
    end
endmodule
`default_nettype wire
