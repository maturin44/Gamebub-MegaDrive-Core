// Mega Drive VDP -> Game Bub VideoV0 (320 x 224, 4:4:4 RGB) Bridge
//
// Captures each active VDP scanline into a 320x12 line buffer (centering H32
// 256-pixel lines with 32 px black side borders and clamping H40 320-pixel
// lines cleanly) and streams exact 320x224 frames to Game Bub HandheldTop.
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
    input  wire       reset,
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
    // -------------------------------------------------------------------------
    // Step 1: Hold VDP signals across 2 clk_md cycles (same technique as
    // MegaDrive_MiSTer MegaDrive.sv:828-836) so clk_sys sees every vdp_hclk1
    // edge cleanly with zero missed pixels.
    // -------------------------------------------------------------------------
    reg [3:0] vh_r, vh_g, vh_b;
    reg       vh_hs_n, vh_vs_n, vh_hclk1, vh_de_h, vh_de_v, vh_rs1, vh_m2;
    reg       vh_ph = 1'b0;
    reg       vh_h1d = 1'b0;

    always @(posedge clk_md) begin
        vh_h1d <= vdp_hclk1;
        vh_ph  <= ~vh_ph & (vh_h1d == vdp_hclk1);
        if (vh_ph) begin
            vh_r     <= vdp_r[7:4];
            vh_g     <= vdp_g[7:4];
            vh_b     <= vdp_b[7:4];
            vh_hs_n  <= vdp_hs_n;
            vh_vs_n  <= vdp_vs_n;
            vh_hclk1 <= vdp_hclk1;
            vh_de_h  <= vdp_de_h;
            vh_de_v  <= vdp_de_v;
            vh_rs1   <= vdp_rs1;
            vh_m2    <= vdp_m2;
        end
    end

    // -------------------------------------------------------------------------
    // Step 2: Capture active pixels in clk_sys into a ping-pong 320x12 line
    // buffer (2 x 320 x 12 = 7680 bits -> 1 RAMB18E1).
    // -------------------------------------------------------------------------
    reg [11:0] linebuf [0:639]; // bank 0: [0..319], bank 1: [320..639]

    reg       hclk1_d, de_h_d, de_v_d, vs_n_d;
    wire      pix_ce     = ~hclk1_d & vh_hclk1;
    wire      de_h_rise  = ~de_h_d  & vh_de_h;
    wire      de_h_fall  =  de_h_d  & ~vh_de_h;
    wire      vs_fall    =  vs_n_d  & ~vh_vs_n;

    reg [8:0] cap_x;           // Pixel count within current active line
    reg [8:0] cap_y;           // Active line count within current frame
    reg       cap_bank;        // Ping-pong bank currently being captured
    reg       cap_h32;         // Latched !vdp_rs1 for current line
    reg       cap_v30;         // Latched vdp_m2 for current frame
    reg       cap_line_active; // Pixels captured during current scanline
    reg       frame_has_lines; // At least one active line captured this frame

    // Emission state machine (reads opposite ping-pong bank at clk_sys rate)
    localparam [2:0]
        EMIT_VBLANK    = 3'd0,
        EMIT_WAIT_LINE = 3'd1,
        EMIT_PRE_LINE  = 3'd2,
        EMIT_PIXELS    = 3'd3,
        EMIT_HBLANK    = 3'd4,
        EMIT_VBLANK_END = 3'd5;

    reg [2:0]  emit_state;
    reg [8:0]  emit_x;       // 0..319
    reg [7:0]  emit_y;       // 0..223
    reg        emit_bank;
    reg        emit_h32;
    reg        emit_blank_line; // 1 = emit black padding line (e.g., Mode 4 192-line)
    reg        line_ready;      // Handshake: capture finished a line for emitter
    reg        line_ready_bank;
    reg        line_ready_h32;
    reg        frame_end_req;   // VSync seen; finish remaining lines then enter vblank

    reg [9:0]  lb_rd_addr;
    reg [11:0] lb_rd_data;
    reg        lb_we;
    reg [9:0]  lb_wr_addr;
    reg [11:0] lb_wr_data;

    always @(posedge clk_sys) begin
        if (lb_we) begin
            linebuf[lb_wr_addr] <= lb_wr_data;
        end
        lb_rd_data <= linebuf[lb_rd_addr];
    end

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

    // V30 (240 lines) vertical crop offset = 8 lines top/bottom -> displays middle 224 lines
    wire [8:0] v_skip_top = cap_v30 ? 9'd8 : 9'd0;
    wire       cap_line_in_window = (cap_y >= v_skip_top) && (cap_y < (v_skip_top + 9'd224));

    always @(posedge clk_sys) begin
        if (reset) begin
            hclk1_d         <= 1'b0;
            de_h_d          <= 1'b0;
            de_v_d          <= 1'b0;
            vs_n_d          <= 1'b1;
            cap_x           <= 9'd0;
            cap_y           <= 9'd0;
            cap_bank        <= 1'b0;
            cap_h32         <= 1'b0;
            cap_v30         <= 1'b0;
            cap_line_active <= 1'b0;
            frame_has_lines <= 1'b0;
            lb_we           <= 1'b0;
            lb_wr_addr      <= 10'd0;
            lb_wr_data      <= 12'd0;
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
            hclk1_d <= vh_hclk1;
            de_h_d  <= vh_de_h;
            de_v_d  <= vh_de_v;
            vs_n_d  <= vh_vs_n;
            lb_we   <= 1'b0;

            // --- Capture side ---
            if (vs_fall) begin
                if (frame_has_lines) begin
                    frame_end_req <= 1'b1;
                end
                cap_y           <= 9'd0;
                cap_x           <= 9'd0;
                cap_v30         <= vh_m2;
                cap_line_active <= 1'b0;
                frame_has_lines <= 1'b0;
            end else begin
                if (de_h_rise) begin
                    cap_x           <= 9'd0;
                    cap_h32         <= ~vh_rs1;
                    cap_line_active <= 1'b0;
                end

                if (vh_de_v && vh_de_h && pix_ce) begin
                    if (cap_x < 9'd320) begin
                        lb_we      <= 1'b1;
                        lb_wr_addr <= (cap_bank ? 10'd320 : 10'd0) + {1'b0, cap_x};
                        lb_wr_data <= {vh_r, vh_g, vh_b};
                    end
                    cap_x           <= cap_x + 9'd1;
                    cap_line_active <= 1'b1;
                end

                if (de_h_fall && cap_line_active && (cap_x > 9'd16)) begin
                    if (cap_line_in_window && !pause) begin
                        line_ready      <= 1'b1;
                        line_ready_bank <= cap_bank;
                        line_ready_h32  <= cap_h32;
                        cap_bank        <= ~cap_bank;
                        frame_has_lines <= 1'b1;
                    end
                    cap_y           <= cap_y + 9'd1;
                    cap_line_active <= 1'b0;
                end
            end

            // --- Emission side (VideoV0 protocol) ---
            video_de <= 1'b0;

            case (emit_state)
                EMIT_VBLANK: begin
                    video_vblank <= 1'b1;
                    video_hblank <= 1'b1;
                    emit_y       <= 8'd0;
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
