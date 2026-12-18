// Game Bub Rev 4 16-bit SDR SDRAM Controller for Mega Drive (107.366 MHz)
//
// Targets Chip 0 (32 MiB IS42S16160 / MT48LC16M16, 13-bit row, 9-bit col, 2-bit bank).
// Uses Game Bub's separate DQ_IN / DQ_OUT / DQ_OE interface and forwards a
// phase-shifted clock (270 deg via MMCM + ODDR) to center command setup/hold
// and CL=2 read data capture across PVT.
//
// Low-latency timing at 107.366 MHz (T = 9.314 ns), matching MegaDrive_MiSTer:
//   - Direct CMD_ACTIVE from STATE_IDLE (0 wasted idle cycles)
//   - RASCAS_DELAY = 2 (18.63 ns >= 15-18 ns tRCD)
//   - CL = 2 data captured directly at state 5 (27.94 ns after CMD_READ) with
//     immediate ack toggle -> 6 clk_md cycles read latency (55.9 ns)
//   - tRC = 7 cycles (65.2 ns >= 60-63 ns), tRFC = 8 cycles (74.5 ns >= 66 ns)
//   - Smart post-access refresh scheduler (rfs2 at half-interval) schedules
//     AUTO_REFRESH right after a cartridge access in the bus idle gap so
//     VDP 68K->VRAM DMA words are never starved by refresh latency.
`default_nettype none

module md_sdram #(
    // Power-up wait cycles before PRECHARGE ALL (~200 us at 107.37 MHz = 21,474; override small in sim)
    parameter integer INIT_WAIT_CYCLES = 22000,
    // Refresh interval (~7.45 us at 107.37 MHz < 7.8125 us spec for 8192 rows / 64 ms)
    parameter integer REFRESH_CYCLES   = 800
) (
    input  wire        clk,          // 107.366 MHz controller clock
    input  wire        clk_out,      // 107.366 MHz @ 270 deg forwarded to SDRAM_CLK
    input  wire        init,         // Synchronous reset / re-init (active high)
    output reg         ready,        // High once JEDEC initialization completes

    // Physical SDRAM pins (SdramV0 Chip 0)
    input  wire [15:0] SDRAM_DQ_IN,
    output reg  [15:0] SDRAM_DQ_OUT,
    (* max_fanout = 1 *) output reg SDRAM_DQ_OE,
    output reg  [12:0] SDRAM_A,
    output reg  [1:0]  SDRAM_DQM,    // {UDQM, LDQM}
    output reg  [1:0]  SDRAM_BA,
    output wire        SDRAM_nCS,
    output reg         SDRAM_nWE,
    output reg         SDRAM_nRAS,
    output reg         SDRAM_nCAS,
    output wire        SDRAM_CLK,
    output wire        SDRAM_CKE,

    // Port 0: Host ROM upload / readback (toggle req/ack handshake)
    input  wire [24:1] addr0,
    input  wire        wrl0,
    input  wire        wrh0,
    input  wire [15:0] din0,
    output reg  [15:0] dout0,
    input  wire        req0,
    output reg         ack0,

    // Port 1: Mega Drive cartridge read / write (toggle req/ack handshake)
    input  wire [24:1] addr1,
    input  wire        wrl1,
    input  wire        wrh1,
    input  wire [15:0] din1,
    output reg  [15:0] dout1,
    input  wire        req1,
    output reg         ack1
);
    assign SDRAM_nCS = 1'b0;
    assign SDRAM_CKE = 1'b1;

    localparam [2:0]  CAS_LATENCY    = 3'd2; // CL = 2
    localparam [12:0] MODE_REG       = {3'b000, 1'b1 /* single write */, 2'b00, CAS_LATENCY, 1'b0 /* seq */, 3'b000 /* BL=1 */};
    localparam integer REFRESH_HALF  = REFRESH_CYCLES / 2;

    // Normal access timeline (from STATE_IDLE launching CMD_ACTIVE on edge 0):
    //   state 0 (IDLE):  launch CMD_ACTIVE (row) / CMD_AUTO_REFRESH -> state <= 1
    //   state 1:         NOP (1 cycle tRCD)                         -> state <= 2
    //   state 2 (CONT):  launch CMD_READ / CMD_WRITE (col, A10=1)   -> state <= 3 (tRCD = 2 cyc = 18.63 ns)
    //   state 3:         NOP (CL cycle 1)                           -> state <= 4
    //   state 4:         NOP (CL cycle 2)                           -> state <= 5
    //   state 5 (READY): capture SDRAM_DQ_IN -> dout, toggle ack!   -> state <= 6 (27.94 ns after CMD_READ)
    //   state 6 (LAST):  tRP / tRC / tWR tail (7 cycles = 65.2 ns)  -> state <= 0
    // AUTO_REFRESH timeline:
    //   state 0 -> 1..6 -> 7 (REF_LAST: 8 cycles = 74.5 ns >= tRFC) -> state <= 0
    localparam [2:0] STATE_IDLE     = 3'd0;
    localparam [2:0] STATE_CONT     = 3'd2;
    localparam [2:0] STATE_READY    = 3'd5;
    localparam [2:0] STATE_LAST     = 3'd6;
    localparam [2:0] STATE_REF_LAST = 3'd7;

    localparam [2:0] CMD_NOP          = 3'b111;
    localparam [2:0] CMD_ACTIVE       = 3'b011;
    localparam [2:0] CMD_READ         = 3'b101;
    localparam [2:0] CMD_WRITE        = 3'b100;
    localparam [2:0] CMD_PRECHARGE    = 3'b010;
    localparam [2:0] CMD_AUTO_REFRESH = 3'b001;
    localparam [2:0] CMD_LOAD_MODE    = 3'b000;

    localparam [2:0] INIT_WAIT = 3'd0;
    localparam [2:0] INIT_PRE  = 3'd1;
    localparam [2:0] INIT_REF  = 3'd2;
    localparam [2:0] INIT_LDM  = 3'd3;
    localparam [2:0] INIT_DONE = 3'd4;

    reg [2:0]  init_mode    = INIT_WAIT;
    reg [15:0] wait_cnt     = 16'd0;
    reg [3:0]  ref_init_cnt = 4'd0;
    reg [2:0]  state        = STATE_IDLE;

    reg [8:0]  cur_col;
    reg [1:0]  cur_ba;
    reg [15:0] cur_din;
    reg [1:0]  cur_dqm;
    reg        cur_we;
    reg        cur_active; // 1 = read/write, 0 = auto-refresh
    reg [1:0]  cur_port;   // bit 0 = port 0, bit 1 = port 1

    reg [10:0] rfs_cnt = 11'd0;
    reg        rfs_req = 1'b0;
    reg        rfs_pend = 1'b0; // Soft refresh flag set at REFRESH_HALF; fires after next access

    wire wr0 = wrl0 | wrh0;
    wire wr1 = wrl1 | wrh1;

    always @(posedge clk) begin
        if (init) begin
            init_mode    <= INIT_WAIT;
            wait_cnt     <= 16'd0;
            ref_init_cnt <= 4'd0;
            ready        <= 1'b0;
            state        <= STATE_IDLE;
            rfs_cnt      <= 11'd0;
            rfs_req      <= 1'b0;
            rfs_pend     <= 1'b0;
            cur_active   <= 1'b0;
            cur_port     <= 2'b00;
            cur_we       <= 1'b0;
            cur_dqm      <= 2'b00;
            cur_col      <= 9'd0;
            cur_ba       <= 2'd0;
            cur_din      <= 16'd0;
            ack0         <= req0;
            ack1         <= req1;
            dout0        <= 16'd0;
            dout1        <= 16'd0;
            SDRAM_nRAS   <= 1'b1;
            SDRAM_nCAS   <= 1'b1;
            SDRAM_nWE    <= 1'b1;
            SDRAM_A      <= 13'd0;
            SDRAM_BA     <= 2'd0;
            SDRAM_DQM    <= 2'b11;
            SDRAM_DQ_OUT <= 16'd0;
            SDRAM_DQ_OE  <= 1'b0;
        end else begin
            // Default bus outputs to NOP / Hi-Z
            {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} <= CMD_NOP;
            SDRAM_DQ_OE <= 1'b0;

            // Refresh timer once initialized
            if (init_mode == INIT_DONE) begin
                if (rfs_cnt >= REFRESH_CYCLES[10:0]) begin
                    rfs_cnt <= 11'd0;
                    rfs_req <= 1'b1;
                end else begin
                    rfs_cnt <= rfs_cnt + 11'd1;
                    if (rfs_cnt == REFRESH_HALF[10:0])
                        rfs_pend <= 1'b1;
                end
            end

            case (init_mode)
                INIT_WAIT: begin
                    SDRAM_DQM <= 2'b11;
                    if (wait_cnt >= INIT_WAIT_CYCLES[15:0]) begin
                        init_mode <= INIT_PRE;
                        state     <= STATE_IDLE;
                    end else begin
                        wait_cnt <= wait_cnt + 16'd1;
                    end
                end

                INIT_PRE: begin
                    if (state == STATE_IDLE) begin
                        {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} <= CMD_PRECHARGE;
                        SDRAM_A   <= 13'b0010000000000; // A10=1 -> precharge all banks
                        SDRAM_BA  <= 2'b00;
                        SDRAM_DQM <= 2'b11;
                    end
                    if (state == STATE_REF_LAST) begin
                        init_mode    <= INIT_REF;
                        ref_init_cnt <= 4'd0;
                        state        <= STATE_IDLE;
                    end else begin
                        state <= state + 3'd1;
                    end
                end

                INIT_REF: begin
                    if (state == STATE_IDLE) begin
                        {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} <= CMD_AUTO_REFRESH;
                        SDRAM_A   <= 13'd0;
                        SDRAM_BA  <= 2'b00;
                        SDRAM_DQM <= 2'b11;
                    end
                    if (state == STATE_REF_LAST) begin
                        if (ref_init_cnt == 4'd7) begin
                            init_mode <= INIT_LDM;
                        end else begin
                            ref_init_cnt <= ref_init_cnt + 4'd1;
                        end
                        state <= STATE_IDLE;
                    end else begin
                        state <= state + 3'd1;
                    end
                end

                INIT_LDM: begin
                    if (state == STATE_IDLE) begin
                        {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} <= CMD_LOAD_MODE;
                        SDRAM_A   <= MODE_REG;
                        SDRAM_BA  <= 2'b00;
                        SDRAM_DQM <= 2'b00;
                    end
                    if (state == STATE_REF_LAST) begin
                        init_mode <= INIT_DONE;
                        ready     <= 1'b1;
                        state     <= STATE_IDLE;
                        rfs_cnt   <= 11'd0;
                        rfs_req   <= 1'b0;
                        rfs_pend  <= 1'b0;
                    end else begin
                        state <= state + 3'd1;
                    end
                end

                INIT_DONE: begin
                    if (state == STATE_IDLE) begin
                        SDRAM_DQM <= 2'b00;
                        if (rfs_req) begin
                            // Issue AUTO_REFRESH directly from IDLE
                            rfs_req    <= 1'b0;
                            rfs_pend   <= 1'b0;
                            rfs_cnt    <= 11'd0;
                            cur_active <= 1'b0;
                            cur_port   <= 2'b00;
                            cur_we     <= 1'b0;
                            SDRAM_BA   <= 2'b00;
                            SDRAM_A    <= 13'd0;
                            {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} <= CMD_AUTO_REFRESH;
                            state      <= 3'd1;
                        end else if (req1 != ack1) begin
                            // Priority to Mega Drive cartridge bus; issue ACTIVE immediately
                            cur_ba     <= addr1[24:23];
                            cur_col    <= addr1[9:1];
                            cur_din    <= din1;
                            cur_we     <= wr1;
                            cur_dqm    <= wr1 ? ~{wrh1, wrl1} : 2'b00;
                            cur_active <= 1'b1;
                            cur_port   <= 2'b10;
                            // Schedule refresh right after this access if past half-interval
                            if (rfs_pend) rfs_req <= 1'b1;
                            SDRAM_BA   <= addr1[24:23];
                            SDRAM_A    <= addr1[22:10]; // 13-bit row
                            {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} <= CMD_ACTIVE;
                            state      <= 3'd1;
                        end else if (req0 != ack0) begin
                            // Host ROM upload / readback; issue ACTIVE immediately
                            cur_ba     <= addr0[24:23];
                            cur_col    <= addr0[9:1];
                            cur_din    <= din0;
                            cur_we     <= wr0;
                            cur_dqm    <= wr0 ? ~{wrh0, wrl0} : 2'b00;
                            cur_active <= 1'b1;
                            cur_port   <= 2'b01;
                            if (rfs_pend) rfs_req <= 1'b1;
                            SDRAM_BA   <= addr0[24:23];
                            SDRAM_A    <= addr0[22:10]; // 13-bit row
                            {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} <= CMD_ACTIVE;
                            state      <= 3'd1;
                        end
                    end else begin
                        if (state == STATE_CONT && cur_active) begin
                            SDRAM_BA  <= cur_ba;
                            // A10 = 1 (auto-precharge), Col = cur_col[8:0] (9 bits = 512 cols)
                            SDRAM_A   <= {2'b00, 1'b1, 1'b0, cur_col};
                            SDRAM_DQM <= cur_dqm;
                            if (cur_we) begin
                                {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} <= CMD_WRITE;
                                SDRAM_DQ_OUT <= cur_din;
                                SDRAM_DQ_OE  <= 1'b1;
                            end else begin
                                {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE} <= CMD_READ;
                            end
                        end else if (state == STATE_READY && cur_active) begin
                            // Capture CL=2 read data at 27.94 ns after CMD_READ and ack immediately
                            if (cur_port[0]) begin
                                if (!cur_we) dout0 <= SDRAM_DQ_IN;
                                ack0 <= req0;
                            end
                            if (cur_port[1]) begin
                                if (!cur_we) dout1 <= SDRAM_DQ_IN;
                                ack1 <= req1;
                            end
                            cur_port <= 2'b00;
                        end

                        if ((cur_active && state == STATE_LAST) || (!cur_active && state == STATE_REF_LAST)) begin
                            cur_active <= 1'b0;
                            state      <= STATE_IDLE;
                        end else begin
                            state <= state + 3'd1;
                        end
                    end
                end

                default: init_mode <= INIT_WAIT;
            endcase
        end
    end

    // Forward phase-shifted clock to physical SDRAM via Xilinx ODDR
`ifdef VERILATOR
    assign SDRAM_CLK = clk_out;
`elsif SIMULATION
    assign SDRAM_CLK = clk_out;
`else
    ODDR #(
        .DDR_CLK_EDGE ("SAME_EDGE"),
        .INIT         (1'b0),
        .SRTYPE       ("SYNC")
    ) u_sdram_clk_oddr (
        .Q  (SDRAM_CLK),
        .C  (clk_out),
        .CE (1'b1),
        .D1 (1'b1),
        .D2 (1'b0),
        .R  (1'b0),
        .S  (1'b0)
    );
`endif
endmodule

`default_nettype wire
