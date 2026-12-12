// Mega Drive VDP -> Game Bub VideoV0 (320 x 224, 4:4:4 RGB) Bridge
//
// Captures each active VDP scanline directly in the VDP's `clk_md` domain into
// a dual-clock ping-pong 320x12 line buffer (centering H32 256-pixel lines with
// 32 px black side borders and clamping H40 320-pixel lines cleanly) and streams
// exact 320x224 frames to Game Bub HandheldTop in `clk_sys`.
//
// Improvements:
//   - Direct `clk_md` pixel capture eliminates `vh_ph` / half-cycle clk_md->clk_sys
//     pixel data crossings and any risk of EDCLK H40 phase jitter.
//   - Nearest-4-bit RGB rounding preserves all 15 non-linear Mega Drive DAC
//     Shadow/Normal/Highlight levels distinctly (0, 2, 3, ..., 15).
//   - Race-free `de_h_rise` handling guarantees pixel 0 is never dropped.
//
// HandheldTop VideoV0 contract:
//   - While vblank=1: hblank=1, dataEnable=0 (resets framebufferX/Y to 0).
//     Rising edge of vblank swaps the double buffer.
//   - While vblank=0: for each of 224 lines, hblank drops 1->0, 320 cycles of
//     dataEnable=1 write X=0..319, then hblank rises 0->1 (increments Y).
`default_nettype none

module md_video_bridge (
    input  wire       clk_md,      // 107.366 MHz (2x clk_sys, synchronous)
    input  wire       clk_sys,     // 53.683 MHz  (HandheldTop system clock)
    input  wire       reset,       // Synchronous reset in clk_sys domain
    input  wire       pause,       // Suppress frame updates while menu/overlay is open

    // Raw VDP outputs from md_board (clk_md domain)
    input  wire [7:0] vdp_r,
    input  wire [7:0] vdp_g,
    input  wire [7:0] vdp_b,
    input  wire       vdp_hs_n,    // Active-low HSync (V_HS)
    input  wire       vdp_vs_n,    // Active-low VSync (vdp_vsync2)
    input  wire       vdp_hclk1,   // Pixel clock strobe (rising edge = 1 pixel)
    input  wire       vdp_de_h,    // Active-high horizontal active window
    input  wire       vdp_de_v,    // Active-high vertical active window
    input  wire       vdp_rs1,     // 1 = H40 (320 px), 0 = H32 (256 px)
    input  wire       vdp_m2,      // 1 = V30 (240 lines), 0 = V28 (224 lines)

    // Game Bub VideoV0 outputs (clk_sys domain)
    output reg  [3:0] video_r,
    output reg  [3:0] video_g,
    output reg  [3:0] video_b,
    output reg        video_de,
    output reg        video_hblank,
    output reg        video_vblank
);
    // Nearest-4-bit rounding for 8-bit non-linear Mega Drive DAC output:
    // Maps all 15 MD Shadow/Normal/Highlight levels (0,27,49,67,84,100,114,
    // 128,142,156,172,188,206,228,255) to distinct 4-bit levels (0,2..15).
    function automatic [3:0] round4(input [7:0] c);
        begin
            round4 = (&c[7:4]) ? 4'd15 : (c[7:4] + {3'b000, c[3]});
        end
    endfunction

    // -------------------------------------------------------------------------
    // Dual-clock Ping-Pong Line Buffer: 2 x 320 x 12 = 7,680 bits (1 RAMB18E1)
    //   Port A (clk_md):  capture active VDP scanline pixels
    //   Port B (clk_sys): emit 320 pixels/line to HandheldTop VideoV0
    // -------------------------------------------------------------------------
    (* ram_style = "block" *) reg [11:0] linebuf [0:639];

    reg        lb_we;
    reg  [9:0] lb_wr_addr;
    reg [11:0] lb_wr_data;

    always @(posedge clk_md) begin
        if (lb_we) begin
            linebuf[lb_wr_addr] <= lb_wr_data;
        end
    end

    reg  [9:0] lb_rd_addr;
    reg [11:0] lb_rd_data;

    always @(posedge clk_sys) begin
        lb_rd_data <= linebuf[lb_rd_addr];
    end

    // -------------------------------------------------------------------------
    // Step 1: Capture Side (clk_md domain, 100% synchronous to Nuked-MD VDP)
    // -------------------------------------------------------------------------
    reg [1:0] rst_md_sync   = 2'b11;
    reg [1:0] pause_md_sync = 2'b00;
    wire      rst_md        = rst_md_sync[1];
    wire      pause_md      = pause_md_sync[1];

    always @(posedge clk_md) begin
        rst_md_sync   <= {rst_md_sync[0], reset};
        pause_md_sync <= {pause_md_sync[0], pause};
    end

    // Register raw VDP outputs on clk_md to decouple VDP routing from capture logic
    reg [3:0] vr_d, vg_d, vb_d;
    reg       hclk1_r, de_h_r, de_v_r, vs_n_r, rs1_r, m2_r;
    reg       hclk1_d, de_h_d, vs_n_d;

    wire      pix_ce    = ~hclk1_d & hclk1_r;
    wire      de_h_rise = ~de_h_d  & de_h_r;
    wire      de_h_fall =  de_h_d  & ~de_h_r;
    wire      vs_fall   =  vs_n_d  & ~vs_n_r;

    reg [8:0] cap_x;
    reg [8:0] cap_y;
    reg       cap_bank;
    reg       cap_h32;
    reg       cap_v30;
    reg       cap_line_active;
    reg       frame_has_lines;

    // Toggle handshakes to clk_sys (held stable >= 30 us before opposite bank reused)
    reg       cap_line_tog;
    reg       cap_line_bank;
    reg       cap_line_h32;
    reg       cap_frame_end_tog;

    // V30 (240 lines) vertical crop offset = 8 lines top/bottom -> middle 224 lines
    wire [8:0] v_skip_top         = cap_v30 ? 9'd8 : 9'd0;
    wire       cap_line_in_window = (cap_y >= v_skip_top) && (cap_y < (v_skip_top + 9'd224));
    wire [8:0] cur_cap_x          = de_h_rise ? 9'd0 : cap_x;

    always @(posedge clk_md) begin
        vr_d    <= round4(vdp_r);
        vg_d    <= round4(vdp_g);
        vb_d    <= round4(vdp_b);
        hclk1_r <= vdp_hclk1;
        de_h_r  <= vdp_de_h;
        de_v_r  <= vdp_de_v;
        vs_n_r  <= vdp_vs_n;
        rs1_r   <= vdp_rs1;
        m2_r    <= vdp_m2;

        if (rst_md) begin
            hclk1_d           <= 1'b0;
            de_h_d            <= 1'b0;
            vs_n_d            <= 1'b1;
            cap_x             <= 9'd0;
            cap_y             <= 9'd0;
            cap_bank          <= 1'b0;
            cap_h32           <= 1'b0;
            cap_v30           <= 1'b0;
            cap_line_active   <= 1'b0;
            frame_has_lines   <= 1'b0;
            lb_we             <= 1'b0;
            lb_wr_addr        <= 10'd0;
            lb_wr_data        <= 12'd0;
            cap_line_tog      <= 1'b0;
            cap_line_bank     <= 1'b0;
            cap_line_h32      <= 1'b0;
            cap_frame_end_tog <= 1'b0;
        end else begin
            hclk1_d <= hclk1_r;
            de_h_d  <= de_h_r;
            vs_n_d  <= vs_n_r;
            lb_we   <= 1'b0;

            if (vs_fall) begin
                if (frame_has_lines) begin
                    cap_frame_end_tog <= ~cap_frame_end_tog;
                end
                cap_y           <= 9'd0;
                cap_x           <= 9'd0;
                cap_v30         <= m2_r;
                cap_line_active <= 1'b0;
                frame_has_lines <= 1'b0;
            end else begin
                if (de_h_rise) begin
                    cap_h32         <= ~rs1_r;
                    cap_line_active <= 1'b0;
                    if (!(de_v_r && pix_ce))
                        cap_x <= 9'd0;
                end

                if (de_v_r && de_h_r && pix_ce) begin
                    if (cur_cap_x < 9'd320) begin
                        lb_we      <= 1'b1;
                        lb_wr_addr <= (cap_bank ? 10'd320 : 10'd0) + {1'b0, cur_cap_x};
                        lb_wr_data <= {vr_d, vg_d, vb_d};
                    end
                    cap_x           <= cur_cap_x + 9'd1;
                    cap_line_active <= 1'b1;
                end

                if (de_h_fall && cap_line_active && (cap_x > 9'd16)) begin
                    if (cap_line_in_window && !pause_md) begin
                        cap_line_tog    <= ~cap_line_tog;
                        cap_line_bank   <= cap_bank;
                        cap_line_h32    <= cap_h32;
                        cap_bank        <= ~cap_bank;
                        frame_has_lines <= 1'b1;
                    end
                    cap_y           <= cap_y + 9'd1;
                    cap_line_active <= 1'b0;
                end
            end
        end
    end

    // -------------------------------------------------------------------------
    // Step 2: Emission Side (clk_sys domain -> Game Bub VideoV0 protocol)
    // -------------------------------------------------------------------------
    reg [2:0] line_tog_sync;
    reg [2:0] fend_tog_sync;
    wire      line_tog_edge = line_tog_sync[2] ^ line_tog_sync[1];
    wire      fend_tog_edge = fend_tog_sync[2] ^ fend_tog_sync[1];

    localparam [2:0]
        EMIT_VBLANK     = 3'd0,
        EMIT_WAIT_LINE  = 3'd1,
        EMIT_PRE_LINE   = 3'd2,
        EMIT_PIXELS     = 3'd3,
        EMIT_HBLANK     = 3'd4,
        EMIT_VBLANK_END = 3'd5;

    reg [2:0] emit_state;
    reg [8:0] emit_x;          // 0..319
    reg [7:0] emit_y;          // 0..223
    reg       emit_bank;
    reg       emit_h32;
    reg       emit_blank_line;
    reg       line_ready;
    reg       line_ready_bank;
    reg       line_ready_h32;
    reg       frame_end_req;

    // Compute read address 1 cycle ahead for synchronous BRAM read
    wire       h32_in_active = (!emit_h32) || (emit_x >= 9'd32 && emit_x < 9'd288);
    wire [8:0] rd_idx_next   = emit_h32
                               ? ((emit_x >= 9'd31 && emit_x < 9'd287) ? (emit_x - 9'd31) : 9'd0)
                               : ((emit_x < 9'd319) ? (emit_x + 9'd1) : 9'd0);

    always @(*) begin
        if (emit_state == EMIT_PRE_LINE)
            lb_rd_addr = (emit_bank ? 10'd320 : 10'd0);
        else
            lb_rd_addr = (emit_bank ? 10'd320 : 10'd0) + {1'b0, rd_idx_next};
    end

    always @(posedge clk_sys) begin
        if (reset) begin
            line_tog_sync   <= 3'd0;
            fend_tog_sync   <= 3'd0;
            line_ready      <= 1'b0;
            line_ready_bank <= 1'b0;
            line_ready_h32  <= 1'b0;
            frame_end_req   <= 1'b0;
            emit_state      <= EMIT_VBLANK;
            emit_x          <= 9'd0;
            emit_y          <= 8'd0;
            emit_bank       <= 1'b0;
            emit_h32        <= 1'b0;
            emit_blank_line <= 1'b0;
            video_r         <= 4'd0;
            video_g         <= 4'd0;
            video_b         <= 4'd0;
            video_de        <= 1'b0;
            video_hblank    <= 1'b1;
            video_vblank    <= 1'b1;
        end else begin
            line_tog_sync <= {line_tog_sync[1:0], cap_line_tog};
            fend_tog_sync <= {fend_tog_sync[1:0], cap_frame_end_tog};

            if (line_tog_edge) begin
                line_ready      <= 1'b1;
                line_ready_bank <= cap_line_bank;
                line_ready_h32  <= cap_line_h32;
            end
            if (fend_tog_edge) begin
                frame_end_req <= 1'b1;
            end

            video_de <= 1'b0;

            case (emit_state)
                EMIT_VBLANK: begin
                    video_vblank  <= 1'b1;
                    video_hblank  <= 1'b1;
                    emit_y        <= 8'd0;
                    frame_end_req <= 1'b0;
                    if (line_ready && !pause) begin
                        // Drop vblank first while hblank stays 1 so no spurious hblankEdge occurs
                        video_vblank    <= 1'b0;
                        video_hblank    <= 1'b1;
                        emit_bank       <= line_ready_bank;
                        emit_h32        <= line_ready_h32;
                        emit_blank_line <= 1'b0;
                        line_ready      <= 1'b0;
                        emit_x          <= 9'd0;
                        emit_state      <= EMIT_PRE_LINE;
                    end
                end

                EMIT_WAIT_LINE: begin
                    video_vblank <= 1'b0;
                    video_hblank <= 1'b1;
                    if (emit_y >= 8'd224) begin
                        emit_state <= EMIT_VBLANK_END;
                    end else if (line_ready) begin
                        emit_bank       <= line_ready_bank;
                        emit_h32        <= line_ready_h32;
                        emit_blank_line <= 1'b0;
                        line_ready      <= 1'b0;
                        emit_x          <= 9'd0;
                        emit_state      <= EMIT_PRE_LINE;
                    end else if (frame_end_req) begin
                        // Pad any remaining lines (e.g. Mode 4 192 lines) with black so frame completes cleanly
                        emit_blank_line <= 1'b1;
                        emit_x          <= 9'd0;
                        emit_state      <= EMIT_PRE_LINE;
                    end
                end

                EMIT_PRE_LINE: begin
                    // BRAM read for pixel 0 is in flight; drop hblank so next cycle begins pixel 0
                    video_vblank <= 1'b0;
                    video_hblank <= 1'b0;
                    emit_x       <= 9'd0;
                    emit_state   <= EMIT_PIXELS;
                end

                EMIT_PIXELS: begin
                    video_vblank <= 1'b0;
                    video_hblank <= 1'b0;
                    video_de     <= 1'b1;
                    if (emit_blank_line || !h32_in_active) begin
                        video_r <= 4'd0;
                        video_g <= 4'd0;
                        video_b <= 4'd0;
                    end else begin
                        video_r <= lb_rd_data[11:8];
                        video_g <= lb_rd_data[7:4];
                        video_b <= lb_rd_data[3:0];
                    end

                    if (emit_x == 9'd319) begin
                        emit_state <= EMIT_HBLANK;
                    end else begin
                        emit_x <= emit_x + 9'd1;
                    end
                end

                EMIT_HBLANK: begin
                    // Raise hblank 0->1 -> HandheldTop increments framebufferY & resets framebufferX
                    video_vblank <= 1'b0;
                    video_hblank <= 1'b1;
                    emit_y       <= emit_y + 8'd1;
                    if (emit_y == 8'd223) begin
                        emit_state <= EMIT_VBLANK_END;
                    end else begin
                        emit_state <= EMIT_WAIT_LINE;
                    end
                end

                EMIT_VBLANK_END: begin
                    // Raise vblank 0->1 -> HandheldTop swaps double buffers cleanly
                    video_vblank  <= 1'b1;
                    video_hblank  <= 1'b1;
                    frame_end_req <= 1'b0;
                    emit_state    <= EMIT_VBLANK;
                end

                default: emit_state <= EMIT_VBLANK;
            endcase
        end
    end
endmodule

`default_nettype wire
